package de.letzgo.abstand.data

import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/** OpenID-Ablauf (iOS: `OpenIDSignIn`) gegen einen Testserver. */
class OpenIDSignInTest {
    private lateinit var server: MockWebServer
    private val http = OkHttpClient()
    private val base get() = server.url("/").toString().trimEnd('/')

    @Before
    fun setUp() {
        server = MockWebServer().also { it.start() }
    }

    @After
    fun tearDown() = server.close()

    private fun start(location: String = "https://login.example.org/authorize?x=1") = MockResponse.Builder()
        .code(302).addHeader("Location", location).addHeader("Set-Cookie", "connect.sid=abc; Path=/; HttpOnly").build()

    private fun user() = MockResponse.Builder().code(200)
        .body("""{"user":{"id":"u1","username":"dana","type":"user","token":"t","accessToken":"a","refreshToken":"r","permissions":{"update":true,"delete":false}}}""").build()

    private fun failure(block: suspend () -> Unit): Throwable = runBlocking {
        try {
            block()
        } catch (e: Throwable) {
            return@runBlocking e
        }
        fail("Fehler erwartet")
        error("")
    }

    @Test
    fun fullFlowKeepsSessionAndVerifier() = runBlocking {
        server.enqueue(start())
        server.enqueue(user())
        var opened = ""
        var state = ""
        val res = OpenIDSignIn.signIn(base, http) { url ->
            opened = url
            val first = server.takeRequest().url
            assertEquals("/auth/openid", first.encodedPath)
            assertEquals("abstand://oauth", first.queryParameter("redirect_uri"))
            assertEquals("S256", first.queryParameter("code_challenge_method"))
            state = first.queryParameter("state")!!
            "abstand://oauth?code=c%2B1&state=$state&challenge=${first.queryParameter("code_challenge")}"
        }
        assertEquals("https://login.example.org/authorize?x=1", opened)
        assertEquals("dana", res.user.username)
        assertTrue(res.user.canUpdate)
        assertFalse(res.user.canDelete)
        val second = server.takeRequest()
        assertEquals("/auth/openid/callback", second.url.encodedPath)
        assertEquals("c+1", second.url.queryParameter("code"))
        assertEquals(state, second.url.queryParameter("state"))
        assertEquals("connect.sid=abc", second.headers["Cookie"])
        assertNull(second.headers["Authorization"])
        assertTrue(second.url.queryParameter("code_verifier")!!.length >= 43)
    }

    @Test
    fun foreignAnswerAndProviderErrorAreRejected() {
        server.enqueue(start())
        assertTrue(failure { OpenIDSignIn.signIn(base, http) { "abstand://oauth?code=c&state=falsch" } } is OpenIDSignInError.InvalidAnswer)
        server.enqueue(start())
        val e = failure { OpenIDSignIn.signIn(base, http) { "abstand://oauth?error=access_denied&error_description=Not%20allowed" } }
        assertEquals("OpenID sign-in failed: Not allowed", e.message)
        assertEquals("kein Token-Tausch nach Fehler", 2, server.requestCount)
    }

    @Test
    fun serverRefusalShowsShortTextButNoHtml() {
        server.enqueue(MockResponse.Builder().code(400).body("Invalid state").build())
        assertEquals("OpenID sign-in failed: Invalid state", failure { OpenIDSignIn.signIn(base, http) { "" } }.message)
        server.enqueue(MockResponse.Builder().code(404).body("<html>nope</html>").build())
        assertEquals("OpenID sign-in failed.", failure { OpenIDSignIn.signIn(base, http) { "" } }.message)
    }

    @Test
    fun unknownRedirectAddressExplainsWhatTheAdminMustAllow() {
        server.enqueue(MockResponse.Builder().code(400).body("Invalid redirect_uri").build())
        val e = failure { OpenIDSignIn.signIn(base, http) { error("Browser darf nicht öffnen") } }
        assertTrue(e is OpenIDSignInError.RedirectNotAllowed)
        assertEquals(
            "Your server doesn’t allow sign-in from abstand yet. Ask your server admin to add abstand://oauth under Settings → Authentication → Allowed Mobile Redirect URIs.",
            e.message,
        )
        assertEquals("kein zweiter Versuch mit anderer Adresse", 1, server.requestCount)
        // Anderer Status: normale Meldung.
        server.enqueue(MockResponse.Builder().code(500).body("Invalid redirect_uri").build())
        assertTrue(failure { OpenIDSignIn.signIn(base, http) { "" } } is OpenIDSignInError.Rejected)
    }

    @Test
    fun pkceVectorFromRfc7636() {
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", OpenIDSignIn.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))
        assertEquals("a%2Bb%20%C3%A4", OpenIDSignIn.percentEncode("a+b ä"))
    }

    @Test
    fun serverStatusDecidesOfferedMethods() = runBlocking {
        server.enqueue(MockResponse.Builder().body("""{"authMethods":["openid"],"authFormData":{"authOpenIDButtonText":" Login mit SSO "}}""").build())
        val s = AbsServerStatus.fetch(base, http)!!
        assertTrue(s.offersOpenID)
        assertFalse(s.offersPassword)
        assertEquals("Login mit SSO", s.openIDButtonTitle)
        server.enqueue(MockResponse.Builder().body("""{"isInit":true}""").build())
        val old = AbsServerStatus.fetch(base, http)!!
        assertTrue(old.offersPassword)
        assertFalse(old.offersOpenID)
        server.enqueue(MockResponse.Builder().code(502).build())
        assertNull(AbsServerStatus.fetch(base, http))
        assertEquals("/status", server.url("/status").toString().toHttpUrl().encodedPath)
    }
}
