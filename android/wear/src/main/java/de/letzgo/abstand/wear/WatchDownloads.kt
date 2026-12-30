package de.letzgo.abstand.wear

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.watchlink.WatchCodec
import de.letzgo.abstand.watchlink.WatchRequest
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.watchlink.WatchTrack
import de.letzgo.abstand.wear.ui.MainActivity
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.util.UUID

sealed interface WatchDownload {
    data object Waiting : WatchDownload
    data object LoadingOnPhone : WatchDownload
    data class Copying(val percent: Int) : WatchDownload
    data class Failed(val message: String) : WatchDownload

    val isActive: Boolean get() = this !is Failed
}

/**
 * Kopiert Titel vom Handy auf die Uhr, einen nach dem anderen und Datei für Datei. Nach einem Abriss
 * geht es am letzten Byte weiter. Die Liste ist gespeichert; [resume] setzt sie beim Öffnen fort.
 */
class WatchDownloads(private val context: Context, private val scope: CoroutineScope, private val library: WatchLibrary, private val phone: PhoneLink) {
    private val queueFile = File(context.filesDir, "queue.json")
    private var queue: List<WatchTitle> =
        runCatching { WatchCodec.json.decodeFromString(ListSerializer(WatchTitle.serializer()), queueFile.readText()) }.getOrNull().orEmpty()

    private val _states = MutableStateFlow<Map<String, WatchDownload>>(queue.associate { it.key to WatchDownload.Waiting })
    val states: StateFlow<Map<String, WatchDownload>> = _states.asStateFlow()

    private var job: Job? = null
    private var currentKey: String? = null
    private val offers = HashMap<String, CompletableDeferred<(suspend (File) -> Unit)?>>()

    val isRunning: Boolean get() = job?.isActive == true

    fun start(title: WatchTitle) {
        if (queue.none { it.key == title.key }) saveQueue(queue + title)
        set(title.key, WatchDownload.Waiting)
        resume()
    }

    fun cancel(key: String) {
        saveQueue(queue.filterNot { it.key == key })
        _states.value -= key
        if (library.title(key)?.isComplete == false) library.remove(key)
        if (currentKey == key) { job?.cancel(); job = null; resume() }
    }

    fun remove(key: String) {
        cancel(key)
        library.remove(key)
    }

    fun resume() {
        if (queue.isEmpty() || isRunning) return
        // Vordergrunddienst, damit das Kopieren bei dunklem Display weiterläuft.
        runCatching { ContextCompat.startForegroundService(context, Intent(context, WatchDownloadService::class.java)) }
            .onFailure { Log.w(TAG, "Dienst nicht gestartet: ${it.message}") }
        job = scope.launch {
            while (true) {
                val title = queue.firstOrNull() ?: break
                currentKey = title.key
                val failure = copy(title)
                currentKey = null
                saveQueue(queue.filterNot { it.key == title.key })
                if (failure == null) _states.value -= title.key else set(title.key, WatchDownload.Failed(failure))
            }
        }.also { started -> started.invokeOnCompletion { scope.launch { if (!isRunning) WatchDownloadService.stop(context) } } }
    }

    /** `null` = fertig, sonst der Grund für den Abbruch. */
    private suspend fun copy(title: WatchTitle): String? {
        val contents = contents(title) ?: return tr("Your phone can’t provide this title right now")
        // Namen wie in der Liste: das Handy kennt bei Folgen hier nur den Sprecher statt der Sendung.
        val stored = library.save(contents.copy(title = contents.title.copy(title = title.title, author = title.author)))
        val total = contents.tracks.sumOf { it.size }
        if (context.filesDir.usableSpace < total - library.loadedBytes(stored) + SPARE_BYTES) {
            library.remove(stored.key)
            return tr("Not enough space on the watch")
        }
        set(title.key, WatchDownload.Copying(percent(stored, total)))
        for (track in library.missingTracks(stored)) {
            var attempts = 0
            while (!copyTrack(stored, track, total)) {
                if (++attempts >= MAX_ATTEMPTS) return tr("Connection interrupted. Try again.")
                delay(attempts * 5_000L)
            }
        }
        return null
    }

    /** Fragt nach der Dateiliste und wartet, falls das Handy den Titel erst selbst laden muss. */
    private suspend fun contents(title: WatchTitle): PhoneUpdate.Contents? {
        var unanswered = 0
        repeat(MAX_PHONE_WAIT_ROUNDS) {
            val answer = ask(WatchRequest.Contents(title.itemId, title.episodeId), ANSWER_MS) { update ->
                (update as? PhoneUpdate.Contents)?.title?.key == title.key || (update as? PhoneUpdate.ContentsMissing)?.key == title.key
            }
            when {
                answer is PhoneUpdate.Contents -> return answer
                answer is PhoneUpdate.ContentsMissing && !answer.isLoading -> return null
                answer is PhoneUpdate.ContentsMissing -> { unanswered = 0; set(title.key, WatchDownload.LoadingOnPhone) }
                ++unanswered >= MAX_ATTEMPTS -> return null
            }
            delay(PHONE_WAIT_MS)
        }
        return null
    }

    private suspend fun ask(request: WatchRequest, timeout: Long, matches: (PhoneUpdate) -> Boolean): PhoneUpdate? = coroutineScope {
        // Zuhören, bevor gefragt wird: die Antwort kann sofort kommen.
        val answer = async(start = CoroutineStart.UNDISPATCHED) { withTimeoutOrNull(timeout) { phone.updates.first(matches) } }
        if (phone.send(request)) answer.await() else null.also { answer.cancel() }
    }

    private suspend fun copyTrack(stored: StoredTitle, track: WatchTrack, total: Long): Boolean = coroutineScope {
        val part = library.partFile(stored, track)
        if (part.length() > track.size) part.delete()
        if (part.length() == track.size && library.finishTrack(stored, track)) return@coroutineScope true
        val transferId = UUID.randomUUID().toString()
        val offer = CompletableDeferred<(suspend (File) -> Unit)?>()
        offers[transferId] = offer
        val refusal = launch(start = CoroutineStart.UNDISPATCHED) {
            phone.updates.first { (it as? PhoneUpdate.FileMissing)?.transferId == transferId }
            offer.complete(null)
        }
        try {
            val title = stored.contents.title
            if (!phone.send(WatchRequest.File(title.itemId, title.episodeId, track.index, part.length(), transferId))) return@coroutineScope false
            val receive = withTimeoutOrNull(ANSWER_MS) { offer.await() } ?: return@coroutineScope false
            val transfer = launch { runCatching { receive(part) }.onFailure { Log.w(TAG, "Übertragung: ${it.message}") } }
            var size = part.length()
            var quiet = 0
            // Nach dem Ende kurz warten: das System schreibt die letzten Bytes evtl. noch.
            while (part.length() < track.size && quiet < if (transfer.isActive) STALL_SECONDS else 3) {
                delay(1_000)
                if (part.length() > size) { size = part.length(); quiet = 0 } else quiet++
                set(stored.key, WatchDownload.Copying(percent(stored, total)))
            }
            transfer.cancel()
            library.finishTrack(stored, track)
        } finally {
            refusal.cancel()
            offers -= transferId
        }
    }

    /** Das Handy bietet eine Datei an; `false`, wenn sie niemand (mehr) will. [receive] schreibt sie. */
    fun offerFile(transferId: String, receive: suspend (File) -> Unit): Boolean = offers[transferId]?.complete(receive) == true

    private fun percent(stored: StoredTitle, total: Long): Int = if (total <= 0) 0 else (library.loadedBytes(stored) * 100 / total).toInt().coerceIn(0, 100)

    private fun set(key: String, state: WatchDownload) { _states.value += key to state }

    private fun saveQueue(next: List<WatchTitle>) {
        queue = next
        runCatching { queueFile.writeText(WatchCodec.json.encodeToString(ListSerializer(WatchTitle.serializer()), next)) }
    }

    private companion object {
        const val TAG = "WatchDownloads"
        const val SPARE_BYTES = 150_000_000L
        const val ANSWER_MS = 25_000L
        const val PHONE_WAIT_MS = 10_000L
        const val MAX_PHONE_WAIT_ROUNDS = 360
        const val MAX_ATTEMPTS = 6
        const val STALL_SECONDS = 45
    }
}

/** Hält die Uhr-App während des Kopierens am Leben. */
class WatchDownloadService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(CHANNEL, tr("Downloads"), NotificationManager.IMPORTANCE_LOW))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val notification: Notification = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_download).setContentTitle(tr("Download to watch")).setContentIntent(open).setOngoing(true).build()
        ServiceCompat.startForeground(this, 1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        isForeground = true
        // Schon wieder vorbei, bevor der Dienst da war.
        if (!WearApplication.instance.downloads.isRunning) stopSelf()
        return START_NOT_STICKY
    }

    /** Android 15 begrenzt solche Dienste auf 6 Stunden am Tag; weiter geht es beim nächsten Öffnen. */
    override fun onTimeout(startId: Int, fgsType: Int) = stopSelf()

    override fun onDestroy() {
        isForeground = false
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "downloads"
        private var isForeground = false

        /** Android beendet die App, wenn ein Dienst vor seiner Benachrichtigung gestoppt wird; dann stoppt er sich selbst. */
        fun stop(context: Context) {
            if (isForeground) context.stopService(Intent(context, WatchDownloadService::class.java))
        }
    }
}
