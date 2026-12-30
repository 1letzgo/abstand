package de.letzgo.abstand.transcript

import android.util.Log
import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.logic.PlayerTranscriptTrackCache
import de.letzgo.abstand.logic.SubtitleFiles
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.Charset

/**
 * Untertitel eines heruntergeladenen Titels: liegen als `subtitles/track_<index>.<ext>` im Download-Ordner
 * (gehen also mit ihm) und ersetzen für ihren Track die eigene Texterkennung.
 */
object SubtitleLibrary {
    private const val TAG = "SubtitleLibrary"
    private const val DIR = "subtitles"
    private const val FETCH_TIMEOUT_MS = 8_000L

    /** Kennung im Transkript, damit Untertitel nie mit Erkanntem gemischt werden. */
    const val LOCALE_IDENTIFIER = "subtitles"

    /** Schon auf dem Server nachgesehen (je App-Start einmal), damit das Mitlesen sonst sofort beginnt. */
    private val checkedFolders = HashSet<String>()

    fun localFile(downloadRoot: File, serverTrackIndex: Int): File? = SubtitleFiles.EXTENSIONS
        .map { File(File(downloadRoot, DIR), "track_$serverTrackIndex.$it") }.firstOrNull { it.isFile }

    /** Untertitel zu einer geladenen Audiodatei (`track_<index>.<ext>`). */
    fun localFileFor(audioFile: File): File? {
        val index = audioFile.name.removePrefix("track_").substringBefore('.').toIntOrNull() ?: return null
        return localFile(audioFile.parentFile ?: return null, index)
    }

    /** Transkript aus der Untertiteldatei neben [audioFile]; `null`, wenn keine da ist oder sie leer bleibt. */
    suspend fun transcript(audioFile: File, trackIndex: Int, duration: Double): PlayerTranscriptTrackCache? = withContext(Dispatchers.IO) {
        val file = localFileFor(audioFile) ?: return@withContext null
        runCatching { SubtitleFiles.transcript(SubtitleFiles.parse(decode(file.readBytes()), file.extension), trackIndex, LOCALE_IDENTIFIER, duration) }
            .onFailure { Log.w(TAG, "unreadable subtitle file: ${it.message}") }.getOrNull()
    }

    /** Vor dem Mitlesen: fehlen Untertitel, kurz auf dem Server nachsehen (nach dem Download hinzugefügt). */
    suspend fun fetchIfNeeded(client: AbsApiClient?, itemId: String, episodeId: String?, downloadRoot: File, languageTag: String?) {
        if (client == null || File(downloadRoot, DIR).isDirectory) return
        if (!synchronized(checkedFolders) { checkedFolders.add(downloadRoot.path) }) return
        val answered = withTimeoutOrNull(FETCH_TIMEOUT_MS) { fetch(client, itemId, episodeId, downloadRoot, languageTag) }
        if (answered != true) synchronized(checkedFolders) { checkedFolders.remove(downloadRoot.path) }
    }

    /** Alle passenden Untertitel laden. `false`: Server nicht erreicht. Scheitert nie laut, der Titel läuft auch ohne. */
    suspend fun fetch(client: AbsApiClient, itemId: String, episodeId: String?, downloadRoot: File, languageTag: String?): Boolean = try {
        val item = AbsJson.decoder.parseToJsonElement(client.itemResponseData(itemId)) as? JsonObject
        val matches = item?.let { SubtitleFiles.matches(it, episodeId, languageTag ?: languageOf(it)) }.orEmpty()
        for (match in matches) {
            val bytes = client.authenticatedData(client.itemFileDownloadURL(itemId, match.ino))
            withContext(Dispatchers.IO) {
                val dir = File(downloadRoot, DIR).apply { mkdirs() }
                val part = File(dir, "track_${match.trackIndex}.${match.extension}.part")
                part.writeBytes(bytes)
                part.renameTo(File(dir, "track_${match.trackIndex}.${match.extension}"))
            }
        }
        true
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "subtitle fetch failed: ${e.message}")
        false
    }

    private fun languageOf(item: JsonObject): String? = runCatching {
        ((item["media"] as? JsonObject)?.get("metadata") as? JsonObject)?.get("language")
            ?.let { it as? kotlinx.serialization.json.JsonPrimitive }?.takeIf { it.isString }?.content
    }.getOrNull()

    /** UTF-8 oder UTF-16 mit Kennung, sonst das alte Windows-Format vieler .srt-Dateien. */
    internal fun decode(bytes: ByteArray): String {
        if (bytes.size >= 2) {
            val bom = (bytes[0].toInt() and 0xFF shl 8) or (bytes[1].toInt() and 0xFF)
            if (bom == 0xFEFF || bom == 0xFFFE) return String(bytes, Charsets.UTF_16)
        }
        return try {
            Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString()
        } catch (_: CharacterCodingException) {
            String(bytes, Charset.forName("windows-1252"))
        }
    }
}
