package com.nuvio.app.core.logging

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import com.nuvio.app.core.build.AppVersionConfig
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

object CrashReporterPlatform {
    @Volatile
    private var appContext: Context? = null

    fun initialize(context: Context) {
        appContext = context.applicationContext
        CrashReporter.initialize()
    }

    internal fun context(): Context? = appContext
}

private const val CRASH_REPORTS_FILE = "nuvio_crash_reports.json"

@Volatile
private var androidHandlerInstalled = false

@Volatile
private var handlingUncaught = false

private val fileLock = Any()

private fun reportsFile(): File? {
    val ctx = CrashReporterPlatform.context() ?: return null
    return File(ctx.filesDir, CRASH_REPORTS_FILE)
}

internal actual fun loadCrashReportsPayload(): String? = synchronized(fileLock) {
    val file = reportsFile() ?: return@synchronized null
    if (!file.exists()) return@synchronized null
    runCatching { file.readText(Charsets.UTF_8) }.getOrNull()
}

internal actual fun saveCrashReportsPayload(payload: String) {
    synchronized(fileLock) {
        val file = reportsFile() ?: return@synchronized
        runCatching {
            val tmp = File(file.parentFile, "$CRASH_REPORTS_FILE.tmp")
            tmp.writeText(payload, Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(payload, Charsets.UTF_8)
                tmp.delete()
            }
        }
    }
}

internal actual fun currentCrashTimestampIso(): String {
    val formatter = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
    formatter.timeZone = TimeZone.getTimeZone("UTC")
    return formatter.format(Date())
}

internal actual fun crashAppVersionLabel(): String =
    "${AppVersionConfig.VERSION_NAME} (${AppVersionConfig.VERSION_CODE})"

internal actual fun crashDeviceSummary(): String {
    val manufacturer = Build.MANUFACTURER.orEmpty().trim()
    val model = Build.MODEL.orEmpty().trim()
    val deviceName = if (model.startsWith(manufacturer, ignoreCase = true)) {
        model
    } else {
        "$manufacturer $model".trim()
    }
    val totalRamMb = runCatching {
        val ctx = CrashReporterPlatform.context() ?: return@runCatching null
        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return@runCatching null
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        info.totalMem / (1024L * 1024L)
    }.getOrNull()
    val ramPart = totalRamMb?.let { " · ${it} MB RAM" }.orEmpty()
    return "$deviceName · Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})$ramPart"
}

internal actual fun crashMemorySummary(): String {
    val runtime = Runtime.getRuntime()
    val usedMb = (runtime.totalMemory() - runtime.freeMemory()) / (1024L * 1024L)
    val maxMb = runtime.maxMemory() / (1024L * 1024L)
    val availMb = runCatching {
        val ctx = CrashReporterPlatform.context() ?: return@runCatching null
        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager ?: return@runCatching null
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        info.availMem / (1024L * 1024L)
    }.getOrNull()
    return if (availMb != null) {
        "Heap ${usedMb}/${maxMb} MB · System free ${availMb} MB"
    } else {
        "Heap ${usedMb}/${maxMb} MB"
    }
}

internal actual fun crashPlatformName(): String = "Android"

internal actual fun currentCrashThreadName(): String = Thread.currentThread().name

internal actual fun installPlatformCrashHandlers() {
    if (androidHandlerInstalled) return
    androidHandlerInstalled = true
    val previous = Thread.getDefaultUncaughtExceptionHandler()
    Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
        if (!handlingUncaught) {
            handlingUncaught = true
            runCatching {
                CrashReporter.recordThrowable(
                    throwable = throwable,
                    kind = "Unhandled Exception",
                    threadName = thread.name,
                )
            }
        }
        previous?.uncaughtException(thread, throwable)
    }
}

internal actual fun onPlatformCrashLogLine(level: InAppLogLevel, line: String) {
    // Android captures InAppLogger lines directly when the uncaught exception handler runs.
}

internal actual fun collectPendingNativeCrashReports(): List<CrashReportRecord> = emptyList()

internal actual fun clearPlatformPendingCrashData() {
    // Nothing separate to clear on Android.
}
