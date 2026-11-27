package com.ct106.flux_remote.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.ct106.flux_remote.R
import com.ct106.flux_remote.core.FirewallParser
import com.ct106.flux_remote.core.RemoteAPIClient
import com.ct106.flux_remote.core.ServerConfig
import com.ct106.flux_remote.core.ServerManager
import com.ct106.flux_remote.model.FirewallApplyRequest
import com.ct106.flux_remote.model.FirewallPolicy
import com.ct106.flux_remote.model.FirewallRequestException
import com.ct106.flux_remote.model.FirewallRule
import com.ct106.flux_remote.model.FirewallStatus
import com.ct106.flux_remote.ui.components.ConfirmationDialog
import com.ct106.flux_remote.ui.components.LoadingView
import com.ct106.flux_remote.ui.components.ServerSwitcherTitle
import kotlinx.coroutines.launch

private data class DraftRule(val id: Long, val rule: FirewallRule)

private data class RuleEditorState(
    val targetId: Long?,
    val enabled: Boolean,
    val action: String,
    val proto: String,
    val sourcesText: String,
    val portsText: String,
    val description: String,
    val error: String? = null
)

private val AllowColor = Color(0xFF34C759)
private val DenyColor = Color(0xFFFF3B30)
private val WarnColor = Color(0xFFFF9500)

@Composable
private fun firewallErrorMessage(code: String): String = stringResource(
    when (code) {
        "unauthorized", "forbidden" -> R.string.firewall_access_denied
        "setup_required" -> R.string.firewall_setup
        "permission_denied" -> R.string.firewall_permission_denied
        "upgrade_required" -> R.string.firewall_upgrade
        "conflict" -> R.string.firewall_conflict
        "management_access" -> R.string.firewall_blocked
        "request_size", "rule_limit" -> R.string.firewall_limit
        "not_supported" -> R.string.firewall_not_supported
        "invalid_request", "unsupported_media_type", "policy", "rule", "port", "sources", "source_address" ->
            R.string.firewall_invalid
        else -> R.string.firewall_unavailable
    }
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FirewallScreen(
    apiClient: RemoteAPIClient,
    serverManager: ServerManager,
    onSelectServer: (ServerConfig) -> Unit,
    onManageServers: () -> Unit,
    onBack: () -> Unit
) {
    val scope = rememberCoroutineScope()

    var saved by remember { mutableStateOf<FirewallStatus?>(null) }
    var draftRules by remember { mutableStateOf<List<DraftRule>>(emptyList()) }
    var nextId by remember { mutableLongStateOf(1L) }
    var isBusy by remember { mutableStateOf(true) }
    var isConflict by remember { mutableStateOf(false) }
    var errorCode by remember { mutableStateOf<String?>(null) }
    var showApplied by remember { mutableStateOf(false) }
    var editor by remember { mutableStateOf<RuleEditorState?>(null) }
    var showDisableConfirm by remember { mutableStateOf(false) }

    val currentSaved = saved
    val draftPolicy = currentSaved?.let { FirewallPolicy(enabled = it.policy.enabled, rules = draftRules.map(DraftRule::rule)) }
    val isDirty = currentSaved != null && draftPolicy != currentSaved.policy
    val editingLocked = isBusy || isConflict

    fun load(status: FirewallStatus, applied: Boolean) {
        saved = status
        draftRules = status.policy.rules.mapIndexed { i, rule -> DraftRule(nextId + i, rule) }
        nextId += status.policy.rules.size
        isConflict = false
        errorCode = null
        showApplied = applied
    }

    fun fail(e: Exception) {
        val code = (e as? FirewallRequestException)?.code ?: "unavailable"
        errorCode = code
        if (code == "conflict") isConflict = true
        showApplied = false
    }

    fun reload(install: Boolean = false) {
        scope.launch {
            isBusy = true
            errorCode = null
            showApplied = false
            try {
                load(apiClient.firewallRequest(if (install) "POST" else "GET"), applied = false)
            } catch (e: Exception) {
                fail(e)
            }
            isBusy = false
        }
    }

    fun apply(policy: FirewallPolicy?) {
        val base = saved ?: return
        policy ?: return
        scope.launch {
            isBusy = true
            errorCode = null
            showApplied = false
            try {
                load(apiClient.firewallRequest("PUT", FirewallApplyRequest(base.revision, policy)), applied = true)
            } catch (e: Exception) {
                fail(e)
            }
            isBusy = false
        }
    }

    fun markEdited() {
        showApplied = false
        if (!isConflict) errorCode = null
    }

    fun move(id: Long, offset: Int) {
        val index = draftRules.indexOfFirst { it.id == id }
        val target = index + offset
        if (index < 0 || target !in draftRules.indices) return
        draftRules = draftRules.toMutableList().apply { add(target, removeAt(index)) }
        markEdited()
    }

    fun openEditor(entry: DraftRule?) {
        val rule = entry?.rule ?: FirewallRule()
        editor = RuleEditorState(
            targetId = entry?.id,
            enabled = rule.enabled,
            action = rule.action,
            proto = rule.proto,
            sourcesText = rule.sources.joinToString("\n"),
            portsText = rule.ports,
            description = rule.description
        )
    }

    LaunchedEffect(Unit) { reload() }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    ServerSwitcherTitle(
                        title = stringResource(R.string.firewall_title),
                        serverManager = serverManager,
                        onSelectServer = onSelectServer,
                        onManageServers = onManageServers
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.Default.Menu, contentDescription = stringResource(R.string.modules))
                    }
                },
                actions = {
                    if (saved != null) {
                        IconButton(
                            onClick = { openEditor(null) },
                            enabled = !editingLocked && draftRules.size < FirewallParser.MAX_RULES
                        ) {
                            Icon(Icons.Default.Add, contentDescription = stringResource(R.string.firewall_add))
                        }
                    }
                    IconButton(onClick = { reload() }, enabled = !isBusy && (!isDirty || isConflict)) {
                        if (isBusy) CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                        else Icon(Icons.Default.Refresh, contentDescription = stringResource(R.string.refresh))
                    }
                }
            )
        }
    ) { padding ->
        Box(Modifier.fillMaxSize().padding(padding)) {
            if (saved == null && isBusy) {
                LoadingView()
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    errorCode?.let { code ->
                        item {
                            ErrorCard(
                                message = firewallErrorMessage(code),
                                showInstall = code in setOf("setup_required", "permission_denied", "upgrade_required"),
                                showRetry = saved == null,
                                isBusy = isBusy,
                                onInstall = { reload(install = true) },
                                onRetry = { reload() }
                            )
                        }
                    }

                    val status = saved
                    if (status != null) {
                        item {
                            StatusCard(
                                status = status,
                                isBusy = isBusy,
                                toggleEnabled = !isBusy && !isConflict && (status.policy.enabled || status.attached),
                                onToggle = {
                                    if (status.policy.enabled) showDisableConfirm = true
                                    else apply(draftPolicy?.copy(enabled = true))
                                }
                            )
                        }

                        item {
                            Column(Modifier.padding(top = 4.dp)) {
                                Text(
                                    stringResource(R.string.firewall_rules),
                                    style = MaterialTheme.typography.titleSmall,
                                    fontWeight = FontWeight.Bold
                                )
                                Text(
                                    stringResource(R.string.firewall_order_hint),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                        }

                        if (draftRules.isEmpty()) {
                            item {
                                Text(
                                    stringResource(R.string.firewall_empty),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier.padding(vertical = 16.dp)
                                )
                            }
                        } else {
                            itemsIndexed(draftRules, key = { _, entry -> entry.id }) { index, entry ->
                                RuleCard(
                                    index = index,
                                    rule = entry.rule,
                                    isFirst = index == 0,
                                    isLast = index == draftRules.lastIndex,
                                    locked = editingLocked,
                                    onToggle = { enabled ->
                                        draftRules = draftRules.map { if (it.id == entry.id) it.copy(rule = it.rule.copy(enabled = enabled)) else it }
                                        markEdited()
                                    },
                                    onEdit = { openEditor(entry) },
                                    onDelete = {
                                        draftRules = draftRules.filterNot { it.id == entry.id }
                                        markEdited()
                                    },
                                    onMove = { offset -> move(entry.id, offset) }
                                )
                            }
                        }

                        if (isDirty || isConflict || !status.policy.enabled || !status.inSync || showApplied) {
                            item {
                                ApplyBar(
                                    isDirty = isDirty,
                                    isConflict = isConflict,
                                    showApplied = showApplied,
                                    applyEnabled = !isBusy && !isConflict && (isDirty || !status.inSync) &&
                                        !(status.policy.enabled && !status.attached),
                                    isBusy = isBusy,
                                    onApply = { apply(draftPolicy) },
                                    onDiscard = {
                                        if (isConflict) {
                                            reload()
                                        } else {
                                            load(status, applied = false)
                                        }
                                    }
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    editor?.let { state ->
        RuleEditorSheet(
            initial = state,
            onDismiss = { editor = null },
            onCommit = { rule ->
                val target = state.targetId
                draftRules = if (target == null) {
                    draftRules + DraftRule(nextId++, rule)
                } else {
                    draftRules.map { if (it.id == target) it.copy(rule = rule) else it }
                }
                markEdited()
                editor = null
            }
        )
    }

    if (showDisableConfirm) {
        ConfirmationDialog(
            title = stringResource(R.string.firewall_disable_now),
            message = stringResource(R.string.firewall_disable_confirm),
            confirmText = stringResource(R.string.firewall_disable_now),
            isDestructive = true,
            onConfirm = {
                showDisableConfirm = false
                apply(draftPolicy?.copy(enabled = false))
            },
            onDismiss = { showDisableConfirm = false }
        )
    }
}

@Composable
private fun ErrorCard(
    message: String,
    showInstall: Boolean,
    showRetry: Boolean,
    isBusy: Boolean,
    onInstall: () -> Unit,
    onRetry: () -> Unit
) {
    Card(
        colors = CardDefaults.cardColors(containerColor = WarnColor.copy(alpha = 0.12f)),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.Top) {
                Icon(Icons.Default.Warning, contentDescription = null, tint = WarnColor, modifier = Modifier.size(20.dp))
                Spacer(Modifier.width(8.dp))
                Text(message, style = MaterialTheme.typography.bodyMedium)
            }
            if (showInstall) {
                Button(onClick = onInstall, enabled = !isBusy) {
                    if (isBusy) {
                        CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = MaterialTheme.colorScheme.onPrimary)
                        Spacer(Modifier.width(8.dp))
                    }
                    Text(stringResource(R.string.firewall_install))
                }
            } else if (showRetry) {
                OutlinedButton(onClick = onRetry, enabled = !isBusy) {
                    Text(stringResource(R.string.common_retry))
                }
            }
        }
    }
}

@Composable
private fun StatusCard(
    status: FirewallStatus,
    isBusy: Boolean,
    toggleEnabled: Boolean,
    onToggle: () -> Unit
) {
    Card(modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(Modifier.fillMaxWidth()) {
                StatusTile(
                    modifier = Modifier.weight(1f),
                    label = stringResource(R.string.firewall_system),
                    value = stringResource(if (status.pfEnabled) R.string.firewall_enabled else R.string.firewall_disabled),
                    color = if (status.pfEnabled) AllowColor else Color.Gray
                )
                StatusTile(
                    modifier = Modifier.weight(1f),
                    label = stringResource(R.string.firewall_rules),
                    value = stringResource(if (status.policy.enabled) R.string.firewall_enabled else R.string.firewall_disabled) +
                        " · " + stringResource(if (status.inSync) R.string.firewall_synced else R.string.firewall_drift),
                    color = when {
                        !status.policy.enabled -> Color.Gray
                        status.inSync -> AllowColor
                        else -> WarnColor
                    }
                )
            }

            if (!status.attached) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.Warning, contentDescription = null, tint = WarnColor, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(stringResource(R.string.firewall_missing), style = MaterialTheme.typography.bodySmall, color = WarnColor)
                }
            }

            val enabled = status.policy.enabled
            Button(
                onClick = onToggle,
                enabled = toggleEnabled,
                modifier = Modifier.fillMaxWidth(),
                colors = ButtonDefaults.buttonColors(containerColor = if (enabled) DenyColor else AllowColor)
            ) {
                if (isBusy) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                    Spacer(Modifier.width(8.dp))
                } else {
                    Icon(if (enabled) Icons.Default.RemoveModerator else Icons.Default.Shield, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                }
                Text(stringResource(if (enabled) R.string.firewall_disable_now else R.string.firewall_enable_now))
            }
        }
    }
}

@Composable
private fun StatusTile(modifier: Modifier, label: String, value: String, color: Color) {
    Column(modifier) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(8.dp).clip(CircleShape).background(color))
            Spacer(Modifier.width(6.dp))
            Text(value, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Text(label, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun RuleCard(
    index: Int,
    rule: FirewallRule,
    isFirst: Boolean,
    isLast: Boolean,
    locked: Boolean,
    onToggle: (Boolean) -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
    onMove: (Int) -> Unit
) {
    val isAllow = rule.action == "allow"
    val actionColor = if (isAllow) AllowColor else DenyColor
    val anyText = stringResource(R.string.firewall_any)
    var menuExpanded by remember { mutableStateOf(false) }

    Card(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (rule.enabled) 1f else 0.55f)
            .clickable(enabled = !locked, onClick = onEdit)
    ) {
        Row(Modifier.padding(start = 16.dp, top = 12.dp, bottom = 12.dp, end = 4.dp), verticalAlignment = Alignment.Top) {
            Text(
                "${index + 1}",
                style = MaterialTheme.typography.labelMedium,
                fontFamily = FontFamily.Monospace,
                fontWeight = FontWeight.Bold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.widthIn(min = 20.dp).padding(top = 2.dp)
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        stringResource(if (isAllow) R.string.firewall_allow else R.string.firewall_deny),
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.Bold,
                        color = actionColor,
                        modifier = Modifier
                            .clip(RoundedCornerShape(50))
                            .background(actionColor.copy(alpha = 0.14f))
                            .padding(horizontal = 8.dp, vertical = 2.dp)
                    )
                    Text(rule.proto.uppercase(), style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(
                        if (rule.ports == "*") anyText else rule.ports,
                        style = MaterialTheme.typography.bodyMedium,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                Text(
                    "${stringResource(R.string.firewall_sources)}: " +
                        if (rule.sources.firstOrNull() == "any") anyText else rule.sources.joinToString(", "),
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = FontFamily.Monospace,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 3,
                    overflow = TextOverflow.Ellipsis
                )
                if (rule.description.isNotEmpty()) {
                    Text(
                        rule.description,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.outline,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
            Switch(checked = rule.enabled, onCheckedChange = onToggle, enabled = !locked)
            Box {
                IconButton(onClick = { menuExpanded = true }, enabled = !locked) {
                    Icon(Icons.Default.MoreVert, contentDescription = null)
                }
                DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.firewall_up)) },
                        leadingIcon = { Icon(Icons.Default.ArrowUpward, null) },
                        enabled = !isFirst,
                        onClick = { menuExpanded = false; onMove(-1) }
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.firewall_down)) },
                        leadingIcon = { Icon(Icons.Default.ArrowDownward, null) },
                        enabled = !isLast,
                        onClick = { menuExpanded = false; onMove(1) }
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.edit)) },
                        leadingIcon = { Icon(Icons.Default.Edit, null) },
                        onClick = { menuExpanded = false; onEdit() }
                    )
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.delete), color = DenyColor) },
                        leadingIcon = { Icon(Icons.Default.Delete, null, tint = DenyColor) },
                        onClick = { menuExpanded = false; onDelete() }
                    )
                }
            }
        }
    }
}

@Composable
private fun ApplyBar(
    isDirty: Boolean,
    isConflict: Boolean,
    showApplied: Boolean,
    applyEnabled: Boolean,
    isBusy: Boolean,
    onApply: () -> Unit,
    onDiscard: () -> Unit
) {
    Column(Modifier.fillMaxWidth().padding(top = 4.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (showApplied) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.CheckCircle, contentDescription = null, tint = AllowColor, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text(stringResource(R.string.save_success), color = AllowColor, style = MaterialTheme.typography.bodyMedium)
            }
        }
        if (isDirty) {
            Text(stringResource(R.string.firewall_pending), style = MaterialTheme.typography.bodySmall, color = WarnColor)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (isDirty || isConflict) {
                OutlinedButton(onClick = onDiscard, enabled = !isBusy, modifier = Modifier.weight(1f)) {
                    Text(stringResource(if (isConflict) R.string.firewall_reload else R.string.firewall_discard), maxLines = 1)
                }
            }
            Button(onClick = onApply, enabled = applyEnabled, modifier = Modifier.weight(1f)) {
                if (isBusy) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = MaterialTheme.colorScheme.onPrimary)
                    Spacer(Modifier.width(8.dp))
                }
                Text(stringResource(R.string.firewall_apply), maxLines = 1)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
private fun RuleEditorSheet(
    initial: RuleEditorState,
    onDismiss: () -> Unit,
    onCommit: (FirewallRule) -> Unit
) {
    var state by remember(initial) { mutableStateOf(initial) }
    fun update(change: RuleEditorState.() -> RuleEditorState) {
        state = state.change().copy(error = null)
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
                .padding(bottom = 24.dp)
                .imePadding(),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = onDismiss) { Icon(Icons.Default.Close, contentDescription = stringResource(R.string.common_cancel)) }
                Text(
                    stringResource(if (initial.targetId == null) R.string.firewall_add else R.string.edit),
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f)
                )
                IconButton(onClick = {
                    when (val result = FirewallParser.parseRule(
                        state.enabled, state.action, state.proto, state.sourcesText, state.portsText, state.description
                    )) {
                        is FirewallParser.Result.Ok -> onCommit(result.value)
                        is FirewallParser.Result.Err -> state = state.copy(error = result.code)
                    }
                }) {
                    Icon(Icons.Default.Check, contentDescription = stringResource(R.string.common_confirm), tint = MaterialTheme.colorScheme.primary)
                }
            }

            state.error?.let { code ->
                Text(firewallErrorMessage(code), color = DenyColor, style = MaterialTheme.typography.bodyMedium)
            }

            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(stringResource(R.string.firewall_enabled), modifier = Modifier.weight(1f))
                Switch(checked = state.enabled, onCheckedChange = { v -> update { copy(enabled = v) } })
            }

            Text(stringResource(R.string.firewall_action), style = MaterialTheme.typography.labelLarge)
            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                listOf("allow" to R.string.firewall_allow, "deny" to R.string.firewall_deny).forEachIndexed { i, (value, label) ->
                    SegmentedButton(
                        selected = state.action == value,
                        onClick = { update { copy(action = value) } },
                        shape = SegmentedButtonDefaults.itemShape(i, 2)
                    ) { Text(stringResource(label)) }
                }
            }

            Text(stringResource(R.string.firewall_protocol), style = MaterialTheme.typography.labelLarge)
            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                listOf("tcp" to "TCP", "udp" to "UDP", "tcp/udp" to "TCP/UDP").forEachIndexed { i, (value, label) ->
                    SegmentedButton(
                        selected = state.proto == value,
                        onClick = { update { copy(proto = value) } },
                        shape = SegmentedButtonDefaults.itemShape(i, 3)
                    ) { Text(label) }
                }
            }

            OutlinedTextField(
                value = state.sourcesText,
                onValueChange = { v -> update { copy(sourcesText = v) } },
                label = { Text(stringResource(R.string.firewall_sources)) },
                placeholder = { Text("192.0.2.7, 2001:db8::/64") },
                supportingText = { Text(stringResource(R.string.firewall_source_hint)) },
                textStyle = LocalTextStyle.current.copy(fontFamily = FontFamily.Monospace),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrect = false),
                minLines = 2,
                maxLines = 6,
                modifier = Modifier.fillMaxWidth()
            )

            OutlinedTextField(
                value = stringResource(R.string.firewall_host),
                onValueChange = {},
                readOnly = true,
                enabled = false,
                label = { Text(stringResource(R.string.firewall_destination)) },
                modifier = Modifier.fillMaxWidth()
            )

            OutlinedTextField(
                value = state.portsText,
                onValueChange = { v -> update { copy(portsText = v) } },
                label = { Text(stringResource(R.string.firewall_ports)) },
                placeholder = { Text("80, 443, 8000-8010") },
                supportingText = { Text(stringResource(R.string.firewall_port_hint)) },
                textStyle = LocalTextStyle.current.copy(fontFamily = FontFamily.Monospace),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrect = false),
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )

            OutlinedTextField(
                value = state.description,
                onValueChange = { v -> update { copy(description = v.take(FirewallParser.MAX_DESCRIPTION_LENGTH)) } },
                label = { Text(stringResource(R.string.firewall_description)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
        }
    }
}
