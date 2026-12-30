package de.letzgo.abstand.ui.login

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import de.letzgo.abstand.BuildConfig
import de.letzgo.abstand.data.AbsServerStatus
import de.letzgo.abstand.data.CustomHeadersStore
import de.letzgo.abstand.data.LocalHosts
import de.letzgo.abstand.data.ServerCertificates
import de.letzgo.abstand.data.ServerHTTPHeader
import de.letzgo.abstand.data.ServerUrl
import de.letzgo.abstand.data.SignInMethod
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.SessionStore
import de.letzgo.abstand.ui.AppTheme
import de.letzgo.abstand.ui.AppType
import de.letzgo.abstand.ui.Theme
import de.letzgo.abstand.ui.bold
import de.letzgo.abstand.ui.components.AbstandDialog
import de.letzgo.abstand.ui.components.AbstandLabeledTextField
import de.letzgo.abstand.ui.components.AbstandPrimaryButton
import de.letzgo.abstand.ui.components.MetadataSheetScaffold
import de.letzgo.abstand.ui.components.abstandScrollScreenBackground
import de.letzgo.abstand.ui.semibold
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * iOS: `LoginView` (Root, abgemeldet) — Titel, Server/User/Passwort, einklappbare Custom-Header,
 * „Sign in“. Pull-to-Refresh versucht den Bootstrap mit gespeicherten Credentials erneut.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LoginScreen(session: SessionStore = AppModel.shared.session) {
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    PullToRefreshBox(
        isRefreshing = refreshing,
        onRefresh = {
            scope.launch {
                refreshing = true
                try {
                    session.bootstrapFromStoredCredentials()
                } finally {
                    refreshing = false
                }
            }
        },
        modifier = Modifier.fillMaxSize().abstandScrollScreenBackground(),
    ) {
        Box(
            Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing).imePadding().verticalScroll(rememberScrollState()),
            contentAlignment = Alignment.TopCenter,
        ) {
            LoginForm(
                session = session,
                addAccountMode = false,
                onFinished = {},
                modifier = Modifier
                    .widthIn(max = AppTheme.Layout.readableFormMaxWidth)
                    .fillMaxWidth()
                    .padding(AppTheme.Layout.blockSpacing),
            )
        }
    }
}

/** iOS: `LoginView(addAccountMode: true)` als Sheet — Felder leer, nach Erfolg schließen. */
@Composable
fun AddAccountSheet(onDismiss: () -> Unit, session: SessionStore = AppModel.shared.session) {
    MetadataSheetScaffold(title = tr("Add account"), onCancel = onDismiss, spacing = AppTheme.Layout.blockSpacing) {
        LoginForm(session = session, addAccountMode = true, onFinished = onDismiss)
    }
}

/**
 * Session abgelaufen (Refresh-Token ungültig) — Passwort erneut eingeben, ohne den Account abzumelden.
 * „Not now“ schließt nur den Dialog; Settings → Accounts bietet „Sign in again“ weiter an.
 */
@Composable
fun SessionExpiredDialog(session: SessionStore = AppModel.shared.session) {
    val presented by session.isReauthPromptPresented.collectAsState()
    if (!presented) return
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val server by session.serverURL.collectAsState()
    var username by rememberSaveable { mutableStateOf(session.reauthUsername()) }
    // Passwort bewusst nicht im SavedState.
    var password by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    // Vorgeschalteter Zugangsschutz (z. B. Cloudflare Access) kann inzwischen andere Header verlangen.
    var customHeaders by remember(server) { mutableStateOf(CustomHeadersStore.load(server)) }
    val status = rememberServerStatus(server, customHeaders)
    val showsPassword = status?.offersPassword ?: true

    fun signIn(method: SignInMethod) {
        if (busy) return
        scope.launch {
            busy = true
            error = null
            try {
                CustomHeadersStore.save(customHeaders, server)
                error = session.reauthenticate(method)?.ifEmpty { null }
            } finally {
                busy = false
            }
        }
    }

    fun submit() {
        if (!showsPassword) {
            signIn(OpenIDBrowser.method(context))
        } else if (username.isNotBlank() && password.isNotEmpty()) {
            signIn(SignInMethod.Password(username, password))
        }
    }

    AbstandDialog(
        title = tr("Sign in again"),
        onDismiss = { if (!busy) session.dismissReauthPrompt() },
        confirmLabel = if (busy) tr("Signing in…") else if (showsPassword) tr("Sign in") else status?.openIDButtonTitle ?: tr("Sign in"),
        onConfirm = ::submit,
        message = tr("Your session on %1\$s has expired. Your downloads and progress stay on this device.", server),
        confirmEnabled = !busy && (if (showsPassword) username.isNotBlank() && password.isNotEmpty() else status?.offersOpenID == true),
        dismissLabel = tr("Not now"),
        dismissOnConfirm = false,
    ) {
        if (showsPassword) {
            AbstandLabeledTextField(
                title = tr("Username"), value = username, onValueChange = { username = it },
                keyboardType = KeyboardType.Email, imeAction = ImeAction.Next, enabled = !busy,
            )
            AbstandLabeledTextField(
                title = tr("Password"), value = password, onValueChange = { password = it }, isSecure = true,
                imeAction = ImeAction.Go, onSubmit = ::submit, enabled = !busy, errorText = error,
            )
            if (status?.offersOpenID == true) {
                AbstandPrimaryButton(status.openIDButtonTitle, { signIn(OpenIDBrowser.method(context)) }, enabled = !busy)
            }
        } else {
            error?.let { Text(it, style = AppType.bodySmall, color = AppTheme.danger) }
        }
        ServerCustomHeadersDisclosure(customHeaders) { customHeaders = it }
    }
}

/**
 * Anmeldearten von [server]; `null`, solange er nicht geantwortet hat. Fragt erst nach einer kurzen Tipp-Pause;
 * [beforeLookup] läuft davor (Header übernehmen/speichern, damit die Abfrage sie trägt).
 */
@Composable
private fun rememberServerStatus(
    server: String,
    customHeaders: List<ServerHTTPHeader>,
    beforeLookup: () -> Unit = {},
): AbsServerStatus? {
    var status by remember { mutableStateOf<AbsServerStatus?>(null) }
    val before by rememberUpdatedState(beforeLookup)
    LaunchedEffect(server.trim(), customHeaders.map { it.name to it.value }) {
        status = null
        // Beim Tippen nicht jeden Buchstaben abfragen.
        delay(700)
        if (server.isBlank()) return@LaunchedEffect
        before()
        if (ServerHTTPHeader.sanitized(customHeaders).isNotEmpty()) CustomHeadersStore.save(customHeaders, server)
        status = AbsServerStatus.fetch(server)
    }
    return status
}

/** Hinweise unter der Serveradresse: nur im Heimnetz erreichbar bzw. unverschlüsselt über das Internet. */
@Composable
private fun ServerAddressHints(server: String) {
    val host = remember(server) { ServerUrl.normalize(server)?.host }
    if (host != null && LocalHosts.isHomeNetworkOnly(host)) {
        Text(tr("This address only works in your home network."), style = AppType.bodySmall, color = Theme.palette.textSecondary)
    }
    if (remember(server) { LocalHosts.isUnencryptedPublicAddress(server) }) {
        Text(
            tr("This address is not encrypted. Others could read your password. Use https:// if your server supports it."),
            style = AppType.bodySmall,
            color = AppTheme.danger,
        )
    }
}

/** Gemeinsamer Inhalt von [LoginScreen] und [AddAccountSheet] (iOS: Body von `LoginView`). */
@Composable
private fun LoginForm(session: SessionStore, addAccountMode: Boolean, onFinished: () -> Unit, modifier: Modifier = Modifier) {
    val palette = Theme.palette
    val scope = rememberCoroutineScope()
    val globalError by session.errorMessage.collectAsState()
    var addAccountError by rememberSaveable { mutableStateOf<String?>(null) }
    var server by rememberSaveable { mutableStateOf("") }
    var username by rememberSaveable { mutableStateOf("") }
    var password by rememberSaveable { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    // Custom-Header für diesen Server (verschlüsselt) — vor dem Login gespeichert, damit schon der Login-Request sie trägt.
    var customHeaders by remember { mutableStateOf<List<ServerHTTPHeader>>(emptyList()) }
    // Server, dessen gespeicherte Header im Formular stehen.
    var headersOrigin by remember { mutableStateOf<String?>(null) }
    val context = LocalContext.current

    fun adoptStoredHeadersIfServerChanged() {
        val origin = CustomHeadersStore.originKeyForServer(server)
        if (origin == headersOrigin) return
        headersOrigin = origin
        if (ServerHTTPHeader.sanitized(customHeaders).isEmpty()) customHeaders = CustomHeadersStore.load(server)
    }

    val status = rememberServerStatus(server, customHeaders, ::adoptStoredHeadersIfServerChanged)
    val showsPassword = status?.offersPassword ?: true

    LaunchedEffect(Unit) {
        if (addAccountMode) {
            server = ""
            username = ""
            password = ""
        } else if (server.isEmpty()) {
            server = session.serverURL.value
            // Debug-Build: Testserver aus local.properties vorbelegen (nie automatisch absenden).
            if (BuildConfig.DEBUG && BuildConfig.DEBUG_SERVER.isNotEmpty() && session.storedAccounts.value.isEmpty()) {
                if (server.isEmpty()) server = BuildConfig.DEBUG_SERVER
                if (username.isEmpty()) username = BuildConfig.DEBUG_USER
                if (password.isEmpty()) password = BuildConfig.DEBUG_PASSWORD
            }
        }
        adoptStoredHeadersIfServerChanged()
    }

    fun signIn(method: SignInMethod) {
        if (busy || server.isEmpty()) return
        adoptStoredHeadersIfServerChanged()
        scope.launch {
            busy = true
            try {
                // Header-Werte gehören in den verschlüsselten Speicher, nie in die normalen Prefs.
                CustomHeadersStore.save(customHeaders, server)
                ServerCertificates.askAgain()
                if (addAccountMode) {
                    addAccountError = null
                    val failure = session.addStoredAccount(server, method)
                    if (failure != null) addAccountError = failure else onFinished()
                } else {
                    session.login(server, method)
                }
            } finally {
                busy = false
            }
        }
    }

    fun submit() {
        if (username.isEmpty() || password.isEmpty()) return
        signIn(SignInMethod.Password(username, password))
    }

    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.blockSpacing)) {
        Column(verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.compactSpacing)) {
            if (!addAccountMode) {
                Text("Abstand", style = AppType.headlineMedium.bold, color = palette.textPrimary)
                Text("Audiobookshelf", style = AppType.titleLarge.semibold, color = Theme.accent)
            }
            Text(
                if (addAccountMode) tr("Sign in with another Audiobookshelf account.") else tr("Sign in with your Audiobookshelf account."),
                style = AppType.bodyMedium,
                color = palette.textSecondary,
            )
        }

        Column(verticalArrangement = Arrangement.spacedBy(AppTheme.Layout.cardPadding)) {
            AbstandLabeledTextField(
                title = tr("Server URL"), value = server, onValueChange = { server = it },
                keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next, enabled = !busy,
            )
            ServerAddressHints(server)
            if (showsPassword) {
                AbstandLabeledTextField(
                    title = tr("Username"), value = username, onValueChange = { username = it },
                    keyboardType = KeyboardType.Email, imeAction = ImeAction.Next, enabled = !busy,
                )
                AbstandLabeledTextField(
                    title = tr("Password"), value = password, onValueChange = { password = it }, isSecure = true,
                    imeAction = ImeAction.Go, onSubmit = ::submit, enabled = !busy,
                )
            }
            ServerCustomHeadersDisclosure(customHeaders) { customHeaders = it }
        }

        val err = if (addAccountMode) addAccountError else globalError
        if (!err.isNullOrEmpty()) Text(err, style = AppType.bodySmall, color = AppTheme.danger)

        if (showsPassword) {
            AbstandPrimaryButton(
                text = if (addAccountMode) tr("Add account") else tr("Sign in"),
                onClick = ::submit,
                enabled = server.isNotEmpty() && username.isNotEmpty() && password.isNotEmpty(),
                isBusy = busy,
            )
        }
        if (status?.offersOpenID == true) {
            AbstandPrimaryButton(
                text = status.openIDButtonTitle,
                onClick = { signIn(OpenIDBrowser.method(context)) },
                isBusy = busy && !showsPassword,
                enabled = !busy,
            )
        }
    }
}
