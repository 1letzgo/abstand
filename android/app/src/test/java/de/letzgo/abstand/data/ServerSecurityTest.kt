package de.letzgo.abstand.data

import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Adress-Hinweise und gemerkte Zertifikate (iOS: `AbstandTrustDelegate`). */
class ServerSecurityTest {
    private val saved = HashMap<String, String>()
    private lateinit var original: ServerCertificates.Store

    @Before
    fun setUp() {
        original = ServerCertificates.store
        ServerCertificates.store = object : ServerCertificates.Store {
            override fun load(key: String) = saved[key]
            override fun save(key: String, value: String) { saved[key] = value }
        }
    }

    @After
    fun tearDown() {
        ServerCertificates.pendingChange.value?.let(ServerCertificates::decline)
        ServerCertificates.askAgain()
        ServerCertificates.store = original
    }

    @Test
    fun firstCertificateIsRememberedAndChangeNeedsConsent() {
        assertTrue(ServerCertificates.acceptsFingerprint("NAS.local", 443, "a"))
        assertTrue(ServerCertificates.acceptsFingerprint("nas.local", 443, "a"))
        assertNull(ServerCertificates.pendingChange.value)
        assertFalse(ServerCertificates.acceptsFingerprint("nas.local", 443, "b"))
        val change = ServerCertificates.pendingChange.value!!
        ServerCertificates.decline(change)
        // Abgelehnt: weiter gesperrt, aber keine zweite Rückfrage …
        assertFalse(ServerCertificates.acceptsFingerprint("nas.local", 443, "b"))
        assertNull(ServerCertificates.pendingChange.value)
        // … bis zum nächsten Anmeldeversuch.
        ServerCertificates.askAgain()
        assertFalse(ServerCertificates.acceptsFingerprint("nas.local", 443, "b"))
        ServerCertificates.trust(ServerCertificates.pendingChange.value!!)
        assertNull(ServerCertificates.pendingChange.value)
        assertTrue(ServerCertificates.acceptsFingerprint("nas.local", 443, "b"))
        assertFalse(ServerCertificates.acceptsFingerprint("nas.local", 443, "a"))
        assertTrue("anderer Port, eigenes Zertifikat", ServerCertificates.acceptsFingerprint("nas.local", 8443, "c"))
    }

    @Test
    fun homeNetworkHint() {
        for (h in listOf("192.168.1.5", "10.0.0.2", "172.20.0.1", "nas.local", "[fd00::1]", "fe80::1")) assertTrue(h, LocalHosts.isHomeNetworkOnly(h))
        for (h in listOf("100.64.0.1", "fd7a:115c:a1e0::1", "127.0.0.1", "localhost", "abs.example.com", "8.8.8.8")) assertFalse(h, LocalHosts.isHomeNetworkOnly(h))
    }

    @Test
    fun unencryptedPublicAddress() {
        for (s in listOf("http://abs.example.com", "http://8.8.8.8:13378")) assertTrue(s, LocalHosts.isUnencryptedPublicAddress(s))
        for (s in listOf("https://abs.example.com", "abs.example.com", "http://192.168.1.5", "http://nas", "http://nas.fritz.box", "http://100.64.0.1", "")) {
            assertFalse(s, LocalHosts.isUnencryptedPublicAddress(s))
        }
    }

    @Test
    fun sameServerAllowsOnlyUpgradeToHttps() {
        val http = "http://abs.example.com/login".toHttpUrl()
        val https = "https://abs.example.com/login".toHttpUrl()
        assertTrue(Net.isSameServer(http, https))
        assertFalse(Net.isSameServer(https, http))
        assertFalse(Net.isSameServer(https, "https://abs.example.com:8443/".toHttpUrl()))
        assertFalse(Net.isSameServer(https, "https://evil.example.com/".toHttpUrl()))
    }

    @Test
    fun secretsDoNotFollowRedirectToOtherServer() {
        MockWebServer().use { origin ->
            MockWebServer().use { other ->
                origin.start(); other.start()
                val http = okhttp3.OkHttpClient.Builder().addInterceptor(Net.serverInterceptor { mapOf("CF-Access-Secret" to "geheim") })
                    .addNetworkInterceptor(Net.redirectGuard).build()
                fun redirect() = origin.enqueue(MockResponse.Builder().code(307).setHeader("Location", other.url("/x").toString()).build())

                redirect()
                other.enqueue(MockResponse.Builder().body("ok").build())
                val request = okhttp3.Request.Builder().url(origin.url("/api/me"))
                    .header("Authorization", "Bearer t").header("x-refresh-token", "r").build()
                http.newCall(request).execute().use { assertEquals(200, it.code) }
                val first = origin.takeRequest()
                assertEquals("geheim", first.headers["CF-Access-Secret"])
                assertEquals("r", first.headers["x-refresh-token"])
                val second = other.takeRequest()
                assertNull(second.headers["CF-Access-Secret"])
                assertNull(second.headers["x-refresh-token"])
                assertNull(second.headers["Authorization"])

                redirect()
                val login = okhttp3.Request.Builder().url(origin.url("/login")).post(okhttp3.RequestBody.EMPTY).build()
                val failure = runCatching { http.newCall(login).execute().close() }.exceptionOrNull()
                assertTrue("$failure", failure is java.io.IOException)
                assertEquals("Login nie beim fremden Server", 1, other.requestCount)
            }
        }
    }
}
