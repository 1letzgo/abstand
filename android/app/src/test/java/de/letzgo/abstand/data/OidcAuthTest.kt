package de.letzgo.abstand.data

import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.util.Base64

/** SSO-Login-Helfer (iOS: `OIDCAuthentication`): PKCE, URLs, Redirect/Cookie-Aufnahme. */
class OidcAuthTest {
    private lateinit var server: MockWebServer
    private val http = OkHttpClient()

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.close()
    }

    private fun base() = server.url("/").toString().trimEnd('/')

    @Test
    fun `PKCE verifier ist base64url ohne Padding und Challenge ist S256 davon`() {
        val pkce = OidcAuth.pkce()
        assertEquals(43, pkce.verifier.length)
        assertFalse(pkce.verifier.any { it == '+' || it == '/' || it == '=' })
        val expected = Base64.getUrlEncoder().withoutPadding()
            .encodeToString(java.security.MessageDigest.getInstance("SHA-256").digest(pkce.verifier.toByteArray()))
        assertEquals(expected, pkce.challenge)
    }

    @Test
    fun `PKCE erzeugt pro Aufruf neue Verifier`() {
        assertFalse(OidcAuth.pkce().verifier == OidcAuth.pkce().verifier)
    }

    @Test
    fun `authorizeURL trägt ABS-OIDC-Parameter`() {
        val url = OidcAuth.authorizeURL("https://abs.example.org", "challenge-x")!!
        assertTrue(url.startsWith("https://abs.example.org/auth/openid?"))
        assertTrue(url.contains("client_id=abstand"))
        assertTrue(url.contains("response_type=code"))
        assertTrue(url.contains("scope=openid"))
        assertTrue(url.contains("redirect_uri=abstand%3A%2F%2Foauth"))
        assertTrue(url.contains("callback=abstand%3A%2F%2Foauth"))
        assertTrue(url.contains("code_challenge=challenge-x"))
        assertTrue(url.contains("code_challenge_method=S256"))
    }

    @Test
    fun `authorizeURL mit ungültiger Server-URL ist null`() {
        assertNull(OidcAuth.authorizeURL("not a url", "challenge"))
    }

    @Test
    fun `callbackURL trägt Code Verifier und optional State`() {
        val url = OidcAuth.callbackURL("https://abs.example.org/", "c0de", "verifier-x", "state-1")
        assertTrue(url.startsWith("https://abs.example.org/auth/openid/callback?"))
        assertTrue(url.contains("code=c0de"))
        assertTrue(url.contains("code_verifier=verifier-x"))
        assertTrue(url.contains("state=state-1"))
        val withoutState = OidcAuth.callbackURL("https://abs.example.org", "c0de", "verifier-x", null)
        assertFalse(withoutState.contains("state="))
    }

    @Test
    fun `joinCookies behält nur name-value aus Set-Cookie`() {
        val joined = OidcAuth.joinCookies(listOf("sid=abc; Path=/; HttpOnly", "flow=1; Secure"))
        assertEquals("sid=abc; flow=1", joined)
    }

    @Test
    fun `fetchIDPRedirect nimmt Location und Set-Cookie aus dem 302`() = runBlocking {
        server.enqueue(
            MockResponse.Builder()
                .code(302)
                .addHeader("Location", "https://idp.example.org/auth?client_id=abs")
                .addHeader("Set-Cookie", "sid=abc; Path=/; HttpOnly")
                .addHeader("Set-Cookie", "flow=1")
                .build()
        )

        val redirect = OidcAuth.fetchIDPRedirect(base(), "challenge", http = http)
        assertEquals("https://idp.example.org/auth?client_id=abs", redirect.idpURL.toString())
        assertEquals(listOf("sid=abc; Path=/; HttpOnly", "flow=1"), redirect.cookies)
        val request = server.takeRequest()
        assertTrue(request.url.encodedPath.endsWith("/auth/openid"))
        assertEquals("challenge", request.url.queryParameter("code_challenge"))
    }

    @Test
    fun `fetchIDPRedirect meldet ungültige redirect_uri verständlich`() = runBlocking {
        server.enqueue(MockResponse.Builder().code(400).body("Invalid redirect_uri").build())
        try {
            OidcAuth.fetchIDPRedirect(base(), "challenge", http = http)
            fail("OidcError.InvalidRedirectURI erwartet")
        } catch (e: OidcError.InvalidRedirectURI) {
            assertTrue(e.errorDescription.contains("abstand://oauth"))
        }
        Unit
    }
}
