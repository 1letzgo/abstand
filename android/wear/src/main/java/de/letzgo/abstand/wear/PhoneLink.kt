package de.letzgo.abstand.wear

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.watchlink.WatchCodec
import de.letzgo.abstand.watchlink.WatchControl
import de.letzgo.abstand.watchlink.WatchRequest
import de.letzgo.abstand.watchlink.WatchTitle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/** Stand des Handys, [receivedAt] in `elapsedRealtime`-Millisekunden zum Weiterrechnen der Position. */
data class PhoneState(val state: PhoneUpdate.State, val receivedAt: Long)

/** Alles, was die Uhr vom Handy weiß und ihm sagt. Aufruf nur vom Main-Thread. */
class PhoneLink(private val context: Context, private val scope: CoroutineScope, private val library: WatchLibrary, private val transport: PhoneTransport) {
    private val stateFile = File(context.filesDir, "phone.bin")

    private val _phone = MutableStateFlow(loadLast())
    val phone: StateFlow<PhoneState?> = _phone.asStateFlow()

    /** `null` = noch nicht versucht. */
    private val _isReachable = MutableStateFlow<Boolean?>(null)
    val isReachable: StateFlow<Boolean?> = _isReachable.asStateFlow()

    private val _updates = MutableSharedFlow<PhoneUpdate>(extraBufferCapacity = 32)
    val updates: SharedFlow<PhoneUpdate> = _updates.asSharedFlow()

    /** Schlüssel des Titels, der gerade auf der Uhr läuft (gesetzt vom [WatchPlaybackService]). */
    var playingHere: String? = null

    /** Läuft, solange die App sichtbar ist: das Handy meldet Änderungen nur nach einem Hallo. */
    suspend fun stayInTouch(): Nothing {
        while (true) {
            if (send(WatchRequest.Hello)) sendReports()
            delay(if (_isReachable.value == true) HELLO_MS else RETRY_MS)
        }
    }

    suspend fun send(request: WatchRequest): Boolean = deliver(request) == true

    /** `false` = kein Handy da, `null` = Fehler beim Senden, also unklar, ob es ankam. */
    private suspend fun deliver(request: WatchRequest): Boolean? {
        val sent = try {
            withContext(Dispatchers.IO) { transport.send(WatchCodec.encode(request)) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w("PhoneLink", "Handy nicht erreicht: ${e.message}")
            null
        }
        _isReachable.value = sent == true
        return sent
    }

    fun control(action: WatchControl) { scope.launch { send(WatchRequest.Control(action)) } }

    fun play(title: WatchTitle) { scope.launch { send(WatchRequest.Play(title.itemId, title.episodeId)) } }

    /** Offenen Fortschritt schicken; gelöscht wird er erst nach der Bestätigung. */
    suspend fun sendReports() {
        val reports = library.reportsToSend(_phone.value?.state?.account)
        if (reports.isNotEmpty() && deliver(WatchRequest.Reports(reports)) == false) library.notSent()
    }

    suspend fun receive(data: ByteArray) {
        val update = WatchCodec.update(data) ?: return
        _isReachable.value = true
        when (update) {
            is PhoneUpdate.State -> {
                _phone.value = PhoneState(update, SystemClock.elapsedRealtime())
                (update.continueListening + update.downloads + listOfNotNull(update.nowPlaying?.title)).forEach { library.adoptPhonePosition(it, isPlayingHere = it.key == playingHere) }
                withContext(Dispatchers.IO) { runCatching { stateFile.writeBytes(data) } }
            }
            is PhoneUpdate.Cover -> withContext(Dispatchers.IO) { saveCover(update) }
            is PhoneUpdate.ReportsDone -> library.confirmReports(update.ids)
            else -> Unit
        }
        _updates.emit(update)
    }

    /** Letzter bekannter Stand für den Start ohne Handy; was damals lief, läuft jetzt nicht sicher weiter. */
    private fun loadLast(): PhoneState? {
        val state = runCatching { WatchCodec.update(stateFile.readBytes()) }.getOrNull() as? PhoneUpdate.State ?: return null
        return PhoneState(state.copy(nowPlaying = null), 0L)
    }

    // MARK: - Cover

    private val coversDir = File(context.cacheDir, "covers")
    private val asked = HashSet<String>()
    private val covers = HashMap<String, Bitmap>()

    private fun coverFile(itemId: String) = File(coversDir, itemId.replace(Regex("[^A-Za-z0-9_-]"), "_"))

    /** Aus dem Speicher, sonst einmal je App-Start vom Handy. `null`, bis [updates] das Cover meldet. */
    suspend fun cover(itemId: String): Bitmap? {
        covers[itemId]?.let { return it }
        val bitmap = withContext(Dispatchers.IO) { coverFile(itemId).takeIf { it.length() > 0 }?.let { BitmapFactory.decodeFile(it.path) } }
        if (bitmap != null) covers[itemId] = bitmap
        else if (_isReachable.value == true && asked.add(itemId) && !send(WatchRequest.Cover(itemId))) asked -= itemId
        return bitmap
    }

    private fun saveCover(update: PhoneUpdate.Cover) {
        if (update.jpeg.isEmpty()) return
        runCatching {
            coversDir.mkdirs()
            coverFile(update.itemId).writeBytes(Base64.decode(update.jpeg, Base64.NO_WRAP))
        }
    }

    private companion object {
        const val HELLO_MS = 20_000L
        const val RETRY_MS = 4_000L
    }
}
