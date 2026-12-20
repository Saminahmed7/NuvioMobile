import Foundation
import UIKit
import Darwin
import MachO
import os
import MetricKit
import ComposeApp

// MARK: - Async-signal-safe crash buffers (C globals, no Swift ARC / locks in handler)

private let nuvioMaxHeaderBytes = 2048
private let nuvioMaxBreadcrumbBytes = 8192
private let nuvioMaxSignalStackFrames = 64
private let nuvioAltStackSize = 64 * 1024

private var nuvioSignalCrashPathPtr: UnsafeMutablePointer<CChar>?
private var nuvioHeaderBufA: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: nuvioMaxHeaderBytes)
    p.initialize(repeating: 0, count: nuvioMaxHeaderBytes)
    return p
}()
private var nuvioHeaderBufB: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: nuvioMaxHeaderBytes)
    p.initialize(repeating: 0, count: nuvioMaxHeaderBytes)
    return p
}()
private var nuvioActiveHeaderIsA: Int32 = 1

private var nuvioBreadcrumbBufA: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: nuvioMaxBreadcrumbBytes)
    p.initialize(repeating: 0, count: nuvioMaxBreadcrumbBytes)
    return p
}()
private var nuvioBreadcrumbBufB: UnsafeMutablePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: nuvioMaxBreadcrumbBytes)
    p.initialize(repeating: 0, count: nuvioMaxBreadcrumbBytes)
    return p
}()
private var nuvioActiveBreadcrumbIsA: Int32 = 1

private var nuvioPreviousNSExceptionHandler: (@convention(c) (NSException) -> Void)?
private var nuvioAltStackMem: UnsafeMutableRawPointer?

private let nuvioHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

private func nuvioWriteAll(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) {
    var written = 0
    while written < count {
        let n = Darwin.write(fd, ptr.advanced(by: written), count - written)
        if n <= 0 { break }
        written += n
    }
}

private func nuvioWriteCStr(_ fd: Int32, _ s: UnsafePointer<CChar>?) {
    guard let s = s else { return }
    let len = strlen(s)
    if len > 0 {
        nuvioWriteAll(fd, s, len)
    }
}

private func nuvioWriteStatic(_ fd: Int32, _ s: StaticString) {
    s.withUTF8Buffer { buf in
        if let base = buf.baseAddress, buf.count > 0 {
            nuvioWriteAll(fd, base, buf.count)
        }
    }
}

private func nuvioWriteHex(_ fd: Int32, _ value: UInt64) {
    var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
              UInt8, UInt8) = (
        0x30, 0x78,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30
    )
    withUnsafeMutableBytes(of: &buf) { raw in
        var v = value
        for i in stride(from: 17, through: 2, by: -1) {
            raw[i] = nuvioHexDigits[Int(v & 0xF)]
            v >>= 4
        }
        if let base = raw.baseAddress {
            nuvioWriteAll(fd, base, 18)
        }
    }
}

private func nuvioWriteInt(_ fd: Int32, _ value: Int64) {
    var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
    withUnsafeMutableBytes(of: &buf) { raw in
        var idx = 23
        if value == 0 {
            raw[idx] = 0x30
            idx -= 1
        } else {
            let negative = value < 0
            var u: UInt64 = negative ? UInt64(bitPattern: 0 &- value) : UInt64(value)
            while u > 0 && idx >= 0 {
                raw[idx] = UInt8(0x30 + (u % 10))
                u /= 10
                idx -= 1
            }
            if negative && idx >= 0 {
                raw[idx] = 0x2D // '-'
                idx -= 1
            }
        }
        let start = idx + 1
        let count = 24 - start
        if let base = raw.baseAddress, count > 0 {
            nuvioWriteAll(fd, base.advanced(by: start), count)
        }
    }
}

private func nuvioSignalName(_ fd: Int32, _ sig: Int32) {
    switch sig {
    case SIGABRT: nuvioWriteStatic(fd, "SIGABRT")
    case SIGSEGV: nuvioWriteStatic(fd, "SIGSEGV")
    case SIGBUS:  nuvioWriteStatic(fd, "SIGBUS")
    case SIGILL:  nuvioWriteStatic(fd, "SIGILL")
    case SIGFPE:  nuvioWriteStatic(fd, "SIGFPE")
    case SIGTRAP: nuvioWriteStatic(fd, "SIGTRAP")
    default:      nuvioWriteStatic(fd, "SIGNAL")
    }
}

private let nuvioFatalSignalHandler: @convention(c) (Int32, UnsafeMutablePointer<__siginfo>?, UnsafeMutableRawPointer?) -> Void = { sig, info, _ in
    if let pathPtr = nuvioSignalCrashPathPtr {
        let fd = Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        if fd >= 0 {
            nuvioWriteStatic(fd, "SIGNAL: ")
            nuvioSignalName(fd, sig)
            nuvioWriteStatic(fd, " (")
            nuvioWriteInt(fd, Int64(sig))
            nuvioWriteStatic(fd, ")\n")

            if let info = info {
                nuvioWriteStatic(fd, "SI_CODE: ")
                nuvioWriteInt(fd, Int64(info.pointee.si_code))
                nuvioWriteStatic(fd, "\nSI_ADDR: ")
                let addr = UInt64(bitPattern: Int64(Int(bitPattern: info.pointee.si_addr)))
                nuvioWriteHex(fd, addr)
                nuvioWriteStatic(fd, "\n")
            }

            if let header = _dyld_get_image_header(0) {
                let loadAddr = UInt64(bitPattern: Int64(Int(bitPattern: header)))
                let slide = UInt64(bitPattern: Int64(_dyld_get_image_vmaddr_slide(0)))
                nuvioWriteStatic(fd, "IMAGE_LOAD_ADDR: ")
                nuvioWriteHex(fd, loadAddr)
                nuvioWriteStatic(fd, "\nIMAGE_SLIDE: ")
                nuvioWriteHex(fd, slide)
                nuvioWriteStatic(fd, "\n")
            }

            let headerPtr = (nuvioActiveHeaderIsA == 1) ? nuvioHeaderBufA : nuvioHeaderBufB
            nuvioWriteStatic(fd, "---HEADER---\n")
            nuvioWriteCStr(fd, headerPtr)
            nuvioWriteStatic(fd, "\n---BACKTRACE---\n")

            var frames = [UnsafeMutableRawPointer?](repeating: nil, count: nuvioMaxSignalStackFrames)
            let count = backtrace(&frames, Int32(nuvioMaxSignalStackFrames))
            if count > 0 {
                frames.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        backtrace_symbols_fd(base, count, fd)
                    }
                }
            }

            let bcPtr = (nuvioActiveBreadcrumbIsA == 1) ? nuvioBreadcrumbBufA : nuvioBreadcrumbBufB
            nuvioWriteStatic(fd, "\n---BREADCRUMBS---\n")
            nuvioWriteCStr(fd, bcPtr)
            nuvioWriteStatic(fd, "\n")

            Darwin.close(fd)
        }
    }

    // Restore default handler and re-raise so iOS terminates normally & writes .ips logs.
    Darwin.signal(sig, SIG_DFL)
    Darwin.raise(sig)
}

private let nuvioNSExceptionHandler: @convention(c) (NSException) -> Void = { exception in
    CrashReporterNative.shared.writePendingNSException(exception)
    nuvioPreviousNSExceptionHandler?(exception)
}

private func nuvioCopyToDoubleBuffer(
    _ text: String,
    bufA: UnsafeMutablePointer<CChar>,
    bufB: UnsafeMutablePointer<CChar>,
    activeIsA: inout Int32,
    capacity: Int
) {
    let target = (activeIsA == 1) ? bufB : bufA
    text.withCString { cstr in
        let srcLen = strlen(cstr)
        let copyLen = min(srcLen, capacity - 1)
        if copyLen > 0 {
            memcpy(target, cstr, copyLen)
        }
        target[copyLen] = 0
    }
    OSMemoryBarrier()
    activeIsA = (activeIsA == 1) ? 0 : 1
}

// MARK: - Registration entry point called from iOSApp.init()

enum NuvioCrashReporterRegistration {
    static func register() {
        CrashReporterNative.shared.start()
        NuvioCrashNativeBridgeRegistry.shared.register(bridge: CrashReporterNativeBridgeImpl())
    }
}

final class CrashReporterNativeBridgeImpl: NSObject, NuvioCrashNativeBridge {
    func loadReportsJson() -> String? {
        CrashReporterNative.shared.loadReportsJson()
    }

    func saveReportsJson(payload: String) {
        CrashReporterNative.shared.saveReportsJson(payload)
    }

    func ingestPendingNativeCrashesJson() -> String? {
        CrashReporterNative.shared.ingestPendingNativeCrashesJson()
    }

    func onLogLine(level: String, line: String) {
        CrashReporterNative.shared.recordBreadcrumb(level: level, line: line)
    }

    func currentAppVersion() -> String {
        CrashReporterNative.shared.currentAppVersionLabel()
    }

    func currentDeviceSummary() -> String {
        CrashReporterNative.shared.currentDeviceSummary()
    }

    func currentMemorySummary() -> String {
        CrashReporterNative.shared.currentMemorySummary()
    }

    func clearPendingCrashData() {
        CrashReporterNative.shared.clearPendingData()
    }
}

// MARK: - Native crash store & capture engine

private struct NativeCrashRecordDTO: Codable {
    let id: String
    let timestamp: String
    let kind: String
    let reason: String
    let appVersion: String
    let device: String
    let memory: String
    let thread: String
    let stackTrace: String
    let recentLogs: String
}

private struct SessionStateDTO: Codable {
    var sessionId: String
    var startedAt: String
    var lastHeartbeatAt: String
    var appVersion: String
    var device: String
    var appState: String
    var memoryFootprintMb: Int
    var availableMemoryMb: Int
    var memoryWarnings: Int
    var cleanExit: Bool
    var recentLogs: [String]
}

final class CrashReporterNative: NSObject {
    static let shared = CrashReporterNative()

    private static let maxBreadcrumbLines = 80
    private static let maxSessionLogLines = 60

    private let lock = NSLock()
    private let fileManager = FileManager.default
    private var started = false
    private var metricKitRegistered = false
    private var observersInstalled = false
    private var heartbeatTimer: DispatchSourceTimer?

    private var breadcrumbLines: [String] = []
    private var pendingUnprocessedReports: [NativeCrashRecordDTO] = []
    private var lastFlushUptime: TimeInterval = 0
    private var currentSession: SessionStateDTO

    private let directoryURL: URL
    private let reportsURL: URL
    private let pendingSignalURL: URL
    private let pendingNSExceptionURL: URL
    private let pendingMetricKitURL: URL
    private let sessionStateURL: URL

    private override init() {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        directoryURL = support.appendingPathComponent("NuvioCrashReports", isDirectory: true)
        reportsURL = directoryURL.appendingPathComponent("reports.json")
        pendingSignalURL = directoryURL.appendingPathComponent("pending_signal.txt")
        pendingNSExceptionURL = directoryURL.appendingPathComponent("pending_nsexception.txt")
        pendingMetricKitURL = directoryURL.appendingPathComponent("pending_metrickit.json")
        sessionStateURL = directoryURL.appendingPathComponent("session_state.json")

        let now = CrashReporterNative.isoNow()
        currentSession = SessionStateDTO(
            sessionId: UUID().uuidString,
            startedAt: now,
            lastHeartbeatAt: now,
            appVersion: CrashReporterNative.readAppVersionLabel(),
            device: CrashReporterNative.readDeviceSummary(),
            appState: "launching",
            memoryFootprintMb: CrashReporterNative.readPhysFootprintMb(),
            availableMemoryMb: CrashReporterNative.readAvailableMemoryMb(),
            memoryWarnings: 0,
            cleanExit: false,
            recentLogs: []
        )
        super.init()
    }

    func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        lock.unlock()

        // 1. Ingest any crash artifacts left behind by the previous launch BEFORE overwriting buffers.
        let recovered = collectAllPendingFromDisk()
        if !recovered.isEmpty {
            lock.lock()
            pendingUnprocessedReports.insert(contentsOf: recovered, at: 0)
            lock.unlock()
        }

        // 2. Prepare async-signal-safe metadata buffers & install handlers.
        let pathStr = pendingSignalURL.path
        nuvioSignalCrashPathPtr = strdup(pathStr)
        refreshSignalHeaderBuffer()
        installSignalHandlers()
        installNSExceptionHandler()

        // 3. Persist new session state immediately so a launch crash can be detected.
        updateSession(appState: "foreground", cleanExit: false, forceFlush: true)

        // 4. Lifecycle + memory warning notifications & periodic foreground heartbeat.
        installLifecycleObservers()
        startHeartbeatTimer()

        // 5. MetricKit diagnostics (captures real Jetsam / Watchdog / crash diagnostics on iOS 14+).
        if #available(iOS 14.0, *) {
            registerMetricKitSubscriber()
        }
    }

    // MARK: - Bridge methods

    func loadReportsJson() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try? String(contentsOf: reportsURL, encoding: .utf8)
    }

    func saveReportsJson(_ payload: String) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try? payload.write(to: reportsURL, atomically: true, encoding: .utf8)
    }

    func ingestPendingNativeCrashesJson() -> String? {
        let lateDisk = collectAllPendingFromDisk()
        lock.lock()
        if !lateDisk.isEmpty {
            pendingUnprocessedReports.insert(contentsOf: lateDisk, at: 0)
        }
        guard !pendingUnprocessedReports.isEmpty else {
            lock.unlock()
            return nil
        }
        let batch = pendingUnprocessedReports
        pendingUnprocessedReports.removeAll()
        lock.unlock()

        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(batch) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func recordBreadcrumb(level: String, line: String) {
        var shouldFlushSession = false
        var compactText = ""
        lock.lock()
        breadcrumbLines.append(line)
        if breadcrumbLines.count > Self.maxBreadcrumbLines {
            breadcrumbLines.removeFirst(breadcrumbLines.count - Self.maxBreadcrumbLines)
        }
        compactText = breadcrumbLines.joined(separator: "\n")
        if compactText.count > nuvioMaxBreadcrumbBytes - 1 {
            compactText = String(compactText.suffix(nuvioMaxBreadcrumbBytes - 1))
        }
        nuvioCopyToDoubleBuffer(
            compactText,
            bufA: nuvioBreadcrumbBufA,
            bufB: nuvioBreadcrumbBufB,
            activeIsA: &nuvioActiveBreadcrumbIsA,
            capacity: nuvioMaxBreadcrumbBytes
        )

        let upper = level.lowercased()
        let now = ProcessInfo.processInfo.systemUptime
        if (upper == "error" || upper == "warn") && (now - lastFlushUptime >= 2.0) {
            shouldFlushSession = true
        }
        lock.unlock()

        if shouldFlushSession {
            updateSession(appState: nil, cleanExit: false, forceFlush: true)
        }
    }

    func clearPendingData() {
        lock.lock()
        pendingUnprocessedReports.removeAll()
        try? fileManager.removeItem(at: pendingSignalURL)
        try? fileManager.removeItem(at: pendingNSExceptionURL)
        try? fileManager.removeItem(at: pendingMetricKitURL)
        lock.unlock()
    }

    func currentAppVersionLabel() -> String {
        Self.readAppVersionLabel()
    }

    func currentDeviceSummary() -> String {
        Self.readDeviceSummary()
    }

    func currentMemorySummary() -> String {
        let foot = Self.readPhysFootprintMb()
        let avail = Self.readAvailableMemoryMb()
        lock.lock()
        let warnings = currentSession.memoryWarnings
        lock.unlock()
        var parts: [String] = []
        if foot >= 0 { parts.append("Footprint \(foot) MB") }
        if avail >= 0 { parts.append("Available \(avail) MB") }
        if warnings > 0 { parts.append("Memory warnings: \(warnings)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - NSException capture

    fileprivate func writePendingNSException(_ exception: NSException) {
        let timestamp = Self.isoNow()
        let version = Self.readAppVersionLabel()
        let device = Self.readDeviceSummary()
        let memory = currentMemorySummary()
        let threadName = Thread.isMainThread ? "main" : (Thread.current.name?.isEmpty == false ? Thread.current.name! : "background")
        let symbols = exception.callStackSymbols.joined(separator: "\n")
        let userInfoText: String = {
            guard let info = exception.userInfo, !info.isEmpty else { return "" }
            return info.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        }()

        let logs: String
        lock.lock()
        logs = breadcrumbLines.joined(separator: "\n")
        lock.unlock()

        var text = ""
        text += "TIMESTAMP: \(timestamp)\n"
        text += "NAME: \(exception.name.rawValue)\n"
        text += "REASON: \(exception.reason ?? "No reason provided")\n"
        text += "APP_VERSION: \(version)\n"
        text += "DEVICE: \(device)\n"
        text += "MEMORY: \(memory)\n"
        text += "THREAD: \(threadName)\n"
        if !userInfoText.isEmpty {
            text += "USER_INFO:\n\(userInfoText)\n"
        }
        text += "---STACK---\n\(symbols)\n"
        text += "---BREADCRUMBS---\n\(logs)\n"

        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try? text.write(to: pendingNSExceptionURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Signal & exception handler registration

    private func installSignalHandlers() {
        if nuvioAltStackMem == nil {
            nuvioAltStackMem = UnsafeMutableRawPointer.allocate(byteCount: nuvioAltStackSize, alignment: 16)
            var altStack = stack_t(
                ss_sp: nuvioAltStackMem,
                ss_size: nuvioAltStackSize,
                ss_flags: 0
            )
            sigaltstack(&altStack, nil)
        }

        let fatalSignals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP]
        var action = sigaction()
        action.__sigaction_u.__sa_sigaction = nuvioFatalSignalHandler
        action.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND
        sigemptyset(&action.sa_mask)

        for sig in fatalSignals {
            sigaction(sig, &action, nil)
        }
    }

    private func installNSExceptionHandler() {
        nuvioPreviousNSExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(nuvioNSExceptionHandler)
    }

    // MARK: - Lifecycle, memory warnings & heartbeat

    private func installLifecycleObservers() {
        lock.lock()
        guard !observersInstalled else {
            lock.unlock()
            return
        }
        observersInstalled = true
        lock.unlock()

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateSession(appState: "foreground", cleanExit: false, forceFlush: true)
            self?.startHeartbeatTimer()
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateSession(appState: "inactive", cleanExit: false, forceFlush: true)
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopHeartbeatTimer()
            self?.updateSession(appState: "background", cleanExit: false, forceFlush: true)
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopHeartbeatTimer()
            self?.updateSession(appState: "terminated", cleanExit: true, forceFlush: true)
        }
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            let foot = Self.readPhysFootprintMb()
            let avail = Self.readAvailableMemoryMb()
            self.lock.lock()
            self.currentSession.memoryWarnings += 1
            let count = self.currentSession.memoryWarnings
            self.lock.unlock()
            let line = "[\(Self.shortTimeNow())] [Warn] [Memory] didReceiveMemoryWarning #\(count) footprint=\(foot)MB available=\(avail)MB"
            self.recordBreadcrumb(level: "Warn", line: line)
            self.updateSession(appState: nil, cleanExit: false, forceFlush: true)
        }
    }

    private func startHeartbeatTimer() {
        lock.lock()
        guard heartbeatTimer == nil else {
            lock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 15.0, repeating: 15.0)
        timer.setEventHandler { [weak self] in
            self?.updateSession(appState: nil, cleanExit: false, forceFlush: true)
        }
        heartbeatTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func stopHeartbeatTimer() {
        lock.lock()
        let timer = heartbeatTimer
        heartbeatTimer = nil
        lock.unlock()
        timer?.cancel()
    }

    private func refreshSignalHeaderBuffer() {
        let now = Self.isoNow()
        let version = Self.readAppVersionLabel()
        let device = Self.readDeviceSummary()
        let foot = Self.readPhysFootprintMb()
        let avail = Self.readAvailableMemoryMb()
        lock.lock()
        let state = currentSession.appState
        let warnings = currentSession.memoryWarnings
        lock.unlock()
        let header = """
        TIME: \(now)
        APP_VERSION: \(version)
        DEVICE: \(device)
        STATE: \(state)
        FOOTPRINT_MB: \(foot)
        AVAILABLE_MB: \(avail)
        MEMORY_WARNINGS: \(warnings)
        """
        lock.lock()
        nuvioCopyToDoubleBuffer(
            header,
            bufA: nuvioHeaderBufA,
            bufB: nuvioHeaderBufB,
            activeIsA: &nuvioActiveHeaderIsA,
            capacity: nuvioMaxHeaderBytes
        )
        lock.unlock()
    }

    private func updateSession(appState: String?, cleanExit: Bool, forceFlush: Bool) {
        let now = Self.isoNow()
        let foot = Self.readPhysFootprintMb()
        let avail = Self.readAvailableMemoryMb()
        let snapshot: SessionStateDTO

        lock.lock()
        if let appState = appState {
            currentSession.appState = appState
        }
        currentSession.lastHeartbeatAt = now
        currentSession.memoryFootprintMb = foot
        currentSession.availableMemoryMb = avail
        currentSession.cleanExit = cleanExit
        currentSession.recentLogs = Array(breadcrumbLines.suffix(Self.maxSessionLogLines))
        snapshot = currentSession
        lastFlushUptime = ProcessInfo.processInfo.systemUptime
        lock.unlock()

        refreshSignalHeaderBuffer()

        guard forceFlush else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try? data.write(to: sessionStateURL, options: .atomic)
        }
    }

    // MARK: - Pending crash ingestion

    private func collectAllPendingFromDisk() -> [NativeCrashRecordDTO] {
        var collected: [NativeCrashRecordDTO] = []
        var sawExplicitCrash = false

        if let sigReport = ingestPendingSignal() {
            collected.append(sigReport)
            sawExplicitCrash = true
        }
        if let excReport = ingestPendingNSException() {
            collected.append(excReport)
            sawExplicitCrash = true
        }
        let metricReports = ingestPendingMetricKit()
        if !metricReports.isEmpty {
            collected.append(contentsOf: metricReports)
        }
        if let unclean = ingestPreviousUncleanSession(skipIfExplicitCrash: sawExplicitCrash) {
            collected.append(unclean)
        }
        return collected
    }

    private func ingestPendingSignal() -> NativeCrashRecordDTO? {
        lock.lock()
        guard let raw = try? String(contentsOf: pendingSignalURL, encoding: .utf8), !raw.isEmpty else {
            lock.unlock()
            return nil
        }
        try? fileManager.removeItem(at: pendingSignalURL)
        lock.unlock()

        let headerBlock = Self.extractSection(raw, between: "---HEADER---\n", and: "\n---BACKTRACE---")
        let backtraceBlock = Self.extractSection(raw, between: "---BACKTRACE---\n", and: "\n---BREADCRUMBS---")
        let breadcrumbs = Self.extractSection(raw, after: "---BREADCRUMBS---\n")

        let signalLine = Self.extractLineValue(raw, prefix: "SIGNAL: ") ?? "Unknown signal"
        let siCode = Self.extractLineValue(raw, prefix: "SI_CODE: ") ?? ""
        let siAddr = Self.extractLineValue(raw, prefix: "SI_ADDR: ") ?? ""
        let loadAddr = Self.extractLineValue(raw, prefix: "IMAGE_LOAD_ADDR: ") ?? ""
        let slide = Self.extractLineValue(raw, prefix: "IMAGE_SLIDE: ") ?? ""

        let timestamp = Self.extractLineValue(headerBlock, prefix: "TIME: ") ?? Self.isoNow()
        let appVersion = Self.extractLineValue(headerBlock, prefix: "APP_VERSION: ") ?? Self.readAppVersionLabel()
        let device = Self.extractLineValue(headerBlock, prefix: "DEVICE: ") ?? Self.readDeviceSummary()
        let foot = Self.extractLineValue(headerBlock, prefix: "FOOTPRINT_MB: ") ?? ""
        let avail = Self.extractLineValue(headerBlock, prefix: "AVAILABLE_MB: ") ?? ""
        let warnings = Self.extractLineValue(headerBlock, prefix: "MEMORY_WARNINGS: ") ?? "0"

        var reason = signalLine
        if !siAddr.isEmpty && siAddr != "0x0000000000000000" {
            reason += " at \(siAddr)"
        }
        if !siCode.isEmpty {
            reason += " (code \(siCode))"
        }

        var details = ""
        if !loadAddr.isEmpty { details += "Image Load Address: \(loadAddr)\n" }
        if !slide.isEmpty { details += "Image Slide: \(slide)\n" }
        if !backtraceBlock.isEmpty {
            if !details.isEmpty { details += "\n" }
            details += backtraceBlock
        }

        var memoryParts: [String] = []
        if !foot.isEmpty { memoryParts.append("Footprint \(foot) MB") }
        if !avail.isEmpty { memoryParts.append("Available \(avail) MB") }
        if warnings != "0" && !warnings.isEmpty { memoryParts.append("Memory warnings: \(warnings)") }

        return NativeCrashRecordDTO(
            id: "signal-\(Self.compactId(timestamp))-\(UUID().uuidString.prefix(6))",
            timestamp: timestamp,
            kind: "Signal (\(signalLine.components(separatedBy: " ").first ?? signalLine))",
            reason: reason,
            appVersion: appVersion,
            device: device,
            memory: memoryParts.joined(separator: " · "),
            thread: "Crashed thread (native signal)",
            stackTrace: details,
            recentLogs: breadcrumbs
        )
    }

    private func ingestPendingNSException() -> NativeCrashRecordDTO? {
        lock.lock()
        guard let raw = try? String(contentsOf: pendingNSExceptionURL, encoding: .utf8), !raw.isEmpty else {
            lock.unlock()
            return nil
        }
        try? fileManager.removeItem(at: pendingNSExceptionURL)
        lock.unlock()

        let timestamp = Self.extractLineValue(raw, prefix: "TIMESTAMP: ") ?? Self.isoNow()
        let name = Self.extractLineValue(raw, prefix: "NAME: ") ?? "NSException"
        let reasonText = Self.extractLineValue(raw, prefix: "REASON: ") ?? "No reason"
        let appVersion = Self.extractLineValue(raw, prefix: "APP_VERSION: ") ?? Self.readAppVersionLabel()
        let device = Self.extractLineValue(raw, prefix: "DEVICE: ") ?? Self.readDeviceSummary()
        let memory = Self.extractLineValue(raw, prefix: "MEMORY: ") ?? ""
        let thread = Self.extractLineValue(raw, prefix: "THREAD: ") ?? ""
        let stack = Self.extractSection(raw, between: "---STACK---\n", and: "\n---BREADCRUMBS---")
        let breadcrumbs = Self.extractSection(raw, after: "---BREADCRUMBS---\n")

        return NativeCrashRecordDTO(
            id: "nsexception-\(Self.compactId(timestamp))-\(UUID().uuidString.prefix(6))",
            timestamp: timestamp,
            kind: "NSException",
            reason: "\(name): \(reasonText)",
            appVersion: appVersion,
            device: device,
            memory: memory,
            thread: thread,
            stackTrace: stack,
            recentLogs: breadcrumbs
        )
    }

    private func ingestPendingMetricKit() -> [NativeCrashRecordDTO] {
        lock.lock()
        guard let data = try? Data(contentsOf: pendingMetricKitURL), !data.isEmpty else {
            lock.unlock()
            return []
        }
        try? fileManager.removeItem(at: pendingMetricKitURL)
        lock.unlock()
        return (try? JSONDecoder().decode([NativeCrashRecordDTO].self, from: data)) ?? []
    }

    private func ingestPreviousUncleanSession(skipIfExplicitCrash: Bool) -> NativeCrashRecordDTO? {
        lock.lock()
        let data = try? Data(contentsOf: sessionStateURL)
        lock.unlock()

        guard let data = data,
              let previous = try? JSONDecoder().decode(SessionStateDTO.self, from: data),
              !previous.cleanExit else {
            return nil
        }

        if skipIfExplicitCrash {
            return nil
        }

        // Ignore normal iOS background suspension/reclamation unless a memory warning occurred.
        let wasForeground = (previous.appState == "foreground" || previous.appState == "inactive" || previous.appState == "launching")
        if !wasForeground && previous.memoryWarnings == 0 {
            return nil
        }

        let reason: String
        if previous.memoryWarnings > 0 {
            reason = "App terminated unexpectedly while \(previous.appState) after \(previous.memoryWarnings) memory warning(s) (likely Jetsam OOM kill)"
        } else {
            reason = "App exited unexpectedly while \(previous.appState) (possible OOM kill, watchdog timeout, or force-quit)"
        }

        var memParts: [String] = []
        if previous.memoryFootprintMb >= 0 { memParts.append("Last footprint \(previous.memoryFootprintMb) MB") }
        if previous.availableMemoryMb >= 0 { memParts.append("Last available \(previous.availableMemoryMb) MB") }
        if previous.memoryWarnings > 0 { memParts.append("Memory warnings: \(previous.memoryWarnings)") }

        let details = """
        Session ID: \(previous.sessionId)
        Session Started: \(previous.startedAt)
        Last Heartbeat: \(previous.lastHeartbeatAt)
        Last App State: \(previous.appState)
        Note: No Swift/ObjC/Kotlin exception or POSIX signal was captured. On iOS this usually means Jetsam killed the app for memory pressure, the OS watchdog killed a hung main thread, or the app was force-closed from the switcher.
        """

        return NativeCrashRecordDTO(
            id: "unclean-\(previous.sessionId.prefix(8))-\(Self.compactId(previous.lastHeartbeatAt))",
            timestamp: previous.lastHeartbeatAt,
            kind: "Unclean Exit (Possible OOM / Kill)",
            reason: reason,
            appVersion: previous.appVersion,
            device: previous.device,
            memory: memParts.joined(separator: " · "),
            thread: "Unknown (killed externally by OS)",
            stackTrace: details,
            recentLogs: previous.recentLogs.joined(separator: "\n")
        )
    }

    // MARK: - MetricKit (iOS 14+)

    @available(iOS 14.0, *)
    private func registerMetricKitSubscriber() {
        lock.lock()
        guard !metricKitRegistered else {
            lock.unlock()
            return
        }
        metricKitRegistered = true
        lock.unlock()
        MXMetricManager.shared.add(self)
    }

    // MARK: - Helpers

    fileprivate static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    fileprivate static func shortTimeNow() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }

    fileprivate static func compactId(_ timestamp: String) -> String {
        let digits = timestamp.filter { $0.isNumber }
        return String(digits.prefix(14)).isEmpty ? "0" : String(digits.prefix(14))
    }

    fileprivate static func readAppVersionLabel() -> String {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String) ?? ""
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        if !shortVersion.isEmpty && !build.isEmpty { return "\(shortVersion) (\(build))" }
        if !shortVersion.isEmpty { return shortVersion }
        if !build.isEmpty { return build }
        return "Unknown"
    }

    fileprivate static func readDeviceSummary() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let osLabel = "iOS \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        let ramMb = ProcessInfo.processInfo.physicalMemory / (1024 * 1024)
        return "\(machine) · \(osLabel) · \(ramMb) MB RAM"
    }

    fileprivate static func readPhysFootprintMb() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    fileprivate static func readAvailableMemoryMb() -> Int {
        if #available(iOS 13.0, *) {
            let bytes = os_proc_available_memory()
            return Int(bytes / (1024 * 1024))
        }
        return -1
    }

    private static func extractLineValue(_ text: String, prefix: String) -> String? {
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func extractSection(_ text: String, between start: String, and end: String) -> String {
        guard let startRange = text.range(of: start) else { return "" }
        let afterStart = text[startRange.upperBound...]
        if let endRange = afterStart.range(of: end) {
            return String(afterStart[..<endRange.lowerBound])
        }
        return String(afterStart)
    }

    private static func extractSection(_ text: String, after marker: String) -> String {
        guard let range = text.range(of: marker) else { return "" }
        return String(text[range.upperBound...])
    }
}

@available(iOS 14.0, *)
extension CrashReporterNative: MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var records: [NativeCrashRecordDTO] = []
        let formatter = ISO8601DateFormatter()

        for payload in payloads {
            let ts = formatter.string(from: payload.timeStampEnd)

            if let crashes = payload.crashDiagnostics {
                for (idx, crash) in crashes.enumerated() {
                    let reason = [
                        crash.terminationReason.map { "Termination: \($0)" },
                        crash.signal.map { "Signal: \($0)" },
                        crash.exceptionType.map { "ExceptionType: \($0)" },
                        crash.exceptionCode.map { "ExceptionCode: \($0)" },
                    ].compactMap { $0 }.joined(separator: " · ")

                    let tree = String(data: crash.callStackTree.jsonRepresentation(), encoding: .utf8) ?? ""
                    let cappedTree = tree.count > 12_000 ? String(tree.prefix(12_000)) + "\n… (truncated)" : tree
                    let version = "\(crash.applicationVersion) (\(crash.metaData.applicationBuildVersion))"
                    let device = "\(crash.metaData.deviceType) · \(crash.metaData.osVersion)"
                    let details = [
                        crash.virtualMemoryRegionInfo.map { "VM Region: \($0)" },
                        cappedTree.isEmpty ? nil : "CallStackTree JSON:\n\(cappedTree)",
                    ].compactMap { $0 }.joined(separator: "\n\n")

                    records.append(NativeCrashRecordDTO(
                        id: "mk-crash-\(CrashReporterNative.compactId(ts))-\(idx)",
                        timestamp: ts,
                        kind: "MetricKit Crash",
                        reason: reason.isEmpty ? "iOS MetricKit crash diagnostic" : reason,
                        appVersion: version,
                        device: device,
                        memory: "",
                        thread: "See CallStackTree",
                        stackTrace: details,
                        recentLogs: ""
                    ))
                }
            }

            if let hangs = payload.hangDiagnostics {
                for (idx, hang) in hangs.enumerated() {
                    let duration = hang.hangDuration.value
                    let tree = String(data: hang.callStackTree.jsonRepresentation(), encoding: .utf8) ?? ""
                    let cappedTree = tree.count > 8_000 ? String(tree.prefix(8_000)) + "\n… (truncated)" : tree
                    let version = "\(hang.applicationVersion) (\(hang.metaData.applicationBuildVersion))"
                    let device = "\(hang.metaData.deviceType) · \(hang.metaData.osVersion)"
                    records.append(NativeCrashRecordDTO(
                        id: "mk-hang-\(CrashReporterNative.compactId(ts))-\(idx)",
                        timestamp: ts,
                        kind: "MetricKit Hang",
                        reason: String(format: "Main thread hung for %.2f s", duration),
                        appVersion: version,
                        device: device,
                        memory: "",
                        thread: "Main thread",
                        stackTrace: cappedTree,
                        recentLogs: ""
                    ))
                }
            }
        }

        guard !records.isEmpty else { return }
        lock.lock()
        var existing: [NativeCrashRecordDTO] = []
        if let data = try? Data(contentsOf: pendingMetricKitURL),
           let decoded = try? JSONDecoder().decode([NativeCrashRecordDTO].self, from: data) {
            existing = decoded
        }
        let merged = records + existing
        if let encoded = try? JSONEncoder().encode(merged) {
            try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try? encoded.write(to: pendingMetricKitURL, options: .atomic)
        }
        lock.unlock()
    }
}
