@file:OptIn(UnstableApi::class)

package de.letzgo.abstand.player

import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DeviceInfo
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.common.util.UnstableApi
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture

/** Leitung zum Cast-Gerät ohne Google-Typen — die Umsetzung mit dem Cast-SDK steht in [CastOutput]. */
interface CastLink {
    enum class Phase { Idle, Loading, Buffering, Playing, Paused, Finished, Failed }

    data class Track(
        val url: String,
        val mimeType: String,
        val title: String?,
        val artist: String?,
        val artworkUrl: String?,
        val durationMs: Long,
    )

    /** [url] ist die Spur, die das Gerät gerade meldet. */
    data class Status(val phase: Phase, val url: String?)

    /** `null`, solange das Gerät nichts gemeldet hat. */
    val status: Status?
    val positionMs: Long
    /** Lautstärke des Geräts, 0 bis [CastQueue.VOLUME_STEPS]. */
    var volumeStep: Int
    /** Gerät meldet einen neuen Zustand (Main-Thread). */
    var onChange: (() -> Unit)?

    fun load(tracks: List<Track>, startIndex: Int, positionMs: Long, play: Boolean, speed: Float, done: (Boolean) -> Unit)
    fun play(done: (Boolean) -> Unit)
    fun pause(done: (Boolean) -> Unit)
    fun seek(positionMs: Long, done: (Boolean) -> Unit)
    fun setSpeed(speed: Float)
    fun stop()
}

/** Reine Rechenregeln für [CastTrackPlayer]. */
object CastQueue {
    const val VOLUME_STEPS = 20
    /** Cast-Nachrichten sind auf 64 KB begrenzt: lange Bücher gehen in Abschnitten ans Gerät. */
    const val WINDOW = 40
    const val MIN_SPEED = 0.5f
    const val MAX_SPEED = 2f

    /** Spuren, die ab [index] in einem Rutsch geladen werden. */
    fun window(count: Int, index: Int): IntRange {
        if (count <= 0) return IntRange.EMPTY
        val start = index.coerceIn(0, count - 1)
        return start..minOf(count - 1, start + WINDOW - 1)
    }

    fun speed(rate: Float): Float = rate.coerceIn(MIN_SPEED, MAX_SPEED)

    /** Nach dem Ende von Spur [finished]: nächste zu ladende Spur oder `null` am Ende des Buchs. */
    fun nextIndex(count: Int, finished: Int): Int? = (finished + 1).takeIf { it < count }
}

/**
 * Das Cast-Gerät als gewöhnlicher Media3-Player, damit der [PlaybackController] es wie den ExoPlayer bedient.
 * Geladen wird erst beim Abspielen: Pausiert verbinden oder springen lässt das Gerät still.
 */
class CastTrackPlayer(private val link: CastLink) : SimpleBasePlayer(Looper.getMainLooper()) {
    private val handler = Handler(Looper.getMainLooper())

    private var items: List<MediaItem> = emptyList()
    private var index = 0
    /** Gilt, solange das Gerät nichts Passendes meldet: vor dem Laden, beim Springen, nach dem Ende. */
    private var heldPositionMs = 0L
    private var wantsPlay = false
    private var speed = 1f
    private var prepared = false
    /** Das Gerät hat unsere Spuren angenommen. */
    private var loaded = false
    private var loading = false
    private var ended = false
    private var error: PlaybackException? = null
    /** Überholte Antworten (neuer Titel, neuer Sprung) erkennen. */
    private var generation = 0
    /** Offene Befehle: Bis zur Antwort meldet das Gerät noch den alten Zustand. */
    private var pending = 0
    private var seeking = false

    private val loadTimeout = Runnable { if (loading) fail() }

    init { link.onChange = { adoptStatus() } }

    /** Verbindung getrennt oder ersetzt: keine Rückmeldungen mehr annehmen. */
    fun detach() {
        generation += 1
        link.onChange = null
        handler.removeCallbacks(loadTimeout)
    }

    // MARK: - Zustand

    override fun getState(): State {
        val builder = State.Builder()
            .setAvailableCommands(COMMANDS)
            .setPlayWhenReady(wantsPlay, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            .setPlaybackParameters(PlaybackParameters(speed))
            .setDeviceInfo(REMOTE_DEVICE)
            .setDeviceVolume(link.volumeStep)
            .setPlaybackState(playbackStateNow())
        error?.let { builder.setPlayerError(it) }
        if (items.isNotEmpty()) {
            builder.setPlaylist(
                items.mapIndexed { i, item ->
                    val durationMs = item.mediaMetadata.durationMs ?: 0
                    MediaItemData.Builder("$i|${item.mediaId}")
                        .setMediaItem(item)
                        .setDurationUs(if (durationMs > 0) durationMs * 1000 else C.TIME_UNSET)
                        .setIsSeekable(true)
                        .build()
                },
            )
            builder.setCurrentMediaItemIndex(index)
            builder.setContentPositionMs { positionNow() }
            builder.setContentBufferedPositionMs { positionNow() }
        }
        return builder.build()
    }

    private fun playbackStateNow(): Int = when {
        items.isEmpty() || error != null || !prepared -> Player.STATE_IDLE
        ended -> Player.STATE_ENDED
        loading || seeking -> Player.STATE_BUFFERING
        loaded && link.status?.phase in BUFFERING_PHASES -> Player.STATE_BUFFERING
        else -> Player.STATE_READY
    }

    /** Das Gerät spielt unsere aktuelle Spur — nur dann gilt seine Position. */
    private fun isLive(): Boolean {
        if (!loaded || loading || seeking || ended) return false
        val status = link.status ?: return false
        return status.phase in LIVE_PHASES && status.url == urlAt(index)
    }

    private fun positionNow(): Long {
        if (isLive()) heldPositionMs = link.positionMs.coerceAtLeast(0)
        return heldPositionMs
    }

    private fun urlAt(i: Int): String? = items.getOrNull(i)?.localConfiguration?.uri?.toString()

    private fun adoptStatus() {
        val status = link.status
        if (status == null || !loaded || loading || seeking) return invalidateState()
        val reported = status.url?.let { url -> items.indices.firstOrNull { urlAt(it) == url } }
        if (reported != null && reported != index && status.phase in LIVE_PHASES + CastLink.Phase.Buffering) {
            index = reported
            heldPositionMs = 0
        }
        when (status.phase) {
            CastLink.Phase.Playing -> if (pending == 0) wantsPlay = true
            // Pause auf der Fernbedienung oder in einer anderen App.
            CastLink.Phase.Paused -> if (pending == 0) wantsPlay = false
            CastLink.Phase.Finished -> {
                val next = CastQueue.nextIndex(items.size, reported ?: index)
                if (next != null) {
                    index = next
                    heldPositionMs = 0
                    if (wantsPlay) load() else loaded = false
                } else {
                    index = items.lastIndex.coerceAtLeast(0)
                    heldPositionMs = items.lastOrNull()?.mediaMetadata?.durationMs ?: heldPositionMs
                    loaded = false
                    ended = true
                }
            }
            CastLink.Phase.Failed -> return fail()
            // Von außen beendet oder ersetzt: pausiert stehen bleiben, das nächste Play lädt neu.
            CastLink.Phase.Idle -> if (pending == 0) {
                loaded = false
                wantsPlay = false
            }
            CastLink.Phase.Loading, CastLink.Phase.Buffering -> Unit
        }
        invalidateState()
    }

    private fun load() {
        if (items.isEmpty()) return
        generation += 1
        val current = generation
        loading = true
        loaded = false
        seeking = false
        ended = false
        pending = 0
        handler.removeCallbacks(loadTimeout)
        handler.postDelayed(loadTimeout, LOAD_TIMEOUT_MS)
        val tracks = CastQueue.window(items.size, index).map { track(items[it]) }
        val requestedPlay = wantsPlay
        val requestedSpeed = speed
        link.load(tracks, 0, heldPositionMs, requestedPlay, requestedSpeed) { ok ->
            if (current != generation) return@load
            handler.removeCallbacks(loadTimeout)
            loading = false
            if (!ok) return@load fail()
            loaded = true
            // Während des Ladens geändert: nachreichen.
            if (wantsPlay != requestedPlay) sendPlayPause()
            if (speed != requestedSpeed) link.setSpeed(speed)
            adoptStatus()
        }
    }

    private fun track(item: MediaItem): CastLink.Track {
        val meta = item.mediaMetadata
        return CastLink.Track(
            url = item.localConfiguration?.uri.toString(),
            mimeType = item.localConfiguration?.mimeType ?: "audio/mpeg",
            title = meta.title?.toString(),
            artist = meta.artist?.toString(),
            artworkUrl = meta.artworkUri?.toString(),
            durationMs = meta.durationMs ?: 0,
        )
    }

    private fun fail() {
        positionNow()
        handler.removeCallbacks(loadTimeout)
        generation += 1
        pending = 0
        loading = false
        loaded = false
        seeking = false
        prepared = false
        error = PlaybackException(null, null, PlaybackException.ERROR_CODE_REMOTE_ERROR)
        invalidateState()
    }

    private fun sendPlayPause() {
        val current = generation
        pending += 1
        val done: (Boolean) -> Unit = {
            if (current == generation) {
                pending = (pending - 1).coerceAtLeast(0)
                adoptStatus()
            }
        }
        if (wantsPlay) link.play(done) else link.pause(done)
    }

    // MARK: - Befehle

    private fun done(): ListenableFuture<*> = Futures.immediateVoidFuture()

    override fun handleSetMediaItems(mediaItems: MutableList<MediaItem>, startIndex: Int, startPositionMs: Long): ListenableFuture<*> {
        val wasLoaded = loaded || loading
        generation += 1
        handler.removeCallbacks(loadTimeout)
        items = mediaItems.toList()
        index = if (startIndex == C.INDEX_UNSET) 0 else startIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0))
        heldPositionMs = if (startPositionMs == C.TIME_UNSET) 0 else startPositionMs.coerceAtLeast(0)
        loaded = false
        loading = false
        seeking = false
        ended = false
        prepared = false
        error = null
        pending = 0
        if (wasLoaded) link.stop()
        return done()
    }

    override fun handleRemoveMediaItems(fromIndex: Int, toIndex: Int): ListenableFuture<*> =
        handleSetMediaItems(mutableListOf(), C.INDEX_UNSET, C.TIME_UNSET)

    override fun handlePrepare(): ListenableFuture<*> {
        error = null
        prepared = items.isNotEmpty()
        if (prepared && wantsPlay && !loaded && !loading) load()
        return done()
    }

    override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
        wantsPlay = playWhenReady
        when {
            !prepared || loading -> Unit
            loaded -> sendPlayPause()
            playWhenReady && !ended -> load()
        }
        return done()
    }

    override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
        val target = if (mediaItemIndex == C.INDEX_UNSET) index else mediaItemIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0))
        val position = if (positionMs == C.TIME_UNSET) 0 else positionMs.coerceAtLeast(0)
        val sameTrack = target == index && isLiveOrSeeking()
        index = target
        heldPositionMs = position
        ended = false
        when {
            sameTrack -> {
                val current = ++generation
                pending = 0
                seeking = true
                link.seek(position) { ok ->
                    if (current != generation) return@seek
                    seeking = false
                    if (ok) adoptStatus() else fail()
                }
            }
            // Andere Spur: neu laden, sobald (wieder) gespielt wird.
            wantsPlay && prepared -> load()
            loaded || loading -> {
                generation += 1
                handler.removeCallbacks(loadTimeout)
                loaded = false
                loading = false
                seeking = false
                link.stop()
            }
        }
        return done()
    }

    private fun isLiveOrSeeking(): Boolean = isLive() || (seeking && loaded)

    override fun handleSetPlaybackParameters(playbackParameters: PlaybackParameters): ListenableFuture<*> {
        speed = CastQueue.speed(playbackParameters.speed)
        if (loaded && !loading) link.setSpeed(speed)
        return done()
    }

    override fun handleStop(): ListenableFuture<*> {
        positionNow()
        val wasLoaded = loaded || loading
        generation += 1
        handler.removeCallbacks(loadTimeout)
        loaded = false
        loading = false
        seeking = false
        prepared = false
        pending = 0
        if (wasLoaded) link.stop()
        return done()
    }

    override fun handleSetDeviceVolume(deviceVolume: Int, flags: Int): ListenableFuture<*> {
        link.volumeStep = deviceVolume
        return done()
    }

    override fun handleIncreaseDeviceVolume(flags: Int): ListenableFuture<*> = handleSetDeviceVolume(link.volumeStep + 1, flags)
    override fun handleDecreaseDeviceVolume(flags: Int): ListenableFuture<*> = handleSetDeviceVolume(link.volumeStep - 1, flags)

    private companion object {
        const val LOAD_TIMEOUT_MS = 20_000L
        val LIVE_PHASES = setOf(CastLink.Phase.Playing, CastLink.Phase.Paused, CastLink.Phase.Buffering)
        val BUFFERING_PHASES = setOf(CastLink.Phase.Loading, CastLink.Phase.Buffering)
        val REMOTE_DEVICE: DeviceInfo =
            DeviceInfo.Builder(DeviceInfo.PLAYBACK_TYPE_REMOTE).setMinVolume(0).setMaxVolume(CastQueue.VOLUME_STEPS).build()
        val COMMANDS: Player.Commands = Player.Commands.Builder().addAll(
            Player.COMMAND_PLAY_PAUSE, Player.COMMAND_PREPARE, Player.COMMAND_STOP,
            Player.COMMAND_SET_MEDIA_ITEM, Player.COMMAND_CHANGE_MEDIA_ITEMS,
            Player.COMMAND_SEEK_TO_MEDIA_ITEM, Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM, Player.COMMAND_SEEK_TO_DEFAULT_POSITION,
            Player.COMMAND_SET_SPEED_AND_PITCH,
            Player.COMMAND_GET_CURRENT_MEDIA_ITEM, Player.COMMAND_GET_TIMELINE, Player.COMMAND_GET_METADATA,
            Player.COMMAND_GET_DEVICE_VOLUME, Player.COMMAND_SET_DEVICE_VOLUME_WITH_FLAGS, Player.COMMAND_ADJUST_DEVICE_VOLUME_WITH_FLAGS,
        ).build()
    }
}
