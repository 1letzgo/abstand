package de.letzgo.abstand.ui.settings

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import de.letzgo.abstand.data.AbsLibrary
import de.letzgo.abstand.data.AbsStoredAccount
import de.letzgo.abstand.data.ServerRoute
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.SessionStore
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.LocalTabNavigator
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.components.AbstandCardEmptyState
import de.letzgo.abstand.ui.components.AbstandDialog
import de.letzgo.abstand.ui.components.AbstandGroupedCard
import de.letzgo.abstand.ui.components.AbstandIconButton
import de.letzgo.abstand.ui.components.AbstandMenu
import de.letzgo.abstand.ui.components.ServerAdminSection
import de.letzgo.abstand.ui.components.SettingsCardActionRow
import de.letzgo.abstand.ui.components.SettingsCardDivider
import de.letzgo.abstand.ui.components.SettingsCardInfoRow
import de.letzgo.abstand.ui.components.SettingsCardNavRow
import de.letzgo.abstand.ui.components.SettingsCardPickerRow
import de.letzgo.abstand.ui.components.SettingsCardToggleRow
import de.letzgo.abstand.ui.components.SettingsMetricCard
import de.letzgo.abstand.ui.login.AddAccountSheet
import kotlinx.coroutines.launch

/** iOS: `ServerAdminSection(title: "Accounts")` — gespeicherte Accounts, Wechsel, „Add account“. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SettingsAccountsSection(session: SessionStore) {
    val accounts by session.storedAccounts.collectAsState()
    val activeKey by session.activeAccountKey.collectAsState()
    val switching by session.isSwitchingAccount.collectAsState()
    val sessionRejected by session.sessionRejected.collectAsState()
    val scope = rememberCoroutineScope()
    var showAddAccount by remember { mutableStateOf(false) }
    var menuAccountKey by remember { mutableStateOf<String?>(null) }
    var accountPendingLogout by remember { mutableStateOf<AbsStoredAccount?>(null) }

    ServerAdminSection(tr("Accounts")) {
        AbstandGroupedCard {
            if (sessionRejected) {
                SettingsCardActionRow(
                    icon = SF.exclamationmarkTriangle,
                    title = tr("Sign in again"),
                    subtitle = tr("Your session has expired"),
                    onClick = { session.presentReauthPrompt() },
                    tint = AppTheme.danger,
                    enabled = !switching,
                )
                SettingsCardDivider()
            }
            accounts.forEachIndexed { index, account ->
                if (index > 0) SettingsCardDivider()
                val isActive = account.accountKey == activeKey
                // iOS: Kontextmenü „Log out“. Der aktive Account hat bewusst keins (Abmelden steht unter „Account“).
                Row(
                    Modifier
                        .fillMaxWidth()
                        .alpha(if (switching) DisabledAlpha else 1f)
                        .combinedClickable(
                            enabled = !switching,
                            onLongClickLabel = if (isActive) null else tr("Account options"),
                            onLongClick = if (isActive) null else ({ menuAccountKey = account.accountKey }),
                            onClick = { if (!isActive) scope.launch { session.switchToAccount(account.accountKey) } },
                        ),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        SettingsCardInfoRow(
                            icon = if (isActive) SF.personCropCircleFill else SF.personCropCircle,
                            title = account.displayUsername,
                            subtitle = account.displayServerHost,
                            trailingIcon = if (isActive) SF.checkmarkCircleFill else null,
                            trailingTint = Theme.accent,
                        )
                    }
                    if (!isActive) {
                        Box {
                            AbstandIconButton(
                                SF.ellipsisCircle,
                                tr("Options for %1\$s", account.displayUsername),
                                onClick = { menuAccountKey = account.accountKey },
                                enabled = !switching,
                                tint = Theme.palette.textSecondary,
                            )
                            AbstandMenu(expanded = menuAccountKey == account.accountKey, onDismiss = { menuAccountKey = null }) {
                                item(tr("Log out"), { accountPendingLogout = account }, icon = SF.rectanglePortraitAndArrowRight, destructive = true)
                            }
                        }
                    }
                }
            }
            if (accounts.isNotEmpty()) SettingsCardDivider()
            SettingsCardActionRow(icon = SF.plusCircleFill, title = tr("Add account"), onClick = { showAddAccount = true }, enabled = !switching)
        }
    }

    if (showAddAccount) AddAccountSheet(onDismiss = { showAddAccount = false }, session = session)

    accountPendingLogout?.let { account ->
        AbstandDialog(
            title = tr("Log out?"),
            onDismiss = { accountPendingLogout = null },
            message = tr("Remove %1\$s from @%2\$s?", account.displayUsername, account.displayServerHost),
            confirmLabel = tr("Log out"),
            destructive = true,
            dismissOnConfirm = false,
            onConfirm = {
                session.removeStoredAccount(account.accountKey)
                accountPendingLogout = null
            },
        )
    }
}

/** iOS: `ServerAdminSection(title: "Account")` — Benutzer, Typ, Primary-Bibliotheken, aktive Bibliotheken, Log out. */
@Composable
fun SettingsAccountSection(session: SessionStore) {
    val username by session.sessionUsername.collectAsState()
    val userType by session.sessionUserType.collectAsState()
    val libraries by session.libraries.collectAsState()
    val selectedBooks by session.selectedBooksLibrary.collectAsState()
    val selectedPodcasts by session.selectedPodcastLibrary.collectAsState()
    val activeBooks by session.activeBooksLibraryIds.collectAsState()
    val activePodcasts by session.activePodcastLibraryIds.collectAsState()
    val offline by session.offlineHomeMode.collectAsState()
    val offlineAuto by session.offlineHomeModeAuto.collectAsState()
    val navigator = LocalTabNavigator.current
    var confirmLogout by remember { mutableStateOf(false) }
    val typeLabel = remember(userType) { session.sessionAccountTypeLabel }

    ServerAdminSection(tr("Account")) {
        Row(horizontalArrangement = Arrangement.spacedBy(AppTheme.Layout.withinSectionSpacing)) {
            SettingsMetricCard(SF.personFill, tr("Username"), username, Modifier.weight(1f))
            SettingsMetricCard(SF.personBadgeKeyFill, tr("Account type"), typeLabel, Modifier.weight(1f))
        }

        val bookLibraries = remember(libraries) { session.sortedBookLibraries }
        AbstandGroupedCard {
            if (bookLibraries.isEmpty()) {
                AbstandCardEmptyState(title = tr("No book libraries on this server."))
            } else {
                val noneSelected = session.booksLibraryPreferenceIsNone
                LibraryPrimaryPicker(
                    title = tr("Primary books library"),
                    icon = SF.booksVerticalFill,
                    libraries = bookLibraries,
                    selected = if (noneSelected) null else selectedBooks,
                    onSelect = { lib -> if (lib == null) session.clearBooksLibrarySelection() else session.selectBooksLibrary(lib) },
                )
                if (!noneSelected) {
                    SettingsCardDivider()
                    bookLibraries.forEachIndexed { index, lib ->
                        if (index > 0) SettingsCardDivider()
                        SettingsCardToggleRow(
                            icon = SF.booksVertical,
                            title = lib.name,
                            checked = lib.id in activeBooks,
                            onCheckedChange = { session.setBooksLibraryActive(lib.id, it) },
                        )
                    }
                }
            }
        }

        val podcastLibraries = remember(libraries) { session.sortedPodcastLibraries }
        AbstandGroupedCard {
            if (podcastLibraries.isEmpty()) {
                AbstandCardEmptyState(title = tr("No podcast libraries on this server."))
            } else {
                val noneSelected = session.podcastsLibraryPreferenceIsNone
                LibraryPrimaryPicker(
                    title = tr("Primary podcasts library"),
                    icon = SF.micFill,
                    libraries = podcastLibraries,
                    selected = if (noneSelected) null else selectedPodcasts,
                    onSelect = { lib -> if (lib == null) session.clearPodcastLibrarySelection() else session.selectPodcastLibrary(lib) },
                )
                if (!noneSelected) {
                    SettingsCardDivider()
                    podcastLibraries.forEachIndexed { index, lib ->
                        if (index > 0) SettingsCardDivider()
                        SettingsCardToggleRow(
                            icon = SF.mic,
                            title = lib.name,
                            checked = lib.id in activePodcasts,
                            onCheckedChange = { session.setPodcastLibraryActive(lib.id, it) },
                        )
                    }
                }
            }
        }

        if (!session.isSessionGuest) {
            val mayUseNetwork = !(offline || offlineAuto)
            AbstandGroupedCard(Modifier.alpha(if (mayUseNetwork) 1f else DisabledAlpha)) {
                SettingsCardNavRow(
                    icon = SF.lockRotation,
                    title = tr("Change password"),
                    subtitle = if (mayUseNetwork) null else tr("Requires a server connection"),
                    onClick = { if (mayUseNetwork) navigator?.push(ChangePasswordDestination) },
                )
            }
        }

        AbstandGroupedCard {
            SettingsCardActionRow(
                icon = SF.rectanglePortraitAndArrowRight,
                title = tr("Log out"),
                onClick = { confirmLogout = true },
                tint = AppTheme.danger,
            )
        }
    }

    if (confirmLogout) {
        AbstandDialog(
            title = tr("Log out?"),
            onDismiss = { confirmLogout = false },
            confirmLabel = tr("Log out"),
            destructive = true,
            dismissOnConfirm = false,
            onConfirm = {
                confirmLogout = false
                session.logout()
            },
        )
    }
}

/** Picker mit „None“-Eintrag (iOS: `AppModel.libraryPickerNoneTag`). */
@Composable
private fun LibraryPrimaryPicker(
    title: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    libraries: List<AbsLibrary>,
    selected: AbsLibrary?,
    onSelect: (AbsLibrary?) -> Unit,
) {
    val options: List<AbsLibrary?> = listOf<AbsLibrary?>(null) + libraries
    SettingsCardPickerRow(
        icon = icon,
        title = title,
        selection = libraries.firstOrNull { it.id == selected?.id },
        options = options,
        label = { it?.name ?: tr("None") },
        onSelect = onSelect,
    )
}

/**
 * Android-Ergänzung: Server, Erreichbarkeit, Offline-Modus und Custom-Header des aktiven Servers
 * (iOS: Offline-Schalter in der Home-Toolbar, Header nur im Login).
 */
@Composable
fun SettingsConnectionSection(session: SessionStore) {
    val server by session.serverURL.collectAsState()
    val accounts by session.storedAccounts.collectAsState()
    val activeKey by session.activeAccountKey.collectAsState()
    val activeAddress by ServerRoute.activeAddress.collectAsState()
    val reachable by session.isServerReachable.collectAsState()
    val sessionRejected by session.sessionRejected.collectAsState()
    val offline by session.offlineHomeMode.collectAsState()
    val offlineAuto by session.offlineHomeModeAuto.collectAsState()
    val navigator = LocalTabNavigator.current
    ServerAdminSection(tr("Connection")) {
        AbstandGroupedCard {
            SettingsCardInfoRow(
                icon = SF.serverRack,
                title = (activeAddress ?: server).ifEmpty { "—" },
                subtitle = when {
                    offline || offlineAuto -> tr("Offline mode")
                    sessionRejected -> tr("Session expired")
                    reachable -> tr("Connected")
                    else -> tr("Not connected")
                },
                trailingIcon = if (reachable && !offline && !offlineAuto) SF.checkmarkCircleFill else SF.icloudSlash,
                trailingTint = if (reachable && !offline && !offlineAuto) AppTheme.success else null,
            )
            SettingsCardDivider()
            SettingsCardToggleRow(
                icon = SF.icloudSlash,
                title = tr("Offline mode"),
                subtitle = tr("Only downloaded titles; progress syncs when you go back online."),
                checked = offline || offlineAuto,
                onCheckedChange = { enabled -> if (enabled) session.setOfflineHomeMode(true) else session.exitOfflineHomeUI() },
            )
            SettingsCardDivider()
            SettingsCardNavRow(
                icon = SF.globe,
                title = tr("Second address"),
                subtitle = accounts.firstOrNull { it.accountKey == activeKey }?.alternateServerURL
                    ?: tr("Used automatically when the main address can’t be reached."),
                onClick = { navigator?.push(SecondAddressDestination) },
            )
            SettingsCardDivider()
            SettingsCardNavRow(
                icon = SF.sliderHorizontal3,
                title = tr("Custom headers"),
                subtitle = tr("Extra HTTP headers sent to this server"),
                onClick = { navigator?.push(CustomHeadersDestination) },
            )
        }
    }
}

private const val DisabledAlpha = 0.45f
