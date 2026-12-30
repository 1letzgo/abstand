package de.letzgo.abstand.data

import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CompletableFuture

/** Zweite Serveradresse: Auswahl, Umschreiben, Rückfall. */
class ServerRouteTest {
    private val reachable = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private val realProbe = ServerRoute.probe
    private val realClock = ServerRoute.clock
    private var now = 1_000L

    private fun fakeProbe() {
        ServerRoute.probe = { CompletableFuture.completedFuture(it.host in reachable) }
        ServerRoute.clock = { now }
    }

    @After
    fun tearDown() {
        ServerRoute.configure(null, null)
        ServerRoute.probe = realProbe
        ServerRoute.clock = realClock
        Net.activeBearer = null
    }

    private fun resolved(url: String): HttpUrl = ServerRoute.resolve(url.toHttpUrl())

    @Test
    fun homeAddressWinsWhenItAnswers() {
        fakeProbe()
        reachable += listOf("192.168.1.20", "abs.example.com")
        ServerRoute.configure("https://abs.example.com/abs", "http://192.168.1.20:13378")
        assertEquals("http://192.168.1.20:13378/api/me?x=1", resolved("https://abs.example.com/abs/api/me?x=1").toString())
        assertEquals("fremder Host bleibt", "https://other.example.com/api/me", resolved("https://other.example.com/api/me").toString())
        assertEquals("fremder Pfad bleibt", "https://abs.example.com/photos", resolved("https://abs.example.com/photos").toString())
    }

    @Test
    fun awayFallsBackAndConnectFailureSwitches() {
        fakeProbe()
        reachable += "abs.example.com"
        ServerRoute.configure("http://192.168.1.20:13378", "https://abs.example.com/abs")
        val url = "http://192.168.1.20:13378/api/me".toHttpUrl()
        val first = ServerRoute.resolve(url)
        assertEquals("https://abs.example.com/abs/api/me", first.toString())
        // Wieder daheim, unterwegs-Adresse weg: erst nach der Sperrfrist neu prüfen.
        reachable.clear(); reachable += "192.168.1.20"
        assertNull(ServerRoute.reresolve(url, first))
        now += 6_000
        assertEquals(url, ServerRoute.reresolve(url, first))
        // Beide weg: letzte Wahl bleibt.
        reachable.clear(); now += 6_000
        assertNull(ServerRoute.reresolve(url, url))
    }

    @Test
    fun withoutSecondAddressNothingChanges() {
        fakeProbe()
        ServerRoute.configure("https://abs.example.com", null)
        assertEquals("https://abs.example.com/api/me", resolved("https://abs.example.com/api/me").toString())
        ServerRoute.configure("https://abs.example.com", "https://abs.example.com/")
        assertNull(ServerRoute.activeAddress.value)
    }

    @Test
    fun sharedLinksUseThePublicAddress() {
        fakeProbe()
        ServerRoute.configure("http://192.168.1.20:13378", "https://abs.example.com")
        assertEquals("https://abs.example.com/item/1", ServerRoute.shareable("http://192.168.1.20:13378/item/1"))
        ServerRoute.configure("https://abs.example.com", "http://192.168.1.20:13378")
        assertEquals("https://abs.example.com/item/1", ServerRoute.shareable("https://abs.example.com/item/1"))
    }

    @Test
    fun onlyDowngradeFreeRedirectsBetweenOwnAddressesKeepTheSignIn() {
        fakeProbe()
        ServerRoute.configure("https://abs.example.com", "http://192.168.1.20:13378")
        val lan = "http://192.168.1.20:13378/a".toHttpUrl()
        val wan = "https://abs.example.com/a".toHttpUrl()
        assertTrue(ServerRoute.isOwnAddress(lan, wan))
        assertFalse(ServerRoute.isOwnAddress(wan, lan))
        assertFalse(ServerRoute.isOwnAddress(lan, "https://evil.example.com/".toHttpUrl()))
    }

    @Test
    fun statusMustComeFromAudiobookshelf() {
        assertTrue(ServerRoute.isAudiobookshelf("""{"app":"audiobookshelf","serverVersion":"2.19.0"}"""))
        assertFalse(ServerRoute.isAudiobookshelf("<html>Router</html>"))
        assertFalse(ServerRoute.isAudiobookshelf("""{"app":"other"}"""))
        assertFalse(ServerRoute.isAudiobookshelf(null))
    }

    /** Ganzer Weg über echte Verbindungen: Hauptadresse tot, Anfrage samt Token landet bei der zweiten. */
    @Test
    fun requestTravelsOverTheSecondAddress() {
        val second = MockWebServer().apply { start() }
        val dead = MockWebServer().apply { start() }
        val deadUrl = dead.url("/").newBuilder().host("127.0.0.1").build()
        dead.close()
        val secondUrl = second.url("/abs").newBuilder().host("localhost").build()
        ServerRoute.probe = { CompletableFuture.completedFuture(it.port == second.port) }
        ServerRoute.configure(deadUrl.toString(), secondUrl.toString())
        Net.activeBearer = { CustomHeadersStore.originKey(deadUrl) to "tok" }
        val client = OkHttpClient.Builder()
            .addInterceptor(Net.serverInterceptor { if (it.port == deadUrl.port) mapOf("X-Key" to "1") else emptyMap() })
            .addNetworkInterceptor(Net.redirectGuard).build()
        second.enqueue(MockResponse.Builder().body("ok").build())
        client.newCall(Request.Builder().url(deadUrl.resolve("/api/me")!!).build()).execute().use { assertEquals("ok", it.body.string()) }
        val seen = second.takeRequest()
        assertEquals("/abs/api/me", seen.url.encodedPath)
        assertEquals("Bearer tok", seen.headers["Authorization"])
        assertEquals("1", seen.headers["X-Key"])
        second.close()
    }
}
