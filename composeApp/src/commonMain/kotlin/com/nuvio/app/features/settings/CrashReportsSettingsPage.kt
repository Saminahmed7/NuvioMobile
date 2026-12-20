package com.nuvio.app.features.settings

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.nuvio.app.core.logging.CrashReportRecord
import com.nuvio.app.core.logging.CrashReporter
import com.nuvio.app.core.ui.DialogButton
import com.nuvio.app.core.ui.DialogButtonStyle
import com.nuvio.app.core.ui.DialogButtons
import com.nuvio.app.core.ui.DialogSurface
import kotlinx.coroutines.delay
import nuvio.composeapp.generated.resources.Res
import nuvio.composeapp.generated.resources.action_cancel
import nuvio.composeapp.generated.resources.settings_crash_reports_clear_all
import nuvio.composeapp.generated.resources.settings_crash_reports_clear_all_description
import nuvio.composeapp.generated.resources.settings_crash_reports_clear_confirm_body
import nuvio.composeapp.generated.resources.settings_crash_reports_clear_confirm_button
import nuvio.composeapp.generated.resources.settings_crash_reports_clear_confirm_title
import nuvio.composeapp.generated.resources.settings_crash_reports_copied
import nuvio.composeapp.generated.resources.settings_crash_reports_copy_all
import nuvio.composeapp.generated.resources.settings_crash_reports_copy_all_description
import nuvio.composeapp.generated.resources.settings_crash_reports_copy_one
import nuvio.composeapp.generated.resources.settings_crash_reports_delete_one
import nuvio.composeapp.generated.resources.settings_crash_reports_empty
import nuvio.composeapp.generated.resources.settings_crash_reports_hide_details
import nuvio.composeapp.generated.resources.settings_crash_reports_info
import nuvio.composeapp.generated.resources.settings_crash_reports_section_actions
import nuvio.composeapp.generated.resources.settings_crash_reports_section_history
import nuvio.composeapp.generated.resources.settings_crash_reports_show_details
import org.jetbrains.compose.resources.stringResource

internal fun LazyListScope.crashReportsSettingsContent(
    isTablet: Boolean,
) {
    item {
        CrashReportsContent(isTablet = isTablet)
    }
}

@Composable
private fun CrashReportsContent(isTablet: Boolean) {
    val clipboardManager = LocalClipboardManager.current
    val reports by CrashReporter.reports.collectAsState()
    var showClearConfirm by rememberSaveable { mutableStateOf(false) }
    var copiedAll by remember { mutableStateOf(false) }
    var copiedReportId by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(Unit) {
        CrashReporter.refresh()
    }

    LaunchedEffect(copiedAll) {
        if (copiedAll) {
            delay(2_000L)
            copiedAll = false
        }
    }

    LaunchedEffect(copiedReportId) {
        if (copiedReportId != null) {
            delay(2_000L)
            copiedReportId = null
        }
    }

    Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
        SettingsSection(
            title = stringResource(Res.string.settings_crash_reports_section_actions),
            isTablet = isTablet,
        ) {
            SettingsGroup(isTablet = isTablet) {
                SettingsNavigationRow(
                    title = if (copiedAll) {
                        stringResource(Res.string.settings_crash_reports_copied)
                    } else {
                        stringResource(Res.string.settings_crash_reports_copy_all)
                    },
                    description = stringResource(
                        Res.string.settings_crash_reports_copy_all_description,
                        reports.size,
                    ),
                    enabled = reports.isNotEmpty(),
                    isTablet = isTablet,
                    onClick = {
                        clipboardManager.setText(
                            AnnotatedString(CrashReporter.formatAllForCopy(reports)),
                        )
                        copiedAll = true
                    },
                )
                SettingsGroupDivider(isTablet = isTablet)
                SettingsNavigationRow(
                    title = stringResource(Res.string.settings_crash_reports_clear_all),
                    description = stringResource(Res.string.settings_crash_reports_clear_all_description),
                    enabled = reports.isNotEmpty(),
                    isTablet = isTablet,
                    onClick = { showClearConfirm = true },
                )
                SettingsGroupDivider(isTablet = isTablet)
                Text(
                    text = stringResource(Res.string.settings_crash_reports_info),
                    modifier = Modifier.padding(
                        horizontal = if (isTablet) 20.dp else 16.dp,
                        vertical = 12.dp,
                    ),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }

        SettingsSection(
            title = stringResource(Res.string.settings_crash_reports_section_history),
            isTablet = isTablet,
        ) {
            SettingsGroup(isTablet = isTablet) {
                if (reports.isEmpty()) {
                    Text(
                        text = stringResource(Res.string.settings_crash_reports_empty),
                        modifier = Modifier.padding(
                            horizontal = if (isTablet) 20.dp else 16.dp,
                            vertical = 20.dp,
                        ),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                } else {
                    reports.forEachIndexed { index, report ->
                        if (index > 0) {
                            SettingsGroupDivider(isTablet = isTablet)
                        }
                        CrashReportCard(
                            report = report,
                            isTablet = isTablet,
                            copied = copiedReportId == report.id,
                            onCopy = {
                                clipboardManager.setText(
                                    AnnotatedString(CrashReporter.formatSingleForCopy(report)),
                                )
                                copiedReportId = report.id
                            },
                            onDelete = { CrashReporter.deleteReport(report.id) },
                        )
                    }
                }
            }
        }
    }

    if (showClearConfirm) {
        DialogSurface(
            onDismissRequest = { showClearConfirm = false },
            title = stringResource(Res.string.settings_crash_reports_clear_confirm_title),
            message = stringResource(Res.string.settings_crash_reports_clear_confirm_body),
        ) {
            DialogButtons {
                DialogButton(
                    text = stringResource(Res.string.action_cancel),
                    onClick = { showClearConfirm = false },
                )
                DialogButton(
                    text = stringResource(Res.string.settings_crash_reports_clear_confirm_button),
                    style = DialogButtonStyle.Primary,
                    onClick = {
                        CrashReporter.clearAll()
                        showClearConfirm = false
                    },
                )
            }
        }
    }
}

@Composable
private fun CrashReportCard(
    report: CrashReportRecord,
    isTablet: Boolean,
    copied: Boolean,
    onCopy: () -> Unit,
    onDelete: () -> Unit,
) {
    var expanded by rememberSaveable(report.id) { mutableStateOf(false) }
    val horizontalPad = if (isTablet) 20.dp else 16.dp
    val colorScheme = MaterialTheme.colorScheme

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = horizontalPad, vertical = 14.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Surface(
                color = colorScheme.errorContainer.copy(alpha = 0.7f),
                contentColor = colorScheme.onErrorContainer,
                shape = RoundedCornerShape(999.dp),
            ) {
                Text(
                    text = report.kind,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Text(
                text = report.timestamp,
                style = MaterialTheme.typography.labelSmall,
                color = colorScheme.onSurfaceVariant,
            )
        }

        Text(
            text = report.reason,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
            color = colorScheme.onSurface,
            maxLines = if (expanded) Int.MAX_VALUE else 3,
            overflow = TextOverflow.Ellipsis,
        )

        val metaLine = remember(report.appVersion, report.memory) {
            listOf(report.appVersion, report.memory)
                .filter { it.isNotBlank() }
                .joinToString(separator = " · ")
        }
        if (metaLine.isNotBlank()) {
            Text(
                text = metaLine,
                style = MaterialTheme.typography.bodySmall,
                color = colorScheme.onSurfaceVariant,
            )
        }

        Row(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            CrashActionChip(
                label = if (copied) {
                    stringResource(Res.string.settings_crash_reports_copied)
                } else {
                    stringResource(Res.string.settings_crash_reports_copy_one)
                },
                emphasized = true,
                onClick = onCopy,
            )
            CrashActionChip(
                label = if (expanded) {
                    stringResource(Res.string.settings_crash_reports_hide_details)
                } else {
                    stringResource(Res.string.settings_crash_reports_show_details)
                },
                emphasized = false,
                onClick = { expanded = !expanded },
            )
            CrashActionChip(
                label = stringResource(Res.string.settings_crash_reports_delete_one),
                emphasized = false,
                onClick = onDelete,
            )
        }

        if (expanded) {
            val formatted = remember(report) { report.formatForCopy() }
            Surface(
                color = colorScheme.surfaceVariant.copy(alpha = 0.4f),
                shape = RoundedCornerShape(12.dp),
                border = BorderStroke(1.dp, colorScheme.outlineVariant),
                modifier = Modifier.fillMaxWidth(),
            ) {
                SelectionContainer {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 120.dp, max = if (isTablet) 420.dp else 320.dp)
                            .horizontalScroll(rememberScrollState())
                            .verticalScroll(rememberScrollState())
                            .padding(12.dp),
                    ) {
                        Text(
                            text = formatted,
                            modifier = Modifier.widthIn(min = if (isTablet) 640.dp else 460.dp),
                            style = MaterialTheme.typography.bodySmall,
                            color = colorScheme.onSurface,
                            fontFamily = FontFamily.Monospace,
                            softWrap = false,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun CrashActionChip(
    label: String,
    emphasized: Boolean,
    onClick: () -> Unit,
) {
    val colorScheme = MaterialTheme.colorScheme
    Surface(
        color = if (emphasized) colorScheme.primaryContainer else colorScheme.surfaceVariant.copy(alpha = 0.45f),
        contentColor = if (emphasized) colorScheme.onPrimaryContainer else colorScheme.onSurfaceVariant,
        shape = RoundedCornerShape(999.dp),
        border = BorderStroke(
            1.dp,
            if (emphasized) colorScheme.primary.copy(alpha = 0.55f) else colorScheme.outlineVariant,
        ),
        modifier = Modifier.clickable(onClick = onClick),
    ) {
        Text(
            text = label,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
            style = MaterialTheme.typography.labelMedium,
            fontWeight = if (emphasized) FontWeight.SemiBold else FontWeight.Medium,
        )
    }
}
