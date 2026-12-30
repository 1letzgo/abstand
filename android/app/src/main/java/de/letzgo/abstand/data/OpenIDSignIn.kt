package de.letzgo.abstand.data

import de.letzgo.abstand.l10n.tr
import kotlinx.coroutines.CancellationException
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.TimeUnit

/** iOS: `AbstandSignInMethod` — wie sich der Nutzer beim Server anmeldet. */
sealed interface SignInMethod {
    suspend fun signIn(server: String): AbsLoginResponse

    class Password(private val username: String, private val password: String) : SignInMethod {
        override suspend fun signIn(server: String) = AbsApiClient.login(server, username.swiftTrim(), password)
    }

    /** Über den Anmeldedienst des Servers (Authentik, Keycloak, …) im Browser. */
    class OpenID(private val openBrowser: suspend (url: String) -> String) : SignInMethod {
        override suspend fun signIn(server: String) = OpenIDSignIn.signIn(server, openBrowser = openBrowser)
    }
}

/** iOS: `ABSServerStatus` — öffentlicher Serverstatus (`GET /status`): welche Anmeldearten bietet er an? */
data class AbsServerStatus(val authMethods: List<String>?, val openIDButtonText: String?) {
    val offersOpenID: Boolean get() = authMethods?.contains("openid") == true

    /** Ältere Server nennen keine Methoden — dann gilt Benutzername + Passwort. */
    val offersPassword: Boolean get() = authMethods.isNullOrEmpty() || "local" in authMethods

    val openIDButtonTitle: String get() = openIDButtonText?.trim().orEmpty().ifEmpty { tr("Sign in with OpenID") }

    companion object {
        /** `null`, solange der Server nicht (verständlich) antwortet. */
        suspend fun fetch(server: String, http: OkHttpClient = Net.client): AbsServerStatus? {
            val base = AbsApiClient.normalizeServerURL(server) ?: return null
            val client = http.newBuilder().callTimeout(8, TimeUnit.SECONDS).build()
            return try {
                val res = client.awaitResult(Request.Builder().url("$base/status").build())
                if (res.code != 200) null else AbsJson.decoder.decodeFromString(AbsServerStatusSerializer, res.text)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            }
        }
    }
}

object AbsServerStatusSerializer : SwiftObjectSerializer<AbsServerStatus>("ABSServerStatus") {
    override fun decode(c: JObj) = AbsServerStatus(
        authMethods = c.tryList("authMethods", ElementDecoder.string),
        openIDButtonText = c.tryNested("authFormData")?.tryString("authOpenIDButtonText"),
    )
}

/** iOS: `OpenIDSignInError`. */
sealed class OpenIDSignInError(message: String) : Exception(message) {
    class Rejected(text: String?) :
        OpenIDSignInError(if (text.isNullOrEmpty()) tr("OpenID sign-in failed.") else tr("OpenID sign-in failed: %1\$s", text))

    /** Der Server kennt die Rückadresse der App noch nicht. */
    class RedirectNotAllowed : OpenIDSignInError(
        tr("Your server doesn’t allow sign-in from abstand yet. Ask your server admin to add abstand://oauth under Settings → Authentication → Allowed Mobile Redirect URIs."),
    )

    class CannotOpen : OpenIDSignInError(tr("Couldn’t open the sign-in page."))
    class InvalidAnswer : OpenIDSignInError(tr("The sign-in service sent an invalid answer."))
}

/**
 * iOS: `OpenIDSignIn` — OpenID-Anmeldung nach dem Mobil-Ablauf von Audiobookshelf (PKCE):
 * 1. `/auth/openid` liefert die Adresse des Anmeldedienstes und eine Server-Session (Cookie).
 * 2. Anmeldung im Browser, Rückkehr über `abstand://oauth` ([de.letzgo.abstand.ui.login.OpenIDBrowser]).
 * 3. `/auth/openid/callback` mit derselben Session tauscht den Code gegen die Tokens.
 *
 * Audiobookshelf verlangt von Fremd-Apps eine eigene Rückadresse. `abstand://oauth` muss der Server-Admin einmal
 * erlauben; bis dahin lehnt Schritt 1 ab ([OpenIDSignInError.RedirectNotAllowed]).
 */
object OpenIDSignIn {
    const val REDIRECT_URI = "abstand://oauth"
    private const val TIMEOUT_SECONDS = 20L

    /** [openBrowser] zeigt die Anmeldeseite und liefert die Rückadresse; Abbruch = [CancellationException]. */
    suspend fun signIn(
        server: String,
        http: OkHttpClient = Net.client,
        openBrowser: suspend (url: String) -> String,
    ): AbsLoginResponse {
        // Eigener Client: Cookies nur für diesen Ablauf, Weiterleitungen nicht folgen.
        val client = http.newBuilder()
            .cookieJar(FlowCookies())
            .followRedirects(false)
            .followSslRedirects(false)
            .callTimeout(TIMEOUT_SECONDS, TimeUnit.SECONDS)
            .build()
        val verifier = randomToken()
        val state = randomToken()
        val start = url(
            server, "auth/openid",
            "response_type" to "code",
            "client_id" to "abstand",
            "redirect_uri" to REDIRECT_URI,
            "code_challenge" to challenge(verifier),
            "code_challenge_method" to "S256",
            "state" to state,
        )
        val started = client.awaitResult(Request.Builder().url(start).build())
        val location = started.location?.takeIf { started.code in 300..399 }
        if (started.code == 400 && started.text.contains("Invalid redirect_uri")) throw OpenIDSignInError.RedirectNotAllowed()
        val providerURL = location?.let { start.resolve(it) } ?: throw OpenIDSignInError.Rejected(shortText(started.text))

        val answer = queryItems(openBrowser(providerURL.toString()))
        answer["error"]?.let { throw OpenIDSignInError.Rejected(answer["error_description"] ?: it) }
        val code = answer["code"].orEmpty()
        // `state` muss unverändert zurückkommen, sonst stammt die Antwort nicht aus dieser Anmeldung.
        if (code.isEmpty() || answer["state"] != state) throw OpenIDSignInError.InvalidAnswer()

        val finish = url(server, "auth/openid/callback", "state" to state, "code" to code, "code_verifier" to verifier)
        val res = client.awaitResult(Request.Builder().url(finish).build())
        if (res.code != 200) throw OpenIDSignInError.Rejected(shortText(res.text))
        return try {
            AbsJson.decoder.decodeFromString(AbsLoginResponseSerializer, res.text)
        } catch (e: Exception) {
            throw AbsApiError.Decoding(e)
        }
    }

    // MARK: - Hilfen

    /** Selbst kodieren: OkHttp lässt z. B. `+` stehen, das der Server als Leerzeichen liest. */
    private fun url(server: String, path: String, vararg query: Pair<String, String>): HttpUrl {
        val q = query.joinToString("&") { (name, value) -> "$name=${percentEncode(value)}" }
        return "${server.trimEnd('/')}/$path?$q".toHttpUrlOrNull() ?: throw AbsApiError.InvalidUrl()
    }

    internal fun percentEncode(value: String): String = buildString {
        for (b in value.encodeToByteArray()) {
            val c = (b.toInt() and 0xFF).toChar()
            if (c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "-._~") append(c)
            else append('%').append("%02X".format(b.toInt() and 0xFF))
        }
    }

    /** Erster Wert je Name, wie `queryItems.first` auf iOS. */
    internal fun queryItems(url: String): Map<String, String> {
        val raw = runCatching { URI(url).rawQuery }.getOrNull() ?: url.substringAfter('?', "").substringBefore('#')
        val items = LinkedHashMap<String, String>()
        for (part in raw.split('&')) {
            if (part.isEmpty()) continue
            val value = runCatching { URLDecoder.decode(part.substringAfter('=', ""), "UTF-8") }.getOrNull() ?: continue
            items.putIfAbsent(part.substringBefore('='), value)
        }
        return items
    }

    /** Kurze Klartext-Antwort des Servers; HTML-Fehlerseiten nicht anzeigen. */
    internal fun shortText(body: String): String? =
        body.take(300).trim().takeIf { it.isNotEmpty() && !it.startsWith("<") && !it.startsWith("{") }

    internal fun randomToken(): String = base64URL(ByteArray(32).also { SecureRandom().nextBytes(it) })

    internal fun challenge(verifier: String): String =
        base64URL(MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray()))

    private fun base64URL(data: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(data)

    /** Cookies nur im Speicher und nur für einen Anmeldeablauf. */
    private class FlowCookies : CookieJar {
        private val cookies = ArrayList<Cookie>()

        @Synchronized
        override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
            for (new in cookies) {
                this.cookies.removeAll { it.name == new.name && it.domain == new.domain && it.path == new.path }
                this.cookies += new
            }
        }

        @Synchronized
        override fun loadForRequest(url: HttpUrl): List<Cookie> {
            val now = System.currentTimeMillis()
            return cookies.filter { it.expiresAt > now && it.matches(url) }
        }
    }
}
