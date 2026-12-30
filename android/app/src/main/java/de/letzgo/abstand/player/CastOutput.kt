package de.letzgo.abstand.player

import android.content.Context
import android.net.Uri
import android.util.Log
import androidx.mediarouter.media.MediaRouteSelector
import androidx.mediarouter.media.MediaRouter
import com.google.android.gms.cast.Cast
import com.google.android.gms.cast.CastMediaControlIntent
import com.google.android.gms.cast.MediaInfo
import com.google.android.gms.cast.MediaLoadRequestData
import com.google.android.gms.cast.MediaMetadata
import com.google.android.gms.cast.MediaQueueData
import com.google.android.gms.cast.MediaQueueItem
import com.google.android.gms.cast.MediaSeekOptions
import com.google.android.gms.cast.MediaStatus
import com.google.android.gms.cast.framework.CastContext
import com.google.android.gms.cast.framework.CastOptions
import com.google.android.gms.cast.framework.CastSession
import com.google.android.gms.cast.framework.OptionsProvider
import com.google.android.gms.cast.framework.SessionManagerListener
import com.google.android.gms.cast.framework.SessionProvider
import com.google.android.gms.cast.framework.media.CastMediaOptions
import com.google.android.gms.cast.framework.media.RemoteMediaClient
import com.google.android.gms.common.api.PendingResult
import com.google.android.gms.common.images.WebImage
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.Executors
import kotlin.math.roundToInt

/** Standard-Empfänger von Google: kein eigener Empfänger, keine Registrierung. Benachrichtigung kommt von Media3. */
class CastOptionsProvider : OptionsProvider {
    override fun getCastOptions(context: Context): CastOptions = CastOptions.Builder()
        .setReceiverApplicationId(CastMediaControlIntent.DEFAULT_MEDIA_RECEIVER_APPLICATION_ID)
        .setCastMediaOptions(CastMediaOptions.Builder().setMediaSessionEnabled(false).setNotificationOptions(null).build())
        .setResumeSavedSession(false)
        .setEnableReconnectionService(false)
        .setStopReceiverApplicationWhenEndingSession(true)
        .build()

    override fun getAdditionalSessionProviders(context: Context): List<SessionProvider>? = null
}

/**
 * Chromecast (nur Android; iOS geht einen eigenen Weg): Geräte finden, verbinden, trennen. Verbunden übernimmt das
 * Gerät die Tonausgabe, Bedienung, Fortschritt und Sleep-Timer bleiben beim [PlaybackController].
 * Ohne Google-Play-Dienste bleibt [isAvailable] `false` und die App verhält sich wie bisher.
 */
object CastOutput {
    data class Device(val id: String, val name: String)

    private const val TAG = "AbstandCast"

    private val _isAvailable = MutableStateFlow(false)
    val isAvailable: StateFlow<Boolean> = _isAvailable.asStateFlow()
    private val _devices = MutableStateFlow<List<Device>>(emptyList())
    val devices: StateFlow<List<Device>> = _devices.asStateFlow()
    private val _connectedName = MutableStateFlow<String?>(null)
    val connectedName: StateFlow<String?> = _connectedName.asStateFlow()
    /** Gerät, zu dem gerade verbunden wird. */
    private val _connectingId = MutableStateFlow<String?>(null)
    val connectingId: StateFlow<String?> = _connectingId.asStateFlow()
    private val _connectionFailed = MutableStateFlow(false)
    val connectionFailed: StateFlow<Boolean> = _connectionFailed.asStateFlow()

    private var prepared = false
    private var castContext: CastContext? = null
    private var router: MediaRouter? = null
    private var controller: PlaybackController? = null
    private var player: CastTrackPlayer? = null
    private val selector: MediaRouteSelector by lazy {
        MediaRouteSelector.Builder()
            .addControlCategory(CastMediaControlIntent.categoryForCast(CastMediaControlIntent.DEFAULT_MEDIA_RECEIVER_APPLICATION_ID))
            .build()
    }

    /** Kurzer Verbindungsabriss: lief es davor, spielt das Gerät nach der Rückkehr weiter. */
    private var resumeAfterSuspension = false

    /** Beim ersten Öffnen des Players — nicht beim App-Start: Google-Dienste nur, wenn sie gebraucht werden. */
    fun prepare(context: Context) {
        if (prepared) return
        prepared = true
        val app = context.applicationContext
        runCatching {
            CastContext.getSharedInstance(app, Executors.newSingleThreadExecutor())
                .addOnSuccessListener { attach(app, it) }
                .addOnFailureListener { Log.i(TAG, "Cast unavailable: ${it.message}") }
        }.onFailure { Log.i(TAG, "Cast unavailable: ${it.message}") }
    }

    private fun attach(app: Context, cast: CastContext) {
        castContext = cast
        router = MediaRouter.getInstance(app)
        controller = PlaybackController.shared(app)
        cast.sessionManager.addSessionManagerListener(sessionListener, CastSession::class.java)
        _isAvailable.value = true
        updateDevices()
    }

    private val sessionListener = object : SessionManagerListener<CastSession> {
        override fun onSessionStarting(session: CastSession) { resumeAfterSuspension = false }
        override fun onSessionStarted(session: CastSession, sessionId: String) = connected(session)
        override fun onSessionStartFailed(session: CastSession, error: Int) {
            Log.w(TAG, "session start failed: $error")
            _connectionFailed.value = true
            disconnected()
        }
        override fun onSessionEnding(session: CastSession) = Unit
        override fun onSessionEnded(session: CastSession, error: Int) {
            disconnected()
            resumeAfterSuspension = false
        }
        override fun onSessionResuming(session: CastSession, sessionId: String) = Unit
        override fun onSessionResumed(session: CastSession, wasSuspended: Boolean) = connected(session)
        override fun onSessionResumeFailed(session: CastSession, error: Int) = disconnected()
        override fun onSessionSuspended(session: CastSession, reason: Int) = disconnected()
    }

    private fun connected(session: CastSession) {
        _connectingId.value = null
        _connectionFailed.value = false
        _connectedName.value = session.castDevice?.friendlyName ?: "Chromecast"
        val next = CastTrackPlayer(GoogleCastLink(session))
        val previous = player
        player = next
        controller?.setRemotePlayer(next, forcePlay = resumeAfterSuspension)
        resumeAfterSuspension = false
        previous?.detach()
    }

    private fun disconnected() {
        _connectingId.value = null
        _connectedName.value = null
        val previous = player ?: return
        player = null
        resumeAfterSuspension = controller?.setRemotePlayer(null) == true
        previous.detach()
    }

    // MARK: - Gerätesuche (nur solange die Auswahl offen ist)

    private val routerCallback = object : MediaRouter.Callback() {
        override fun onRouteAdded(router: MediaRouter, route: MediaRouter.RouteInfo) = updateDevices()
        override fun onRouteRemoved(router: MediaRouter, route: MediaRouter.RouteInfo) = updateDevices()
        override fun onRouteChanged(router: MediaRouter, route: MediaRouter.RouteInfo) = updateDevices()
    }

    fun startScan() {
        _connectionFailed.value = false
        router?.addCallback(selector, routerCallback, MediaRouter.CALLBACK_FLAG_REQUEST_DISCOVERY or MediaRouter.CALLBACK_FLAG_PERFORM_ACTIVE_SCAN)
        updateDevices()
    }

    fun stopScan() {
        router?.removeCallback(routerCallback)
    }

    private fun updateDevices() {
        _devices.value = router?.routes.orEmpty()
            .filter { it.isEnabled && !it.isDefaultOrBluetooth && it.matchesSelector(selector) }
            .map { Device(it.id, it.name) }
            .distinctBy { it.id }
            .sortedBy { it.name.lowercase() }
    }

    fun connect(device: Device) {
        val route = router?.routes?.firstOrNull { it.id == device.id } ?: return
        _connectionFailed.value = false
        _connectingId.value = device.id
        route.select()
    }

    fun disconnect() {
        castContext?.sessionManager?.endCurrentSession(true)
    }
}

/** [CastLink] über das Cast-SDK. */
private class GoogleCastLink(private val session: CastSession) : CastLink {
    override var onChange: (() -> Unit)? = null

    private val client: RemoteMediaClient? get() = session.remoteMediaClient

    init {
        client?.registerCallback(object : RemoteMediaClient.Callback() {
            override fun onStatusUpdated() { onChange?.invoke() }
        })
        session.addCastListener(object : Cast.Listener() {
            override fun onVolumeChanged() { onChange?.invoke() }
        })
    }

    override val status: CastLink.Status?
        get() {
            val status = client?.mediaStatus ?: return null
            val phase = when (status.playerState) {
                MediaStatus.PLAYER_STATE_PLAYING -> CastLink.Phase.Playing
                MediaStatus.PLAYER_STATE_PAUSED -> CastLink.Phase.Paused
                MediaStatus.PLAYER_STATE_BUFFERING -> CastLink.Phase.Buffering
                MediaStatus.PLAYER_STATE_LOADING -> CastLink.Phase.Loading
                else -> when {
                    // Zwischen zwei Spuren: Das Gerät lädt schon die nächste.
                    status.loadingItemId != 0 -> CastLink.Phase.Loading
                    status.idleReason == MediaStatus.IDLE_REASON_FINISHED -> CastLink.Phase.Finished
                    status.idleReason == MediaStatus.IDLE_REASON_ERROR -> CastLink.Phase.Failed
                    else -> CastLink.Phase.Idle
                }
            }
            return CastLink.Status(phase, status.mediaInfo?.contentId)
        }

    override val positionMs: Long get() = client?.approximateStreamPosition ?: 0

    override var volumeStep: Int
        get() = ((runCatching { session.volume }.getOrNull() ?: 0.0).coerceIn(0.0, 1.0) * CastQueue.VOLUME_STEPS).roundToInt()
        set(value) {
            runCatching { session.volume = value.coerceIn(0, CastQueue.VOLUME_STEPS) / CastQueue.VOLUME_STEPS.toDouble() }
                .onFailure { Log.w(TAG, "volume: ${it.message}") }
        }

    override fun load(tracks: List<CastLink.Track>, startIndex: Int, positionMs: Long, play: Boolean, speed: Float, done: (Boolean) -> Unit) {
        val items = tracks.map { MediaQueueItem.Builder(mediaInfo(it)).setAutoplay(true).build() }
        val queue = MediaQueueData.Builder()
            .setItems(items)
            .setStartIndex(startIndex)
            .setStartTime(positionMs)
            .setRepeatMode(MediaStatus.REPEAT_MODE_REPEAT_OFF)
            .build()
        val request = MediaLoadRequestData.Builder()
            .setQueueData(queue)
            .setCurrentTime(positionMs)
            .setAutoplay(play)
            .setPlaybackRate(speed.toDouble())
            .build()
        client?.load(request).report("load", done)
    }

    private fun mediaInfo(track: CastLink.Track): MediaInfo {
        val metadata = MediaMetadata(MediaMetadata.MEDIA_TYPE_MUSIC_TRACK).apply {
            track.title?.let { putString(MediaMetadata.KEY_TITLE, it) }
            track.artist?.let { putString(MediaMetadata.KEY_ARTIST, it) }
            track.artworkUrl?.let { addImage(WebImage(Uri.parse(it))) }
        }
        return MediaInfo.Builder(track.url)
            .setStreamType(MediaInfo.STREAM_TYPE_BUFFERED)
            .setContentType(track.mimeType)
            .setMetadata(metadata)
            .apply { if (track.durationMs > 0) setStreamDuration(track.durationMs) }
            .build()
    }

    override fun play(done: (Boolean) -> Unit) = client?.play().report("play", done)
    override fun pause(done: (Boolean) -> Unit) = client?.pause().report("pause", done)
    override fun seek(positionMs: Long, done: (Boolean) -> Unit) =
        client?.seek(MediaSeekOptions.Builder().setPosition(positionMs).build()).report("seek", done)
    override fun setSpeed(speed: Float) { client?.setPlaybackRate(speed.toDouble()) }
    override fun stop() { client?.stop() }

    private fun PendingResult<RemoteMediaClient.MediaChannelResult>?.report(what: String, done: (Boolean) -> Unit) {
        if (this == null) return done(false)
        setResultCallback { result ->
            if (!result.status.isSuccess) Log.w(TAG, "$what failed: ${result.status.statusCode}")
            done(result.status.isSuccess)
        }
    }

    private companion object { const val TAG = "AbstandCast" }
}
