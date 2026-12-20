package com.nuvio.app.core.logging

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

private val desktopReportsFile: File by lazy {
    val home = System.getProperty("user.home").orEmpty()
    val dir = if (home.isNotBlank()) File(home, ".nuvio") else File(System.getProperty("java.io.tmpdir"), "nuvio")
    dir.mkdirs()
    File(dir, "crash_reports.json")
}

private var desktopHandlerInstalled = false

internal actual fun loadCrashReportsPayload(): String? =
    runCatching { if (desktopReportsFile.exists()) desktopReportsFile.readText(Charsets.UTF_8) else null }.getOrNull()

internal actual fun saveCrashReportsPayload(payload: String) {
    runCatching {
        desktopReportsFile.parentFile?.mkdirs()
        desktopReportsFile.writeText(payload, Charsets.UTF_8)
    }
}

internal actual fun currentCrashTimestampIso(): String {
    val formatter = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
    formatter.timeZone = TimeZone.getTimeZone("UTC")
    return formatter.format(Date())
}

internal actual fun crashAppVersionLabel(): String = "Desktop"

internal actual fun crashDeviceSummary(): String =
    "${System.getProperty("os.name")} ${System.getProperty("os.version")} (${System.getProperty("os.arch")})"

internal actual fun crashMemorySummary(): String {
    val runtime = Runtime.getRuntime()
    val usedMb = (runtime.totalMemory() - runtime.freeMemory()) / (1024L * 1024L)
    val maxMb = runtime.maxMemory() / (1024L * 1024L)
    return "Heap ${usedMb}/${maxMb} MB"
}

internal actual fun crashPlatformName(): String = "Desktop"

internal actual fun currentCrashThreadName(): String = Thread.currentThread().name

internal actual fun installPlatformCrashHandlers() {
    if (desktopHandlerInstalled) return
    desktopHandlerInstalled = true
    val previous = Thread.getDefaultUncaughtExceptionHandler()
    Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
        runCatching {
            CrashReporter.recordThrowable(
                throwable = throwable,
                kind = "Unhandled Exception",
                threadName = thread.name,
            )
        }
        previous?.uncaughtException(thread, throwable)
    }
}

internal actual fun onPlatformCrashLogLine(level: InAppLogLevel, line: String) {}

internal actual fun collectPendingNativeCrashReports(): List<CrashReportRecord> = emptyList()

internal actual fun clearPlatformPendingCrashData() {}
