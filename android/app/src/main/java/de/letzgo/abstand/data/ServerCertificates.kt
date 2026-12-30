package de.letzgo.abstand.data

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate

/** Selbstsigniertes Zertifikat eines lokalen Servers passt nicht mehr zum gemerkten. */
class ServerCertificateChangedException(cause: Throwable? = null) : CertificateException("Server certificate changed", cause)

/**
 * Selbstsignierte Zertifikate lokaler Server (iOS: gleiche Regel im `AbstandTrustDelegate`): das erste je
 * Host und Port wird gemerkt, bei einem anderen bricht die Verbindung ab, bis jemand zustimmt ([pendingChange]).
 */
object ServerCertificates {
    data class Change(val host: String, val port: Int, val fingerprint: String)

    /** Speicher austauschbar für Unit-Tests ohne `Prefs.init`. */
    internal interface Store {
        fun load(key: String): String?
        fun save(key: String, value: String)
    }

    internal var store: Store = object : Store {
        override fun load(key: String): String? = Prefs.string(key)
        override fun save(key: String, value: String) { Prefs.commitString(key, value) }
    }

    private val _pendingChange = MutableStateFlow<Change?>(null)
    /** Offene Rückfrage „Server certificate changed“. */
    val pendingChange: StateFlow<Change?> = _pendingChange.asStateFlow()

    /** Mit „Cancel“ abgelehnte Zertifikate — nicht bei jeder Anfrage erneut fragen. */
    private val declined = HashSet<Change>()

    fun accepts(host: String, port: Int, certificate: X509Certificate): Boolean =
        acceptsFingerprint(host, port, fingerprint(certificate.encoded))

    @Synchronized
    internal fun acceptsFingerprint(host: String, port: Int, fingerprint: String): Boolean {
        val key = key(host, port)
        val known = store.load(key)
        if (known == null) {
            store.save(key, fingerprint)
            return true
        }
        if (known == fingerprint) return true
        val change = Change(host.lowercase(), port, fingerprint)
        if (change !in declined) _pendingChange.value = change
        return false
    }

    /** „Trust new certificate“. */
    @Synchronized
    fun trust(change: Change) {
        store.save(key(change.host, change.port), change.fingerprint)
        declined.remove(change)
        if (_pendingChange.value == change) _pendingChange.value = null
    }

    /** „Cancel“ — Verbindung bleibt gesperrt; [askAgain] (neuer Anmeldeversuch) fragt wieder. */
    @Synchronized
    fun decline(change: Change) {
        declined.add(change)
        if (_pendingChange.value == change) _pendingChange.value = null
    }

    @Synchronized
    fun askAgain() = declined.clear()

    internal fun fingerprint(encoded: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(encoded).joinToString("") { "%02x".format(it) }

    private fun key(host: String, port: Int) = "${Keys.pinnedCertificatePrefix}${host.lowercase()}:$port"
}
