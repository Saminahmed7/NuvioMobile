package com.nuvio.app.core.logging

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

internal expect fun loadCrashReportsPayload(): String?
internal expect fun saveCrashReportsPayload(payload: String)
internal expect fun currentCrashTimestampIso(): String
internal expect fun crashAppVersionLabel(): String
internal expect fun crashDeviceSummary(): String
internal expect fun crashMemorySummary(): String
internal expect fun installPlatformCrashHandlers()
internal expect fun onPlatformCrashLogLine(level: InAppLogLevel, line: String)
internal expect fun collectPendingNativeCrashReports(): List<CrashReportRecord>
internal expect fun crashPlatformName(): String
internal expect fun currentCrashThreadName(): String
internal expect fun clearPlatformPendingCrashData()

/**
 * Persistent on-device crash record shown under Settings -> Advanced -> Debugging -> Crash Reports.
 *
 * Stored locally only (Application Support on iOS, private filesDir on Android) so users can
 * inspect and copy crash reports manually.
 */
@Serializable
data class CrashReportRecord(
    val id: String,
    val timestamp: String,
    val kind: String,
    val reason: String,
    val appVersion: String = "",
    val device: String = "",
    val memory: String = "",
    val thread: String = "",
    val stackTrace: String = "",
    val recentLogs: String = "",
) {
    fun formatForCopy(): String = buildString {
        appendLine("=== Nuvio Crash Report ===")
        appendLine("ID: $id")
        appendLine("Time: $timestamp")
        appendLine("Type: $kind")
        appendLine("Reason: $reason")
        if (appVersion.isNotBlank()) appendLine("App Version: $appVersion")
        if (device.isNotBlank()) appendLine("Device: $device")
        if (memory.isNotBlank()) appendLine("Memory: $memory")
        if (thread.isNotBlank()) appendLine("Thread: $thread")
        if (stackTrace.isNotBlank()) {
            appendLine()
            appendLine("--- Stack Trace / Details ---")
            appendLine(stackTrace.trimEnd())
        }
        if (recentLogs.isNotBlank()) {
            appendLine()
            appendLine("--- Recent Logs ---")
            appendLine(recentLogs.trimEnd())
        }
    }.trimEnd()
}

object CrashReporter {
    const val MAX_STORED_REPORTS: Int = 25
    private const val MAX_RECENT_LOG_LINES: Int = 80
    private const val MAX_STACK_TRACE_CHARS: Int = 16_000
    private const val MAX_RECENT_LOGS_CHARS: Int = 16_000

    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        prettyPrint = false
    }

    private val _reports = MutableStateFlow<List<CrashReportRecord>>(emptyList())
    val reports: StateFlow<List<CrashReportRecord>> = _reports.asStateFlow()

    private var initialized = false
    private var idSequence = 0L

    fun initialize() {
        if (!initialized) {
            initialized = true
            refresh()
            installPlatformCrashHandlers()
        } else {
            refresh()
        }
    }

    fun refresh() {
        val loaded = decodeReports(loadCrashReportsPayload())
        val pendingNative = runCatching { collectPendingNativeCrashReports() }.getOrDefault(emptyList())
        if (pendingNative.isNotEmpty()) {
            val existingIds = loaded.mapTo(HashSet()) { it.id }
            val uniquePending = pendingNative.filter { it.id !in existingIds }
            if (uniquePending.isNotEmpty()) {
                val merged = (uniquePending + loaded).take(MAX_STORED_REPORTS)
                _reports.value = merged
                persist(merged)
                return
            }
        }
        _reports.value = loaded.take(MAX_STORED_REPORTS)
    }

    fun onLogEntry(entry: InAppLogEntry) {
        runCatching { onPlatformCrashLogLine(entry.level, entry.line) }
    }

    fun recordThrowable(
        throwable: Throwable,
        kind: String = "Unhandled Exception",
        threadName: String = currentCrashThreadName(),
    ): CrashReportRecord {
        val reason = InAppLogger.throwableSummary(throwable)
        val stack = formatThrowableChain(throwable).take(MAX_STACK_TRACE_CHARS)
        val logs = buildRecentLogsSnapshot()
        return recordCrash(
            kind = kind,
            reason = reason,
            thread = threadName,
            stackTrace = stack,
            recentLogs = logs,
        )
    }

    fun recordCrash(
        kind: String,
        reason: String,
        thread: String = currentCrashThreadName(),
        stackTrace: String = "",
        recentLogs: String = buildRecentLogsSnapshot(),
        memory: String = crashMemorySummary(),
        timestamp: String = currentCrashTimestampIso(),
        appVersion: String = crashAppVersionLabel(),
        device: String = crashDeviceSummary(),
        id: String = nextReportId(timestamp),
    ): CrashReportRecord {
        val record = CrashReportRecord(
            id = id,
            timestamp = timestamp,
            kind = kind.trim().ifEmpty { "Crash" },
            reason = reason.trim().ifEmpty { "Unknown error" },
            appVersion = appVersion.trim(),
            device = device.trim(),
            memory = memory.trim(),
            thread = thread.trim(),
            stackTrace = stackTrace.trim().take(MAX_STACK_TRACE_CHARS),
            recentLogs = recentLogs.trim().take(MAX_RECENT_LOGS_CHARS),
        )
        // Load directly from disk as well in case the crash fired before initialize() finished.
        val existing = decodeReports(loadCrashReportsPayload())
        val updated = (listOf(record) + existing.filterNot { it.id == record.id })
            .take(MAX_STORED_REPORTS)
        _reports.value = updated
        persist(updated)
        return record
    }

    fun deleteReport(id: String) {
        val updated = _reports.value.filterNot { it.id == id }
        _reports.value = updated
        persist(updated)
    }

    fun clearAll() {
        _reports.value = emptyList()
        persist(emptyList())
        runCatching { clearPlatformPendingCrashData() }
    }

    fun formatSingleForCopy(report: CrashReportRecord): String = report.formatForCopy()

    fun formatAllForCopy(reports: List<CrashReportRecord> = _reports.value): String = buildString {
        appendLine("Nuvio Crash Reports Export")
        appendLine("Exported: ${currentCrashTimestampIso()}")
        appendLine("Platform: ${crashPlatformName()}")
        val version = crashAppVersionLabel()
        if (version.isNotBlank()) appendLine("App Version: $version")
        val device = crashDeviceSummary()
        if (device.isNotBlank()) appendLine("Device: $device")
        appendLine("Total Reports: ${reports.size}")
        if (reports.isEmpty()) {
            appendLine()
            appendLine("No crash reports recorded.")
        } else {
            reports.forEachIndexed { index, report ->
                appendLine()
                appendLine("-------------------- [${index + 1}/${reports.size}] --------------------")
                appendLine(report.formatForCopy())
            }
        }
    }.trimEnd()

    internal fun buildRecentLogsSnapshot(): String {
        val lines = InAppLogger.entries.value
            .takeLast(MAX_RECENT_LOG_LINES)
            .joinToString(separator = "\n") { it.line }
        return if (lines.length <= MAX_RECENT_LOGS_CHARS) {
            lines
        } else {
            "…\n" + lines.takeLast(MAX_RECENT_LOGS_CHARS)
        }
    }

    internal fun formatThrowableChain(throwable: Throwable): String = buildString {
        var current: Throwable? = throwable
        var depth = 0
        while (current != null && depth < 6) {
            if (depth > 0) appendLine("Caused by:")
            appendLine(current.stackTraceToString().trimEnd())
            val next = current.cause
            current = if (next === current) null else next
            depth++
        }
    }.trimEnd()

    private fun decodeReports(payload: String?): List<CrashReportRecord> {
        val raw = payload?.trim().orEmpty()
        if (raw.isEmpty()) return emptyList()
        return runCatching {
            json.decodeFromString<List<CrashReportRecord>>(raw)
        }.getOrDefault(emptyList())
    }

    private fun persist(records: List<CrashReportRecord>) {
        runCatching {
            val encoded = json.encodeToString(records)
            saveCrashReportsPayload(encoded)
        }
    }

    private fun nextReportId(timestamp: String): String {
        idSequence += 1L
        val compact = timestamp.filter { it.isDigit() }.take(14).ifEmpty { "0" }
        return "crash-$compact-$idSequence"
    }
}
