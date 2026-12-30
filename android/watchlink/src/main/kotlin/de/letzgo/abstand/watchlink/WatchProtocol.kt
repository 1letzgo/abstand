package de.letzgo.abstand.watchlink

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream

/**
 * Sprache zwischen Uhr und Handy. Die Uhr fragt ([WatchRequest]), das Handy antwortet oder meldet
 * Neues ([PhoneUpdate]). Anmeldung und Server kennt nur das Handy.
 */
object WatchPaths {
    const val PREFIX = "/abstand"
    const val REQUEST = "$PREFIX/request"
    const val UPDATE = "$PREFIX/update"

    /** Dahinter folgt die `transferId` aus [WatchRequest.File]. */
    const val FILE = "$PREFIX/file/"
    const val PHONE_CAPABILITY = "abstand_phone"
    const val WATCH_CAPABILITY = "abstand_watch"

    fun transferId(path: String): String? = path.takeIf { it.startsWith(FILE) }?.removePrefix(FILE)?.ifEmpty { null }
}

/** Ein Hörbuch oder eine Podcast-Folge; [key] ist auf beiden Geräten derselbe. */
@Serializable
data class WatchTitle(
    val itemId: String,
    val episodeId: String? = null,
    val title: String,
    val author: String = "",
    val duration: Double = 0.0,
    val position: Double = 0.0,
    /** Stand von [position] in Millisekunden seit 1970; 0 = nie gehört. */
    val updatedAt: Long = 0,
    /** Liegt schon auf dem Handy und kann sofort auf die Uhr. */
    val onPhone: Boolean = false,
) {
    val key: String get() = if (episodeId.isNullOrBlank()) itemId else "$itemId-$episodeId"
}

@Serializable
data class WatchNowPlaying(
    val title: WatchTitle,
    val chapter: String = "",
    val isPlaying: Boolean = false,
    val rate: Float = 1f,
) {
    /** Position nach [elapsedMs] seit Empfang, ohne dass das Handy jede Sekunde senden muss. */
    fun positionAfter(elapsedMs: Long): Double {
        val moved = if (isPlaying) maxOf(0L, elapsedMs) / 1000.0 * rate else 0.0
        val position = title.position + moved
        return if (title.duration > 0) position.coerceIn(0.0, title.duration) else maxOf(0.0, position)
    }
}

/** Eine Audiodatei eines Titels, [start] und [duration] in Sekunden, [size] in Bytes. */
@Serializable
data class WatchTrack(val index: Int, val start: Double, val duration: Double, val size: Long, val extension: String)

@Serializable
data class WatchChapter(val start: Double, val title: String)

/** Fortschritt von der Uhr. [id] macht die Meldung einmalig, falls die Antwort verloren geht. */
@Serializable
data class WatchReport(
    val id: String,
    val account: String,
    val itemId: String,
    val episodeId: String? = null,
    val position: Double,
    val duration: Double,
    val isFinished: Boolean = false,
    val updatedAt: Long,
    val listenedSeconds: Int = 0,
)

enum class WatchControl { Toggle, Pause, Back, Forward, NextRate, VolumeUp, VolumeDown }

@Serializable
sealed interface WatchRequest {
    /** Die Uhr-App ist sichtbar: Stand schicken und eine Weile bei Änderungen nachmelden. */
    @Serializable @SerialName("hello")
    data object Hello : WatchRequest

    @Serializable @SerialName("control")
    data class Control(val action: WatchControl) : WatchRequest

    /** Auf dem Handy abspielen. */
    @Serializable @SerialName("play")
    data class Play(val itemId: String, val episodeId: String? = null) : WatchRequest

    /** Dateiliste für den Download auf die Uhr. */
    @Serializable @SerialName("contents")
    data class Contents(val itemId: String, val episodeId: String? = null) : WatchRequest

    @Serializable @SerialName("file")
    data class File(val itemId: String, val episodeId: String? = null, val track: Int, val offset: Long, val transferId: String) : WatchRequest

    @Serializable @SerialName("cover")
    data class Cover(val itemId: String) : WatchRequest

    @Serializable @SerialName("reports")
    data class Reports(val reports: List<WatchReport>) : WatchRequest
}

@Serializable
sealed interface PhoneUpdate {
    /** [account] ist ein Fingerabdruck des Kontos, `null` = abgemeldet. */
    @Serializable @SerialName("state")
    data class State(
        val account: String? = null,
        val nowPlaying: WatchNowPlaying? = null,
        val continueListening: List<WatchTitle> = emptyList(),
        val downloads: List<WatchTitle> = emptyList(),
        val backSeconds: Int = 15,
        val forwardSeconds: Int = 30,
    ) : PhoneUpdate

    @Serializable @SerialName("contents")
    data class Contents(val account: String, val title: WatchTitle, val tracks: List<WatchTrack>, val chapters: List<WatchChapter> = emptyList()) : PhoneUpdate

    /** Das Handy lädt den Titel erst selbst ([isLoading]) oder kann ihn nicht liefern. */
    @Serializable @SerialName("contentsMissing")
    data class ContentsMissing(val key: String, val isLoading: Boolean) : PhoneUpdate

    @Serializable @SerialName("fileMissing")
    data class FileMissing(val transferId: String) : PhoneUpdate

    /** JPEG als Base64, leer = kein Cover. */
    @Serializable @SerialName("cover")
    data class Cover(val itemId: String, val jpeg: String = "") : PhoneUpdate

    @Serializable @SerialName("playFailed")
    data class PlayFailed(val key: String) : PhoneUpdate

    /** Diese Meldungen sind verbucht und können auf der Uhr weg. */
    @Serializable @SerialName("reportsDone")
    data class ReportsDone(val ids: List<String>) : PhoneUpdate
}

/** Gepacktes JSON; Unbekanntes (neuere App auf der Gegenseite) ergibt `null` statt eines Absturzes. */
object WatchCodec {
    /** Obergrenze der Play-Dienste für eine Nachricht (100 KB). */
    const val MAX_BYTES = 100_000
    private const val MAX_UNPACKED = 4_000_000

    val json = Json { ignoreUnknownKeys = true; encodeDefaults = false; coerceInputValues = true }

    fun encode(request: WatchRequest): ByteArray = pack(json.encodeToString(WatchRequest.serializer(), request))
    fun encode(update: PhoneUpdate): ByteArray = pack(json.encodeToString(PhoneUpdate.serializer(), update))
    fun request(bytes: ByteArray): WatchRequest? = decode(WatchRequest.serializer(), bytes)
    fun update(bytes: ByteArray): PhoneUpdate? = decode(PhoneUpdate.serializer(), bytes)

    private fun <T> decode(serializer: KSerializer<T>, bytes: ByteArray): T? =
        runCatching { json.decodeFromString(serializer, unpack(bytes)) }.getOrNull()

    private fun pack(text: String): ByteArray =
        ByteArrayOutputStream().also { out -> GZIPOutputStream(out).use { it.write(text.toByteArray()) } }.toByteArray()

    private fun unpack(bytes: ByteArray): String = GZIPInputStream(ByteArrayInputStream(bytes)).use { input ->
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(16_384)
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            out.write(buffer, 0, read)
            check(out.size() <= MAX_UNPACKED) { "Nachricht zu groß" }
        }
        out.toString(Charsets.UTF_8.name())
    }
}
