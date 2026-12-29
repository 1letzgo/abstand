package de.letzgo.abstand.data

import android.content.Context
import android.net.Uri
import androidx.browser.customtabs.CustomTabsIntent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/** iOS: `OIDCError`. */
sealed class OidcError(message: String) : Exception(message) {
    class InvalidUrl : OidcError("Invalid server URL")
    class FailedToConstructURL : OidcError("Could not build the SSO login URL.")
    class NoRedirect : OidcError(
        "The server did not start the SSO login. Is OpenID Connect enabled on the server?"
    )
    class InvalidRedirectURI : OidcError(
        "Add abstand://oauth to the Allowed Mobile Redirect URIs of your Audiobookshelf server."
    )
    class BadRequest(body: String) : OidcError(body)
    class NoAuthorizationCode : OidcError("The SSO login returned no authorization code.")
    class AuthenticationFailed(error: String) : OidcError("SSO login failed: $error")
    class Canceled : OidcError("SSO login canceled.")

    /** iOS: `errorDescription`. */
    val errorDescription: String get() = message ?: ""
}

/**
 * SSO-Login (OpenID Connect) wie iOS `OIDCAuthentication.swift` (Port von audiobooth): Audiobookshelf
 * selbst ist die OAuth-Relying-Party, die App redet nie direkt mit dem IdP.
 *   1. `GET {server}/auth/openid?...` mit unterbundenen Redirects → 302 auf die IdP-Authorize-URL
 *      plus die ABS-Session-Cookies des Flows.
 *   2. IdP-URL in Custom Tabs öffnen; `abstand://oauth` (Intent-Filter auf MainActivity) liefert
 *      `code`/`state` zurück ([OidcCallbackHub]).
 *   3. `GET {server}/auth/openid/callback` mit Code + PKCE-Verifier + Cookies → dasselbe
 *      `AbsLoginResponse` wie `POST /login` (Session-Etablierung in `SessionStore`).
 * Serverseitig nötig: OIDC-Client `abstand` registriert und `abstand://oauth` unter den erlaubten
 * Mobile-Redirect-URIs.
 */
object OidcAuth {
    /** Audiobookshelf-Redirect für die App (muss serverseitig freigegeben sein, siehe oben). */
    const val CALLBACK_SCHEME = "abstand"
    const val CALLBACK_URL = "abstand://oauth"

    /** Client-Name, der in den ABS-Einstellungen als OIDC-Client registriert ist. */
    const val CLIENT_ID = "abstand"

    /** iOS: `OIDCPKCE` — 32 Zufallsbytes, Verifier/Challenge base64url ohne Padding (S256). */
    data class PKCE(val verifier: String, val challenge: String)

    /** Schritt-1-Ergebnis: IdP-Authorize-URL + ABS-Cookies des Flows. */
    data class IdPRedirect(val idpURL: Uri, val cookies: List<String>)

    fun pkce(): PKCE {
        val bytes = ByteArray(32)
        SecureRandom().nextBytes(bytes)
        val verifier = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
        val challenge = Base64.getUrlEncoder().withoutPadding()
            .encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.UTF_8)))
        return PKCE(verifier, challenge)
    }

    /** `{server}/auth/openid` mit Query-Parametern des ABS-OIDC-Flows. */
    fun authorizeURL(server: String, challenge: String): String? {
        val base = server.toHttpUrlOrNull() ?: return null
        val url = base.newBuilder()
            .addPathSegments("auth/openid")
            .addQueryParameter("client_id", CLIENT_ID)
            .addQueryParameter("response_type", "code")
            .addQueryParameter("scope", "openid")
            .addQueryParameter("redirect_uri", CALLBACK_URL)
            .addQueryParameter("callback", CALLBACK_URL)
            .addQueryParameter("code_challenge", challenge)
            .addQueryParameter("code_challenge_method", "S256")
            .build()
        return url.toString()
    }

    /** `{server}/auth/openid/callback?code=…&code_verifier=…[&state=…]`. */
    fun callbackURL(server: String, code: String, verifier: String, state: String?): String {
        val base = server.toHttpUrlOrNull() ?: throw OidcError.InvalidUrl()
        val builder = base.newBuilder()
            .addPathSegments("auth/openid/callback")
            .addQueryParameter("code", code)
            .addQueryParameter("code_verifier", verifier)
        if (!state.isNullOrEmpty()) builder.addQueryParameter("state", state)
        return builder.build().toString()
    }

    /**
     * Schritt 1: Authorize-Request ohne Redirect-Follow — 302 `Location` + ABS-Cookies einsammeln.
     * Custom-Header des Servers setzt [Net]s Interceptor automatisch.
     */
    suspend fun fetchIDPRedirect(
        server: String,
        challenge: String,
        http: OkHttpClient = Net.client,
    ): IdPRedirect = withContext(Dispatchers.IO) {
        val authURL = authorizeURL(server, challenge) ?: throw OidcError.FailedToConstructURL()
        val client = http.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .readTimeout(12, java.util.concurrent.TimeUnit.SECONDS)
            .callTimeout(20, java.util.concurrent.TimeUnit.SECONDS)
            .build()
        // Rohe Response: HttpResult trägt keine Header, Location/Set-Cookie brauchen wir aber.
        val response = client.awaitResponse(Request.Builder().url(authURL).build())
        response.use { res ->
            when (res.code) {
                302 -> {
                    val location = res.header("Location") ?: throw OidcError.NoRedirect()
                    val idp = Uri.parse(location)
                    // iOS: `HTTPCookie.cookies(withResponseHeaderFields:)` — hier alle Set-Cookie-Zeilen.
                    val cookies = (0 until res.headers.size)
                        .filter { res.headers.name(it).equals("Set-Cookie", true) }
                        .map { res.headers.value(it) }
                    IdPRedirect(idp, cookies)
                }
                400 -> {
                    val body = res.body.string()
                    if (body.contains("Invalid redirect_uri")) throw OidcError.InvalidRedirectURI()
                    throw OidcError.BadRequest(body)
                }
                404 -> throw OidcError.NoRedirect()
                else -> {
                    val body = res.body.string()
                    throw AbsApiError.HttpStatus(res.code, body)
                }
            }
        }
    }

    /** Schritt 2: IdP-Authorize-URL in Custom Tabs öffnen; der Callback kommt über [OidcCallbackHub]. */
    fun launchBrowser(context: Context, idpURL: Uri) {
        CustomTabsIntent.Builder().build().launch(context, idpURL)
    }

    /** `code`/`state` aus dem `abstand://oauth`-Callback lesen (iOS: `parseCallback`). */
    fun parseCallback(callback: Uri, verifier: String, cookies: List<String>): Pair<String, String?> {
        if (callback.getQueryParameter("error")?.isNotEmpty() == true) {
            throw OidcError.AuthenticationFailed(callback.getQueryParameter("error")!!)
        }
        val code = callback.getQueryParameter("code")
        if (code.isNullOrEmpty()) throw OidcError.NoAuthorizationCode()
        return code to callback.getQueryParameter("state")
    }

    /** iOS: `Cookie`-Header aus den Step-1-Cookies. */
    fun joinCookies(cookies: List<String>): String =
        cookies.joinToString("; ") { raw -> raw.substringBefore(';') }
}

/**
 * Übergabepunkt für den `abstand://oauth`-Deep-Link: Custom Tabs schließt die Activity-Instanz
 * nicht, `MainActivity.onNewIntent` liefert die Callback-URL an die wartende Coroutine.
 */
object OidcCallbackHub {
    @Volatile private var waiter: kotlinx.coroutines.CancellableContinuation<Uri>? = null

    /** Liefert die Callback-URL (oder bricht ab, wenn `null`). No-Op ohne wartenden Login. */
    fun deliver(callback: Uri?) {
        val cont = waiter ?: return
        waiter = null
        if (callback != null) cont.resume(callback) else cont.cancel()
    }

    suspend fun await(): Uri = suspendCancellableCoroutine { cont ->
        waiter = cont
        cont.invokeOnCancellation { if (waiter === cont) waiter = null }
    }
}
