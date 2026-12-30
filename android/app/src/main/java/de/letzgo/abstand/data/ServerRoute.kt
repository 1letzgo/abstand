package de.letzgo.abstand.data

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Dispatcher
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/**
 * Zweite Adresse desselben Servers (daheim/unterwegs). Die Hauptadresse bleibt überall die Kennung des Accounts;
 * erst beim Senden tauscht der `Net`-Interceptor sie gegen die gerade erreichbare Adresse. Dadurch wechseln API,
 * Cover, Streams, Downloads und Live-Verbindung gemeinsam, ohne dass Cache oder Fortschritt etwas merken.
 */
object ServerRoute {
    internal data class Config(val primary: HttpUrl, val alternate: HttpUrl) {
        /** Heimadresse zuerst (schneller, spart Mobilfunk), sonst die Hauptadresse. */
        val preferred: HttpUrl get() = if (!isPrivate(primary) && isPrivate(alternate)) alternate else primary
        val other: HttpUrl get() = if (preferred == primary) alternate else primary
    }

    private const val PROBE_TIMEOUT_MS = 2_500L
    /** So viel länger darf die bevorzugte Adresse brauchen, wenn die andere schon geantwortet hat. */
    private const val PREFERRED_GRACE_MS = 800L
    /** Verbindungsfehler prüfen höchstens so oft neu — sonst wartet jede Anfrage im Funkloch erneut. */
    private const val RECHECK_INTERVAL_MS = 5_000L

    private val lock = Any()
    @Volatile private var config: Config? = null
    @Volatile private var active: HttpUrl? = null
    @Volatile private var decidedAt = 0L
    @Volatile private var generation = 0
    /** Hat bei der letzten Wahl eine der beiden Adressen geantwortet? */
    @Volatile private var lastChoiceAnswered = false

    private val _activeAddress = MutableStateFlow<String?>(null)
    /** Gerade genutzte Adresse, `null` ohne zweite Adresse. */
    val activeAddress: StateFlow<String?> = _activeAddress.asStateFlow()

    /** In Tests ersetzbar: antwortet unter dieser Adresse ein Audiobookshelf-Server? */
    @Volatile internal var probe: (HttpUrl) -> CompletableFuture<Boolean> = ::probeStatus
    @Volatile internal var clock: () -> Long = { System.nanoTime() / 1_000_000 }

    fun configure(primary: String?, alternate: String?) {
        val p = primary?.let(ServerUrl::normalize)
        val a = alternate?.let(ServerUrl::normalize)
        val next = if (p != null && a != null && p != a) Config(p, a) else null
        synchronized(lock) {
            if (next == config) return
            config = next
            active = null
            decidedAt = 0
            generation++
            _activeAddress.value = null
        }
        if (next != null) recheck()
    }

    /**
     * Adresse im Hintergrund neu bestimmen. [stale] (Netzwechsel): die bisherige gilt nicht mehr, Anfragen warten
     * auf das Ergebnis. Sonst (App im Vordergrund) läuft bis dahin alles über die bisherige weiter.
     */
    fun recheck(stale: Boolean = true) {
        if (config == null) return
        if (stale) decidedAt = 0
        Thread({ runCatching { choose(if (stale) 0 else 1) } }, "abstand-server-route").apply { isDaemon = true }.start()
    }

    /** Adresse, an die eine Anfrage tatsächlich geht. Blockiert höchstens [PROBE_TIMEOUT_MS]; nie auf dem Main-Thread. */
    internal fun resolve(url: HttpUrl): HttpUrl {
        val c = config ?: return url
        if (relativePath(url, c.primary) == null) return url
        return rewrite(url, c.primary, choose(0) ?: c.primary)
    }

    /**
     * Nach einem Verbindungsfehler zu [failed]: neue Adresse für [url] oder `null`, wenn sich nichts geändert hat.
     */
    internal fun reresolve(url: HttpUrl, failed: HttpUrl): HttpUrl? {
        val c = config ?: return null
        if (relativePath(url, c.primary) == null) return null
        choose(RECHECK_INTERVAL_MS)
        return rewrite(url, c.primary, active ?: c.primary).takeIf { it != failed }
    }

    /**
     * Antwortet der Server gerade unter einer seiner Adressen? Bestimmt dabei die genutzte Adresse neu.
     * Höchstens etwa 3 s, ohne Anmeldung.
     */
    suspend fun answers(primary: String): Boolean = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        if (config != null) {
            choose(1)
            lastChoiceAnswered
        } else {
            ServerUrl.normalize(primary)?.let { probe(it).await() } ?: false
        }
    }

    /** Ohne Netzzugriff: [url] mit der zuletzt gewählten Adresse (Chromecast, Anzeige). */
    fun current(url: String): String {
        val c = config ?: return url
        val parsed = url.toHttpUrlOrNull() ?: return url
        return rewrite(parsed, c.primary, active ?: c.primary).toString()
    }

    /** Link zum Teilen: nie die Heimadresse, wenn es auch eine öffentliche gibt. */
    fun shareable(url: String): String {
        val c = config ?: return url
        val parsed = url.toHttpUrlOrNull() ?: return url
        val target = if (isPrivate(c.primary) && !isPrivate(c.alternate)) c.alternate else c.primary
        return rewrite(parsed, c.primary, target).toString()
    }

    /** Beide Adressen gehören zum selben Server; Umleitungen dazwischen dürfen die Anmeldung behalten. */
    internal fun isOwnAddress(origin: HttpUrl, target: HttpUrl): Boolean {
        val c = config ?: return false
        if (origin.isHttps && !target.isHttps) return false
        val own = listOf(CustomHeadersStore.originKey(c.primary), CustomHeadersStore.originKey(c.alternate))
        return CustomHeadersStore.originKey(origin) in own && CustomHeadersStore.originKey(target) in own
    }

    /** [maxAgeMs] 0: jede gültige Wahl reicht; sonst neu prüfen, wenn sie älter ist. */
    private fun choose(maxAgeMs: Long): HttpUrl? {
        if (maxAgeMs == 0L && active != null && decidedAt != 0L) return active
        synchronized(lock) {
            val c = config ?: return null
            // Eine andere Anfrage war schneller.
            if (active != null && decidedAt != 0L && (maxAgeMs == 0L || clock() - decidedAt < maxAgeMs)) return active
            val started = generation
            val first = probe(c.preferred)
            val second = probe(c.other)
            val answered = when {
                firstAnswers(first, second) -> c.preferred
                second.await() -> c.other
                else -> null
            }
            val pick = answered ?: active ?: c.primary
            if (generation != started || config != c) return config?.primary
            active = pick
            lastChoiceAnswered = answered != null
            decidedAt = clock().coerceAtLeast(1)
            _activeAddress.value = pick.toString().trimEnd('/')
            return pick
        }
    }

    private fun firstAnswers(first: CompletableFuture<Boolean>, second: CompletableFuture<Boolean>): Boolean {
        runCatching { CompletableFuture.anyOf(first, second).get(PROBE_TIMEOUT_MS + 500, TimeUnit.MILLISECONDS) }
        return first.await(if (second.getNow(false)) PREFERRED_GRACE_MS else PROBE_TIMEOUT_MS + 500)
    }

    private fun CompletableFuture<Boolean>.await(timeoutMs: Long = PROBE_TIMEOUT_MS + 500): Boolean =
        runCatching { get(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)

    /** Teil hinter der Basis-Adresse (`/abs/api/me` → `/api/me`) oder `null`, wenn [url] nicht dazugehört. */
    private fun relativePath(url: HttpUrl, base: HttpUrl): String? {
        if (CustomHeadersStore.originKey(url) != CustomHeadersStore.originKey(base)) return null
        val prefix = base.encodedPath.trimEnd('/')
        val path = url.encodedPath
        return when {
            prefix.isEmpty() -> path
            path == prefix -> "/"
            path.startsWith("$prefix/") -> path.removePrefix(prefix)
            else -> null
        }
    }

    internal fun rewrite(url: HttpUrl, from: HttpUrl, to: HttpUrl): HttpUrl {
        if (from == to) return url
        val rest = relativePath(url, from) ?: return url
        return url.newBuilder().scheme(to.scheme).host(to.host).port(to.port)
            .encodedPath(to.encodedPath.trimEnd('/') + rest)
            .build()
    }

    internal fun isPrivate(url: HttpUrl): Boolean = LocalHosts.acceptsSelfSigned(url.host)

    /** Ohne `Net`-Interceptor: die Prüfung trägt nie einen Token. */
    private val probeClient: OkHttpClient by lazy {
        Net.client.newBuilder().apply { interceptors().clear() }
            // Eigene Warteschlange: wartende Anfragen dürfen die Prüfung nicht aufhalten.
            .dispatcher(Dispatcher())
            .connectTimeout(PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .callTimeout(PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            .build()
    }

    private fun probeStatus(base: HttpUrl): CompletableFuture<Boolean> {
        val result = CompletableFuture<Boolean>()
        val request = Request.Builder().url(endpoint(base, "status"))
            // Eigene Header der Adresse (z. B. Zugangsschutz davor) braucht schon die Prüfung.
            .apply { CustomHeadersStore.headers(base).forEach { (n, v) -> header(n, v) } }
            .build()
        probeClient.newCall(request).enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) { result.complete(false) }
            override fun onResponse(call: Call, response: Response) {
                result.complete(response.use { it.isSuccessful && isAudiobookshelf(runCatching { it.body.string() }.getOrNull()) })
            }
        })
        return result
    }

    internal fun isAudiobookshelf(statusJson: String?): Boolean = runCatching {
        AbsJson.decoder.parseToJsonElement(statusJson!!).jsonObject["app"]?.jsonPrimitive?.content == "audiobookshelf"
    }.getOrDefault(false)

    private fun endpoint(base: HttpUrl, path: String): HttpUrl =
        base.newBuilder().encodedPath(base.encodedPath.trimEnd('/') + "/" + path).build()

    enum class Check { sameServer, differentServer, unreachable }

    /** Beim Speichern: gehört [address] zum selben Server (gleicher Benutzer hinter `/api/me`)? */
    suspend fun check(address: HttpUrl, token: String, userId: String): Check = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        if (!probe(address).await()) return@withContext Check.unreachable
        val request = Request.Builder().url(endpoint(address, "api/me")).header("Authorization", "Bearer $token")
            .apply { CustomHeadersStore.headers(address).forEach { (n, v) -> header(n, v) } }
            .build()
        val response = runCatching { probeClient.newCall(request).execute() }.getOrNull() ?: return@withContext Check.unreachable
        response.use { r ->
            if (r.code >= 500) return@use Check.unreachable
            val id = runCatching { AbsJson.decoder.parseToJsonElement(r.body.string()).jsonObject["id"]?.jsonPrimitive?.content }.getOrNull()
            if (r.isSuccessful && id == userId) Check.sameServer else Check.differentServer
        }
    }
}
