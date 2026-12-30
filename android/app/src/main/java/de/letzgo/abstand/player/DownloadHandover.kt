@file:OptIn(UnstableApi::class)

package de.letzgo.abstand.player

import android.net.Uri
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.FileDataSource
import androidx.media3.datasource.TransferListener
import de.letzgo.abstand.data.AbsAudioTrack
import de.letzgo.abstand.data.AbsDownloadManifest
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs

/**
 * Laufenden Stream ohne hörbare Lücke auf die fertig geladenen Dateien umstellen (iOS: `handOverToLocalFiles`).
 *
 * iOS braucht dafür einen zweiten, stumm mitlaufenden Player. Hier genügt die Datenquelle: Der Server liefert
 * genau die Datei, die auch geladen wurde. Der Player läuft einfach weiter und bekommt die nächsten Bytes von der
 * Platte statt aus dem Netz — Position, Tempo, Klang, Sleep-Timer und Hörzeit bleiben unberührt.
 */
class DownloadHandover {
    private val files = ConcurrentHashMap<String, File>()
    private val lengths = ConcurrentHashMap<String, Long>()

    /** Länge der Datei hinter der Stream-Adresse [url], wie der Server sie gemeldet hat. */
    fun noteStreamLength(url: String, length: Long) {
        lengths[url] = length
    }

    /** Ab jetzt aus [byUrl] (Stream-Adresse → Datei) lesen. `false`, wenn eine Datei nicht zum Stream passt. */
    fun use(byUrl: Map<String, File>): Boolean {
        if (byUrl.any { (url, file) -> !matches(url, file) }) return false
        files.putAll(byUrl)
        return true
    }

    fun isActive(url: String): Boolean = files.containsKey(url)

    /** Datei für [url]; `null`, solange gestreamt wird oder wenn sie inzwischen fehlt (Download gelöscht). */
    fun localFile(url: String): File? = files[url]?.takeIf { matches(url, it) }

    fun clear() {
        files.clear()
        lengths.clear()
    }

    private fun matches(url: String, file: File): Boolean {
        val size = file.length()
        return size > 0 && (lengths[url] ?: size) == size
    }

    companion object {
        /** Gleiche Aufteilung wie im Stream — sonst passen Zeiten und Spurnummern nicht zusammen. */
        fun tracksMatch(stream: List<AbsAudioTrack>, download: List<AbsDownloadManifest.Track>): Boolean =
            stream.isNotEmpty() && stream.size == download.size &&
                stream.sortedBy { it.index }.zip(download.sortedBy { it.index })
                    .all { (a, b) -> a.index == b.index && abs(a.startOffset - b.startOffset) < 1 }
    }
}

/** Liest aus dem Netz, bis [DownloadHandover] eine Datei kennt, und macht dann an derselben Stelle in ihr weiter. */
class DownloadHandoverDataSource(private val upstream: DataSource, private val handover: DownloadHandover) : DataSource {
    private val listeners = mutableListOf<TransferListener>()
    private var source: DataSource? = null
    private var uri: Uri? = null
    private var headers: Map<String, List<String>> = emptyMap()
    private var url = ""
    private var position = 0L
    private var remaining = C.LENGTH_UNSET.toLong()
    private var mayHandOver = false

    override fun addTransferListener(transferListener: TransferListener) {
        listeners += transferListener
        upstream.addTransferListener(transferListener)
    }

    override fun open(dataSpec: DataSpec): Long {
        url = dataSpec.uri.toString()
        position = dataSpec.position
        uri = dataSpec.uri
        headers = emptyMap()
        mayHandOver = false
        if (dataSpec.uri.scheme != "http" && dataSpec.uri.scheme != "https") return openUpstream(dataSpec)
        handover.localFile(url)?.let { file ->
            openFile(file, dataSpec.length)?.let { (local, length) ->
                source = local
                remaining = length
                return length
            }
        }
        val length = openUpstream(dataSpec)
        if (length != C.LENGTH_UNSET.toLong()) {
            if (dataSpec.length == C.LENGTH_UNSET.toLong()) handover.noteStreamLength(url, position + length)
            mayHandOver = true
        }
        return length
    }

    private fun openUpstream(dataSpec: DataSpec): Long {
        source = upstream
        remaining = upstream.open(dataSpec)
        uri = upstream.uri ?: dataSpec.uri
        headers = upstream.responseHeaders
        return remaining
    }

    private fun openFile(file: File, length: Long): Pair<DataSource, Long>? {
        val local = FileDataSource()
        listeners.forEach(local::addTransferListener)
        return try {
            local to local.open(DataSpec(Uri.fromFile(file), position, length))
        } catch (e: IOException) {
            Log.w(TAG, "local file not readable, keeps streaming: ${e.message}")
            runCatching { local.close() }
            null
        }
    }

    /** Mitten im Lesen: erst die Datei öffnen, dann die Verbindung schließen. */
    private fun handOver() {
        mayHandOver = false
        val file = handover.localFile(url) ?: return
        val (local, _) = openFile(file, remaining) ?: return
        source = local
        runCatching { upstream.close() }
        Log.i(TAG, "stream continues from the downloaded file")
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (mayHandOver && remaining > 0 && handover.isActive(url)) handOver()
        val current = source ?: return C.RESULT_END_OF_INPUT
        val count = current.read(buffer, offset, length)
        if (count > 0) {
            position += count
            if (remaining != C.LENGTH_UNSET.toLong()) remaining -= count
        }
        return count
    }

    override fun getUri(): Uri? = uri

    override fun getResponseHeaders(): Map<String, List<String>> = headers

    override fun close() {
        val current = source
        source = null
        uri = null
        mayHandOver = false
        current?.close()
    }

    class Factory(private val upstream: DataSource.Factory, private val handover: DownloadHandover) : DataSource.Factory {
        override fun createDataSource(): DataSource = DownloadHandoverDataSource(upstream.createDataSource(), handover)
    }

    private companion object {
        const val TAG = "DownloadHandover"
    }
}
