package de.letzgo.abstand.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import de.letzgo.abstand.data.CustomHeadersStore
import de.letzgo.abstand.data.LocalHosts
import de.letzgo.abstand.data.ServerHTTPHeader
import de.letzgo.abstand.data.ServerRoute
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AdminStore
import de.letzgo.abstand.model.AlternateServerResult
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.SF
import de.letzgo.abstand.ui.TabDestination
import de.letzgo.abstand.ui.TabNavigator
import de.letzgo.abstand.ui.components.AbstandGroupedCard
import de.letzgo.abstand.ui.components.AbstandInlineNotice
import de.letzgo.abstand.ui.components.AbstandOutlinedTextField
import de.letzgo.abstand.ui.components.AbstandPrimaryButton
import de.letzgo.abstand.ui.components.ServerAdminSection
import de.letzgo.abstand.ui.components.SettingsCardDivider
import de.letzgo.abstand.ui.components.SettingsCardInfoRow
import de.letzgo.abstand.ui.components.SettingsCardSecureFieldRow
import de.letzgo.abstand.ui.components.SettingsSubpageScaffold
import de.letzgo.abstand.ui.login.ServerCustomHeadersEditor
import kotlinx.coroutines.launch

/** iOS: `SettingsChangePasswordView` (Settings-Unterseite „Change Password“). */
data object ChangePasswordDestination : TabDestination {
    override val key = "settings/changePassword"

    @Composable
    override fun Content(navigator: TabNavigator) = SettingsChangePasswordScreen(onBack = { navigator.pop() })
}

@Composable
fun SettingsChangePasswordScreen(onBack: () -> Unit, model: AppModel = AppModel.shared) {
    val session = model.session
    val username by session.sessionUsername.collectAsState()
    val isServerRoot by session.isServerRoot.collectAsState()
    val offline by session.offlineHomeMode.collectAsState()
    val offlineAuto by session.offlineHomeModeAuto.collectAsState()
    var current by rememberSaveable { mutableStateOf("") }
    var new by rememberSaveable { mutableStateOf("") }
    var confirm by rememberSaveable { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf<Pair<String, Boolean>?>(null) }
    val scope = rememberCoroutineScope()
    val submitEnabled = !busy && !(offline || offlineAuto)

    SettingsSubpageScaffold(title = tr("Change password"), onBack = onBack) {
        item(key = "password") {
            ServerAdminSection(tr("Password")) {
                AbstandGroupedCard {
                    SettingsCardSecureFieldRow(SF.lockFill, tr("Current password"), current, { current = it })
                    if (username.isNotEmpty()) {
                        SettingsCardDivider()
                        SettingsCardInfoRow(icon = SF.personFill, title = tr("Username"), subtitle = username)
                    }
                    SettingsCardDivider()
                    SettingsCardSecureFieldRow(
                        SF.lockOpenFill, tr("New password"), new, { new = it },
                        supportingText = if (isServerRoot) tr("Optional") else tr("Required"),
                    )
                    SettingsCardDivider()
                    SettingsCardSecureFieldRow(
                        SF.lockFill, tr("Confirm password"), confirm, { confirm = it },
                        supportingText = if (isServerRoot) tr("Optional") else tr("Required"),
                    )
                }
                AbstandPrimaryButton(
                    text = tr("Save password"),
                    enabled = submitEnabled,
                    isBusy = busy,
                    onClick = {
                        scope.launch {
                            status = null
                            busy = true
                            val err = try {
                                AdminStore.shared.changeAccountPassword(current, new, confirm)
                            } finally {
                                busy = false
                            }
                            if (err != null) {
                                status = err to true
                            } else {
                                status = tr("Password updated.") to false
                                current = ""; new = ""; confirm = ""
                            }
                        }
                    },
                )
                status?.let { (text, isError) ->
                    Text(text, style = AppType.bodySmall, color = if (isError) AppTheme.danger else AppTheme.success, modifier = Modifier.fillMaxWidth())
                }
            }
        }
    }
}

/**
 * Android-Ergänzung: Custom-Header des aktiven Servers bearbeiten (iOS: nur im Login per
 * `ServerCustomHeadersEditor`). Speichern beim Verlassen und per Button.
 */
data object CustomHeadersDestination : TabDestination {
    override val key = "settings/customHeaders"

    @Composable
    override fun Content(navigator: TabNavigator) = SettingsCustomHeadersScreen(onBack = { navigator.pop() })
}

@Composable
fun SettingsCustomHeadersScreen(onBack: () -> Unit, model: AppModel = AppModel.shared) {
    val server by model.session.serverURL.collectAsState()
    var headers by remember(server) { mutableStateOf(CustomHeadersStore.load(server).ifEmpty { listOf(ServerHTTPHeader(name = "", value = "")) }) }
    var saved by remember { mutableStateOf(false) }
    SettingsSubpageScaffold(title = tr("Custom headers"), onBack = onBack) {
        item(key = "headers") {
            ServerAdminSection(tr("Headers")) {
                AbstandGroupedCard {
                    Column(verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.withinSectionSpacing)) {
                        ServerCustomHeadersEditor(headers) {
                            headers = it
                            saved = false
                        }
                    }
                }
                AbstandPrimaryButton(text = tr("Save"), onClick = {
                    saved = CustomHeadersStore.save(headers, server)
                    de.letzgo.abstand.data.Net.resetConnections()
                })
                if (saved) AbstandInlineNotice(tr("Headers saved. They apply to new requests to this server."))
            }
        }
    }
}

/** Zweite Adresse desselben Servers, z. B. daheim und unterwegs. */
data object SecondAddressDestination : TabDestination {
    override val key = "settings/secondAddress"

    @Composable
    override fun Content(navigator: TabNavigator) = SettingsSecondAddressScreen(onBack = { navigator.pop() })
}

@Composable
fun SettingsSecondAddressScreen(onBack: () -> Unit, model: AppModel = AppModel.shared) {
    val session = model.session
    val server by session.serverURL.collectAsState()
    val activeAddress by ServerRoute.activeAddress.collectAsState()
    var address by rememberSaveable(server) { mutableStateOf(session.alternateServer()) }
    var busy by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<AlternateServerResult?>(null) }
    val scope = rememberCoroutineScope()
    val error = when (result) {
        AlternateServerResult.invalid -> tr("Enter a valid address.")
        AlternateServerResult.sameAsMain -> tr("This is already the main address.")
        AlternateServerResult.differentServer -> tr("This address belongs to a different server.")
        else -> null
    }
    val save = {
        scope.launch {
            busy = true
            result = try {
                session.setAlternateServer(address)
            } finally {
                busy = false
            }
            if (result == AlternateServerResult.saved || result == AlternateServerResult.savedUnreachable) address = session.alternateServer()
        }
        Unit
    }
    SettingsSubpageScaffold(title = tr("Second address"), onBack = onBack) {
        item(key = "address") {
            ServerAdminSection(tr("Addresses")) {
                AbstandGroupedCard {
                    SettingsCardInfoRow(
                        icon = SF.serverRack,
                        title = server,
                        subtitle = if (activeAddress == null || activeAddress == server.trimEnd('/')) tr("Main address, in use") else tr("Main address"),
                    )
                    SettingsCardDivider()
                    AbstandOutlinedTextField(
                        label = tr("Second address"),
                        value = address,
                        onValueChange = { address = it; result = null },
                        placeholder = "http://192.168.1.20:13378",
                        supportingText = tr("For example your home network address. abstand uses whichever one it can reach, home first."),
                        errorText = error,
                        keyboardType = KeyboardType.Uri,
                        onSubmit = save,
                        enabled = !busy,
                    )
                }
                if (remember(address) { LocalHosts.isUnencryptedPublicAddress(address) }) {
                    AbstandInlineNotice(tr("This address is not encrypted. Others could read your password. Use https:// if your server supports it."))
                }
                AbstandPrimaryButton(text = tr("Save"), isBusy = busy, enabled = !busy, onClick = save)
                when (result) {
                    AlternateServerResult.saved -> AbstandInlineNotice(tr("Address saved."))
                    AlternateServerResult.savedUnreachable -> AbstandInlineNotice(tr("Address saved. It can’t be reached right now, so it could not be checked."))
                    AlternateServerResult.removed -> AbstandInlineNotice(tr("Second address removed."))
                    else -> Unit
                }
            }
        }
    }
}
