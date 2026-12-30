package de.letzgo.abstand.wear

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.ForwardingPlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaController
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import androidx.media3.session.SessionToken
import androidx.media3.ui.WearUnsuitableOutputPlaybackSuppressionResolverListener
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import de.letzgo.abstand.watchlink.WatchControl
import de.letzgo.abstand.watchlink.WatchRequest
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.watchlink.WatchTracks
import de.letzgo.abstand.wear.ui.MainActivity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch

/** `<Titel>#<Dateinummer>`: der Dienst sucht die Datei selbst, fremde Apps können keine Pfade vorgeben. */
private fun mediaId(key: String, track: Int) = "$key#$track"
private fun keyOf(mediaId: String?): String? = mediaId?.substringBeforeLast('#', "")?.ifEmpty { null }
private fun trackOf(mediaId: String): Int? = mediaId.substringAfterLast('#').toIntOrNull()

/** Spielt Titel von der Uhr selbst, auch bei dunklem Display und ohne Handy. */
@OptIn(UnstableApi::class)
class WatchPlaybackService : MediaSessionService() {
    private val app get() = WearApplication.instance
    private var session: MediaSession? = null
    private var saver: Job? = null
    private var listenedMs = 0L
    private var countedAt = 0L

    override fun onCreate() {
        super.onCreate()
        val exo = ExoPlayer.Builder(this)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_SPEECH).build(), true)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_LOCAL)
            // Ohne Kopfhörer nicht über einen fehlenden Lautsprecher „spielen“, sondern die Auswahl öffnen.
            .setSuppressPlaybackOnUnsuitableOutput(true)
            .build()
        exo.addListener(WearUnsuitableOutputPlaybackSuppressionResolverListener(this))
        exo.addListener(object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) = playingChanged(exo, isPlaying)
            override fun onPlaybackStateChanged(state: Int) { if (state == Player.STATE_ENDED) ended(exo) }
        })
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        session = MediaSession.Builder(this, WholeTitlePlayer(exo, app.library, app.phone) { save(exo, isMoved = true) }).setSessionActivity(open).setCallback(Callback()).build()
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

    override fun onDestroy() {
        session?.run { save(player); player.release(); release() }
        session = null
        app.phone.playingHere = null
        super.onDestroy()
    }

    private inner class Callback : MediaSession.Callback {
        override fun onAddMediaItems(session: MediaSession, controller: MediaSession.ControllerInfo, items: MutableList<MediaItem>): ListenableFuture<MutableList<MediaItem>> =
            Futures.immediateFuture(items.mapNotNullTo(mutableListOf()) { item ->
                val stored = keyOf(item.mediaId)?.let(app.library::title) ?: return@mapNotNullTo null
                val track = stored.contents.tracks.firstOrNull { it.index == trackOf(item.mediaId) } ?: return@mapNotNullTo null
                item.buildUpon().setUri(Uri.fromFile(app.library.file(stored, track))).build()
            })
    }

    // MARK: - Fortschritt

    private fun playingChanged(player: Player, isPlaying: Boolean) {
        app.phone.playingHere = if (isPlaying) keyOf(player.currentMediaItem?.mediaId) else null
        if (!isPlaying) {
            saver?.cancel()
            if (player.playbackState != Player.STATE_ENDED) save(player)
            app.scope.launch { app.phone.sendReports() }
            return
        }
        countedAt = SystemClock.elapsedRealtime()
        saver?.cancel()
        saver = app.scope.launch {
            var ticks = 0
            while (true) {
                delay(SAVE_MS)
                save(player)
                if (++ticks % SAVES_PER_REPORT == 0) app.phone.sendReports()
            }
        }
    }

    private fun save(player: Player, isFinished: Boolean = false, isMoved: Boolean = false) {
        val key = keyOf(player.currentMediaItem?.mediaId) ?: return
        val stored = app.library.title(key) ?: return
        val now = SystemClock.elapsedRealtime()
        if (countedAt > 0) listenedMs += now - countedAt
        countedAt = if (player.isPlaying) now else 0
        val seconds = (listenedMs / 1000).toInt()
        // Nur geladen, nicht gehört: der Stand des Handys bleibt maßgeblich.
        if (seconds == 0 && !isFinished && !isMoved) return
        listenedMs -= seconds * 1000L
        val position = if (isFinished) stored.contents.title.duration else WatchTracks.position(stored.contents.tracks, player.currentMediaItemIndex, player.currentPosition / 1000.0)
        app.library.record(key, position, seconds, isFinished, System.currentTimeMillis())
    }

    private fun ended(player: Player) {
        save(player, isFinished = true)
        player.clearMediaItems()
        app.scope.launch { app.phone.sendReports() }
    }

    private companion object {
        const val SAVE_MS = 5_000L
        const val SAVES_PER_REPORT = 12
    }
}

/** Vor und zurück über Dateigrenzen hinweg, auch für Kopfhörertasten und die Systemsteuerung. */
@OptIn(UnstableApi::class)
private class WholeTitlePlayer(player: Player, private val library: WatchLibrary, private val phone: PhoneLink, private val onMoved: () -> Unit) : ForwardingPlayer(player) {
    override fun seekBack() = move(-(phone.phone.value?.state?.backSeconds ?: 15).toDouble())
    override fun seekForward() = move((phone.phone.value?.state?.forwardSeconds ?: 30).toDouble())
    override fun seekToPrevious() = seekBack()
    override fun seekToNext() = seekForward()
    override fun seekToPreviousMediaItem() = seekBack()
    override fun seekToNextMediaItem() = seekForward()

    private fun move(seconds: Double) {
        val tracks = library.title(keyOf(currentMediaItem?.mediaId) ?: return)?.contents?.tracks ?: return
        val now = WatchTracks.position(tracks, currentMediaItemIndex, currentPosition / 1000.0)
        val (index, start) = WatchTracks.locate(tracks, (now + seconds).coerceIn(0.0, tracks.last().run { start + duration }))
        seekTo(index, (start * 1000).toLong())
        onMoved()
    }
}

/** Was auf der Uhr läuft, für die Oberfläche. */
data class LocalPlayback(val title: WatchTitle, val chapter: String, val isPlaying: Boolean, val rate: Float)

/** Fernbedienung der Oberfläche für den [WatchPlaybackService]. */
class WatchPlayer(private val context: Context, private val scope: CoroutineScope, private val library: WatchLibrary, private val phone: PhoneLink) {
    private var controller: MediaController? = null
    private val prefs = context.getSharedPreferences("player", Context.MODE_PRIVATE)
    private val _playback = MutableStateFlow<LocalPlayback?>(null)
    val playback: StateFlow<LocalPlayback?> = _playback.asStateFlow()

    /** Startet an der letzten Stelle; läuft derselbe Titel gerade auf dem Handy, genau dort weiter. */
    fun play(key: String) {
        scope.launch {
            val now = phone.phone.value
            val remote = now?.state?.nowPlaying?.takeIf { it.isPlaying }
            if (remote != null) {
                phone.send(WatchRequest.Control(WatchControl.Pause))
                if (remote.title.key == key) {
                    val position = remote.positionAfter(SystemClock.elapsedRealtime() - now.receivedAt)
                    library.moveTo(key, position, System.currentTimeMillis())
                }
            }
            val stored = library.title(key)?.takeIf { it.isComplete } ?: return@launch
            val player = connect() ?: return@launch
            if (keyOf(player.currentMediaItem?.mediaId) != key) {
                val title = stored.contents.title
                val items = stored.contents.tracks.map { track ->
                    MediaItem.Builder().setMediaId(mediaId(key, track.index))
                        .setMediaMetadata(MediaMetadata.Builder().setTitle(title.title).setArtist(title.author).build()).build()
                }
                player.setMediaItems(items)
                player.setPlaybackSpeed(remote?.rate ?: prefs.getFloat(RATE, 1f))
                player.prepare()
            }
            if (!player.isPlaying) {
                val (index, seconds) = WatchTracks.locate(stored.contents.tracks, stored.position)
                player.seekTo(index, (seconds * 1000).toLong())
            }
            player.play()
            refresh()
        }
    }

    fun toggle() = with { if (it.isPlaying) it.pause() else it.play() }
    fun back() = with { it.seekBack() }
    fun forward() = with { it.seekForward() }
    fun pause() = with { it.pause() }
    fun nextRate() = with { player ->
        val rate = RATES.firstOrNull { it > player.playbackParameters.speed + 0.01f } ?: RATES.first()
        player.setPlaybackSpeed(rate)
        prefs.edit().putFloat(RATE, rate).apply()
    }

    /** Vor dem Löschen eines Titels. */
    fun stop(key: String) {
        if (_playback.value?.title?.key == key) with { it.stop(); it.clearMediaItems() }
    }

    private fun with(action: (MediaController) -> Unit) {
        val player = controller ?: return
        action(player)
        refresh()
    }

    /** Läuft, solange die App sichtbar ist. */
    suspend fun follow(): Nothing {
        // Nur anbinden, wenn der Dienst schon läuft; sonst bliebe er ohne Grund im Speicher.
        if (phone.playingHere != null) connect()
        while (true) {
            refresh()
            delay(500)
        }
    }

    fun release() {
        controller?.release()
        controller = null
    }

    private suspend fun connect(): MediaController? {
        controller?.takeIf { it.isConnected }?.let { return it }
        val token = SessionToken(context, ComponentName(context, WatchPlaybackService::class.java))
        return runCatching { MediaController.Builder(context, token).buildAsync().await() }.getOrNull().also { controller = it }
    }

    private fun refresh() {
        val player = controller
        val stored = keyOf(player?.currentMediaItem?.mediaId)?.let(library::title)
        _playback.value = if (player == null || stored == null) null else {
            val position = WatchTracks.position(stored.contents.tracks, player.currentMediaItemIndex, player.currentPosition / 1000.0)
            LocalPlayback(stored.contents.title.copy(position = position), WatchTracks.chapter(stored.contents.chapters, position), player.isPlaying, player.playbackParameters.speed)
        }
    }

    private companion object {
        const val RATE = "rate"
        val RATES = listOf(0.8f, 1f, 1.2f, 1.5f, 1.75f, 2f)
    }
}
