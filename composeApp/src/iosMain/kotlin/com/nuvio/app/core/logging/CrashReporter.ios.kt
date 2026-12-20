package com.nuvio.app.core.logging

import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.serialization.json.Json
import platform.Foundation.NSApplicationSupportDirectory
import platform.Foundation.NSBundle
import platform.Foundation.NSDate
import platform.Foundation.NSDateFormatter
import platform.Foundation.NSFileManager
import platform.Foundation.NSLocale
import platform.Foundation.NSProcessInfo
import platform.Foundation.NSSearchPathForDirectoriesInDomains
import platform.Foundation.NSString
import platform.Foundation.NSThread
import platform.Foundation.NSTimeZone
import platform.Foundation.NSUTF8StringEncoding
import platform.Foundation.NSUserDomainMask
import platform.Foundation.create
import platform.Foundation.stringWithContentsOfFile
import platform.Foundation.timeZoneForSecondsFromGMT
import platform.Foundation.writeToFile
import platform.UIKit.UIDevice
import kotlin.concurrent.Volatile
import kotlin.experimental.ExperimentalNativeApi
import kotlin.native.setUnhandledExceptionHook
import kotlin.native.terminateWithUnhandledException

/**
 * Implemented in Swift (`CrashReporterNative.swift`) and registered early in `iOSApp.init()`
 * so Objective-C NSExceptions, POSIX fatal signals, MetricKit diagnostics, memory warnings,
 * and unclean foreground exits share the exact same persistent store as Kotlin crashes.
 */
interface NuvioCrashNativeBridge {
    fun loadReportsJson(): String?
    fun saveReportsJson(payload: String)
    fun ingestPendingNativeCrashesJson(): String?
    fun onLogLine(level: String, line: String)
    fun currentAppVersion(): String
    fun currentDeviceSummary(): String
    fun currentMemorySummary(): String
    fun clearPendingCrashData()
}

object NuvioCrashNativeBridgeRegistry {
    @Volatile
    internal var bridge: NuvioCrashNativeBridge? = null

    fun register(bridge: NuvioCrashNativeBridge) {
        this.bridge = bridge
        CrashReporter.initialize()
    }
}

private val pendingJson = Json {
    ignoreUnknownKeys = true
}

@Volatile
private var kotlinHookInstalled = false

@Volatile
private var recordingUnhandledException = false

private fun fallbackReportsPath(): String {
    val support = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory,
        NSUserDomainMask,
        true,
    ).firstOrNull() as? String
    val root = if (!support.isNullOrBlank()) {
        "$support/NuvioCrashReports"
    } else {
        "${platform.Foundation.NSHomeDirectory()}/Library/Application Support/NuvioCrashReports"
    }
    return "$root/reports.json"
}

@OptIn(ExperimentalForeignApi::class)
internal actual fun loadCrashReportsPayload(): String? {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        return runCatching { bridge.loadReportsJson() }.getOrNull()
    }
    val path = fallbackReportsPath()
    return NSString.stringWithContentsOfFile(path, NSUTF8StringEncoding, null)
}

@OptIn(ExperimentalForeignApi::class)
internal actual fun saveCrashReportsPayload(payload: String) {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        runCatching { bridge.saveReportsJson(payload) }
        return
    }
    val path = fallbackReportsPath()
    val dir = path.substringBeforeLast('/')
    NSFileManager.defaultManager.createDirectoryAtPath(dir, true, null, null)
    NSString.create(string = payload).writeToFile(path, true, NSUTF8StringEncoding, null)
}

internal actual fun currentCrashTimestampIso(): String {
    val formatter = NSDateFormatter()
    formatter.locale = NSLocale(localeIdentifier = "en_US_POSIX")
    formatter.timeZone = NSTimeZone.timeZoneForSecondsFromGMT(0)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    return formatter.stringFromDate(NSDate())
}

internal actual fun crashAppVersionLabel(): String {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        val value = runCatching { bridge.currentAppVersion() }.getOrNull()
        if (!value.isNullOrBlank()) return value
    }
    val info = NSBundle.mainBundle.infoDictionary
    val shortVersion = info?.get("CFBundleShortVersionString")?.toString().orEmpty()
    val build = info?.get("CFBundleVersion")?.toString().orEmpty()
    return when {
        shortVersion.isNotBlank() && build.isNotBlank() -> "$shortVersion ($build)"
        shortVersion.isNotBlank() -> shortVersion
        build.isNotBlank() -> build
        else -> "Unknown"
    }
}

internal actual fun crashDeviceSummary(): String {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        val value = runCatching { bridge.currentDeviceSummary() }.getOrNull()
        if (!value.isNullOrBlank()) return value
    }
    val device = UIDevice.currentDevice
    val ramMb = NSProcessInfo.processInfo.physicalMemory / (1024uL * 1024uL)
    return "${device.model} · ${device.systemName} ${device.systemVersion} · $ramMb MB RAM"
}

internal actual fun crashMemorySummary(): String {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        return runCatching { bridge.currentMemorySummary() }.getOrDefault("")
    }
    return ""
}

internal actual fun crashPlatformName(): String = "iOS"

internal actual fun currentCrashThreadName(): String {
    val thread = NSThread.currentThread
    val name = thread.name?.takeIf { it.isNotBlank() }
    return when {
        thread.isMainThread -> name?.let { "main ($it)" } ?: "main"
        name != null -> name
        else -> "worker"
    }
}

@OptIn(ExperimentalNativeApi::class)
internal actual fun installPlatformCrashHandlers() {
    if (kotlinHookInstalled) return
    kotlinHookInstalled = true
    setUnhandledExceptionHook { throwable ->
        if (!recordingUnhandledException) {
            recordingUnhandledException = true
            runCatching {
                CrashReporter.recordThrowable(
                    throwable = throwable,
                    kind = "Kotlin/Native Exception",
                    threadName = currentCrashThreadName(),
                )
            }
        }
        terminateWithUnhandledException(throwable)
    }
}

internal actual fun onPlatformCrashLogLine(level: InAppLogLevel, line: String) {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        runCatching { bridge.onLogLine(level.label, line) }
    }
}

internal actual fun collectPendingNativeCrashReports(): List<CrashReportRecord> {
    val raw = NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        runCatching { bridge.ingestPendingNativeCrashesJson() }.getOrNull()
    } ?: return emptyList()
    if (raw.isBlank()) return emptyList()
    return runCatching {
        pendingJson.decodeFromString<List<CrashReportRecord>>(raw)
    }.getOrDefault(emptyList())
}

internal actual fun clearPlatformPendingCrashData() {
    NuvioCrashNativeBridgeRegistry.bridge?.let { bridge ->
        runCatching { bridge.clearPendingCrashData() }
    }
}
