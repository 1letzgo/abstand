@file:OptIn(UnstableApi::class)

package de.letzgo.abstand.player

import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.ResolvingDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import de.letzgo.abstand.BuildConfig
import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsApiError
import de.letzgo.abstand.data.AbsAudioTrack
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsChapter
import de.letzgo.abstand.data.AbsDownloadManifest
import de.letzgo.abstand.data.AbsPlaySession
import de.letzgo.abstand.data.CoverImageTier
import de.letzgo.abstand.data.Net
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.data.ServerRoute
import de.letzgo.abstand.data.swiftTrim
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.logic.ListeningPositionRule
import de.letzgo.abstand.model.AppSettings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.IOException
import java.io.InterruptedIOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketException
import java.net.UnknownHostException
import java.util.UUID
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/** iOS: `ABSPlaybackError.noTracks`. */
class PlaybackNoTracksException : Exception(tr("No playable audio tracks."))

/**
 * iOS: `PlaybackController` — ExoPlayer-Wiedergabe für Hörbücher und Podcast-Folgen, per Play-Session
 * (`/api/items/:id/play[/:episodeId]`) gestreamt oder lokal aus einem `download.json`-Manifest.
 * Tick → Hörzeit-Akkumulation → `syncPlaySession` (alle 20 s, bei Pause/Abriss sofort), Sleep-Timer,
 * Kapitel, Geschwindigkeit, Skip-Intervalle, EQ.
 *
 * Unterschiede zur iOS-Mechanik (gleiches Verhalten nach außen):
 * - Alle Spuren liegen als ExoPlayer-Playlist vor (lückenloser Trackwechsel durch ExoPlayer statt
 *   `advanceToNextTrack` + Background-Task). Die globale Zeitachse ([TrackTimeline]) ist dieselbe;
 *   nach außen (Benachrichtigung, Sperrbildschirm, Android Auto) zeigt [BookTimelinePlayer] das Buch
 *   als **ein** Medium mit Gesamtdauer — wie `MPNowPlayingInfo` auf iOS.
 * - `AudioSessionController` entfällt: Audio-Fokus und „Becoming noisy“ übernimmt ExoPlayer
 *   (`handleAudioFocus = true`, `setHandleAudioBecomingNoisy`). Fokusverlust/Kopfhörer ziehen
 *   laufen über [syncPlayingStateFromEngine] wie die iOS-Interruptions.
 * - Statt `recoverStaleRemotePlaybackIfNeeded`-Kickstart nach `play()` reagiert der Controller auf
 *   ExoPlayer-Fehler: Stream neu binden bzw. Play-Session neu anlegen.
 *
 * Läuft ausschließlich auf dem Main-Thread (ExoPlayer-Looper); `suspend`-Einstiege wechseln selbst dorthin.
 * Zustand als `StateFlow` mit iOS-Namen, damit Mini-Player / Now Playing 1:1 portiert werden können.
 */
class PlaybackController private constructor(private val appContext: Context) {

    // MARK: - Öffentlicher Zustand (iOS `@Published`)

    private val _activeBook = MutableStateFlow<AbsBook?>(null)
    val activeBook: StateFlow<AbsBook?> = _activeBook.asStateFlow()

    /** Gesetzte Podcast-Folge (`play/.../episodeId`); bei Hörbüchern `null`. */
    private val _activePlaybackEpisodeId = MutableStateFlow<String?>(null)
    val activePlaybackEpisodeId: StateFlow<String?> = _activePlaybackEpisodeId.asStateFlow()

    private val _isPlaying = MutableStateFlow(false)
    val isPlaying: StateFlow<Boolean> = _isPlaying.asStateFlow()

    /** Laufende globale Position in Sekunden — aktualisiert je Tick (~0,35 s), Seek und Laden. */
    private val _globalPosition = MutableStateFlow(0.0)
    val globalPosition: StateFlow<Double> = _globalPosition.asStateFlow()

    private val _totalDuration = MutableStateFlow(0.0)
    val totalDuration: StateFlow<Double> = _totalDuration.asStateFlow()

    private val _isBuffering = MutableStateFlow(false)
    val isBuffering: StateFlow<Boolean> = _isBuffering.asStateFlow()

    /** Letzter Wiedergabefehler (Laden/Stream), `null` sobald wieder abgespielt wird. */
    private val _playbackError = MutableStateFlow<String?>(null)
    val playbackError: StateFlow<String?> = _playbackError.asStateFlow()

    private val sleepTimer = SleepTimer()
    private val sleepNight = SleepNightAutomation()
    private val shakeMonitor by lazy { ShakeMonitor(appContext) { handleSleepTimerShake() } }
    private var shakeStopJob: Job? = null
    /** Ende des Minuten-Timers in ms seit 1970 (nur während der Wiedergabe). */
    val sleepEndDate: StateFlow<Long?> = sleepTimer.sleepEndDate
    val sleepTimerMode: StateFlow<SleepTimerMode> = sleepTimer.sleepTimerMode

    /** Leere Mini-Player-Leiste („Nothing playing“) ohne aktives Medium. */
    private val _showMiniPlayerPlaceholder = MutableStateFlow(false)
    val showMiniPlayerPlaceholder: StateFlow<Boolean> = _showMiniPlayerPlaceholder.asStateFlow()

    private val _chapterCount = MutableStateFlow(0)
    val chapterCount: StateFlow<Int> = _chapterCount.asStateFlow()

    /** 1-basierter Index des aktuellen Kapitels, `0` wenn keine Kapitel. */
    private val _currentChapterOrdinal = MutableStateFlow(0)
    val currentChapterOrdinal: StateFlow<Int> = _currentChapterOrdinal.asStateFlow()

    private val _currentChapterTitle = MutableStateFlow("")
    val currentChapterTitle: StateFlow<String> = _currentChapterTitle.asStateFlow()

    private val _playbackRate = MutableStateFlow(PlaybackRates.fromSaved(Prefs.double(PLAYBACK_RATE_KEY, 0.0)))
    val playbackRate: StateFlow<Float> = _playbackRate.asStateFlow()

    private val _eqPreset = MutableStateFlow(AudioEQPreset.loadSaved())
    val eqPreset: StateFlow<AudioEQPreset> = _eqPreset.asStateFlow()

    /** Bänder von [AudioEQPreset.custom]; bleiben beim Wechsel auf eine Vorlage erhalten. */
    private val _eqCustomGains = MutableStateFlow(AudioEQBands.loadSaved())
    val eqCustomGains: StateFlow<List<Double>> = _eqCustomGains.asStateFlow()

    private val activeEQFilters: List<AudioEQBiquadFilter>
        get() = if (_eqPreset.value == AudioEQPreset.custom) AudioEQBands.filters(_eqCustomGains.value) else _eqPreset.value.filters

    private val _skipBackwardSeconds = MutableStateFlow(loadSkipSeconds(SKIP_BACKWARD_KEY, PlaybackSkipDefaults.backwardSeconds))
    val skipBackwardSeconds: StateFlow<Int> = _skipBackwardSeconds.asStateFlow()

    private val _skipForwardSeconds = MutableStateFlow(loadSkipSeconds(SKIP_FORWARD_KEY, PlaybackSkipDefaults.forwardSeconds))
    val skipForwardSeconds: StateFlow<Int> = _skipForwardSeconds.asStateFlow()

    // MARK: - Callbacks (iOS: von AppModel gesetzt — hier über PlaybackHostBridge)

    /** Neues Medium fertig geladen (lokale Wiedergabe, z. B. für Transkript-Vorproduktion). */
    var onActiveMediaPrepared: (() -> Unit)? = null
    /** Jeder Player-Tick (Smart-Download, periodisches lokales Sichern). */
    var onPlaybackTick: (() -> Unit)? = null
    /** Letzter Track eines Hörbuchs zu Ende (keine Podcast-Folge). */
    var onAudiobookPlaybackCompleted: (() -> Unit)? = null
    /** Letzter Track einer Podcast-Folge zu Ende. */
    var onPodcastEpisodePlaybackCompleted: (() -> Unit)? = null
    /**
     * iOS: `LocalPlaybackSyncSnapshot` — Stand eines lokalen Syncs ohne Play-Session; Titel und Werte explizit,
     * damit der Empfänger nicht vom Player-Zustand abhängt (beim Abriss ist `activeBook` danach schon `null`).
     */
    data class LocalPlaybackSyncSnapshot(
        val libraryItemId: String,
        val episodeId: String?,
        val timeListened: Int,
        val position: Double,
        val duration: Double,
        val title: String? = null,
        val author: String? = null,
        /** Speicherort der Hörzeit für den Account, in dem der Titel geladen wurde. */
        val storageKey: String? = null,
    )

    /** Speicherort der Hörzeit im gerade aktiven Account ([OfflineListeningStore]). */
    var listeningStorageKey: (() -> String)? = null
    private var activeListeningStorageKey: String? = null

    /** iOS: `onUndeliveredListening` — gehörte Zeit, die der Server über die Play-Session nicht angenommen hat. */
    var onUndeliveredListening: ((LocalPlaybackSyncSnapshot) -> Unit)? = null

    /** iOS: `onServerRequestFailed` — keine Antwort auf eine Anfrage des Players. */
    var onServerRequestFailed: (() -> Unit)? = null

    /** iOS: `resolveStartPosition` — (Titel, Folge, Stand auf dem Gerät, Stand der Play-Session) → Startposition. */
    var resolveStartPosition: (suspend (String, String?, Double, Double) -> Double)? = null

    /** iOS: `newerServerPosition` — (Titel, Folge, Stelle, pausiert seit, zuletzt gemeldete Stelle) → Sprungziel oder `null`. */
    var newerServerPosition: (suspend (String, String?, Double, Long, Double?) -> Double?)? = null

    /** Beginn der Pause bzw. Zeitpunkt des Ladens; `null`, sobald wieder gespielt wird. */
    private var pausedSince: Long? = null
    /** Stelle, die der Server zuletzt von hier bekommen hat. */
    private var lastSentPosition: Double? = null
    /** Warten auf Daten ist keine Hörzeit. */
    private var isListenClockStalled = false

    private fun accumulateListenTime() = listenTime.accumulate(_isPlaying.value && !isListenClockStalled)

    private fun listeningSnapshot(seconds: Int): LocalPlaybackSyncSnapshot? {
        val book = _activeBook.value ?: return null
        return LocalPlaybackSyncSnapshot(
            libraryItemId = book.id,
            episodeId = _activePlaybackEpisodeId.value,
            timeListened = max(0, seconds),
            position = _globalPosition.value,
            duration = _totalDuration.value,
            title = book.displayTitle,
            author = book.displayAuthors,
            storageKey = activeListeningStorageKey,
        )
    }

    /** Restliche Hörzeit senden und die Play-Session schließen; ohne Antwort bleibt die Zeit gespeichert. */
    private fun settlePlaySession(sid: String, client: AbsApiClient) {
        accumulateListenTime()
        val snapshot = listeningSnapshot(listenTime.takeWholeSeconds())
        val undelivered = onUndeliveredListening
        detachedScope.launch {
            if (snapshot != null && snapshot.timeListened > 0) {
                try {
                    client.syncPlaySession(sid, snapshot.timeListened, snapshot.position)
                } catch (e: Exception) {
                    undelivered?.invoke(snapshot)
                    return@launch
                }
            }
            runCatching { client.closePlaySession(sid) }
        }
    }

    /**
     * Lokale Download-Wiedergabe ohne Play-Session: PATCH / Offline-Hörzeit. Läuft auf dem Main-Thread und beim
     * Abriss ungedispatcht bis zum ersten echten Suspend.
     */
    var onLocalPlaybackWithoutSessionSync: (suspend (LocalPlaybackSyncSnapshot) -> Unit)? = null

    // MARK: - Interner Zustand

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    /** iOS: unstrukturierte `Task`s für Close/Sync nach dem Abriss — überleben den Abriss. */
    private val detachedScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** Aktive Ausgabe: der ExoPlayer oder, solange ein Cast-Gerät verbunden ist, [remote]. */
    private var exo: Player? = null
    private var local: ExoPlayer? = null
    private var remote: Player? = null
    private val _isCasting = MutableStateFlow(false)
    val isCasting: StateFlow<Boolean> = _isCasting.asStateFlow()
    /** Zählt Wechsel der Ausgabe — der Dienst tauscht dann den Player der Session. */
    private val _outputChanges = MutableStateFlow(0)
    val outputChanges: StateFlow<Int> = _outputChanges.asStateFlow()
    /** Dateitypen je Spur aus der letzten Play-Session — ein Download-Manifest kennt sie nicht. */
    private var trackMimeTypes: Map<Int, String> = emptyMap()
    private val eqProcessor = BiquadEqAudioProcessor(activeEQFilters)
    private val volumeLeveler = VolumeLevelerAudioProcessor().also { leveler ->
        scope.launch { AppSettings.evenOutVolume.flow.collect { leveler.enabled = it } }
    }
    private var sessionController: com.google.common.util.concurrent.ListenableFuture<MediaController>? = null

    private var playSessionId: String? = null
    private var apiClient: AbsApiClient? = null

    private var timeline = TrackTimeline.EMPTY
    private var chapters = ChapterTimeline.EMPTY
    private val listenTime = ListenTimeAccumulator()

    /** Zählt `playBook`-Aufrufe — ein überholter Aufruf verwirft seine Ergebnisse. */
    private var loadGeneration = 0
    private var syncJob: Job? = null
    private var tickJob: Job? = null
    private var sleepWakeJob: Job? = null

    private val _localFolder = MutableStateFlow<File?>(null)
    /** Download-Ordner, aus dem gespielt wird; `null` beim Streamen. Wechselt auch mitten im Titel. */
    val localFolder: StateFlow<File?> = _localFolder.asStateFlow()
    private var localRoot: File? by _localFolder::value
    /** Lässt den laufenden Stream aus den geladenen Dateien weiterlesen. */
    private val downloadHandover = DownloadHandover()
    /** MP3-Stream übernommen: Seine Zeiten sind nur geschätzt, die nächste Pause bindet die Dateien genau. */
    private var needsPreciseReload = false
    /** Der Player hat noch die Stream-Adressen, liest aber schon aus den Dateien. */
    private var readsHandedOverStream = false
    /** Nach Laden: sofort abspielen oder nur positionieren (Launch-Restore). */
    private var shouldAutoPlayAfterLoad = true
    /**
     * iOS: `playIntentGeneration` — zählt `pause()` hoch; ein vor der Pause begonnenes Play (Resume, Recovery)
     * startet die Wiedergabe danach nicht mehr (sonst überstimmt es die Pause des Nutzers bzw. des Sleep-Timers).
     */
    private var playIntentGeneration = 0
    /** iOS: `sessionRecoveryTask` — Single-Flight der Session-Recovery. */
    private var sessionRecovery: kotlinx.coroutines.Deferred<Boolean>? = null
    /** Wie Absorb `_playFromLocal`: Session starten wenn online (nicht im Offline-Home-Modus). */
    private var attemptServerPlaySessionForLocal = true
    /** Automatische Stream-Wiederherstellungen seit dem letzten `STATE_READY` (Fehlerschleifen begrenzen). */
    private var errorRecoveryAttempts = 0
    /** Wiedergabe, die nur am fehlenden Netz scheiterte, samt Play-Absicht zu diesem Zeitpunkt. */
    private data class NetworkLoss(val playIntent: Int, val atMs: Long, val retries: Int = 0)
    private var networkLoss: NetworkLoss? = null
    /** Abbruch, nach dem gerade von selbst weitergespielt wird. */
    private var resumedLoss: NetworkLoss? = null
    private var seekGeneration = 0

    private var sessionPlayerOrNull: BookTimelinePlayer? = null

    /** Für die Session (Benachrichtigung, Sperrbildschirm, Android Auto) — erzeugt den ExoPlayer bei Bedarf. */
    val sessionPlayer: BookTimelinePlayer
        get() = sessionPlayerOrNull ?: BookTimelinePlayer(ensurePlayer(), this).also { sessionPlayerOrNull = it }

    init {
        // iOS: `$sleepEndDate`-Sink → Wanduhr-Wake neu planen.
        scope.launch {
            sleepTimer.sleepEndDate.collect { end -> rescheduleSleepWake(end) }
        }
    }

    // MARK: - Abgeleitete Werte

    /** `true`, solange ein Audiobookshelf-Stream mit Session-Sync aktiv ist. */
    val isRemotePlaySessionActive: Boolean get() = playSessionId != null

    /** `true`, wenn die Wiedergabe aus einem lokalen Download-Ordner läuft. */
    val isPlaybackFromOfflineDownload: Boolean get() = localRoot != null

    /** Wie `playBook`: alle Tracks lokal — sonst Stream trotz Download-Ordner. */
    val isUsingLocalTrackFiles: Boolean
        get() {
            val root = localRoot ?: return false
            val book = _activeBook.value ?: return false
            return allTracksPresent(root, book)
        }

    /** Ein Cast-Gerät kommt an die Dateien auf dem Handy nicht heran und streamt immer vom Server. */
    private val playsLocalFiles: Boolean get() = remote == null && isUsingLocalTrackFiles

    /** Transkription (iOS: `tracks`/`trackStarts`/`localRoot`) — Logik in `transcript/PlaybackTranscriptionSupport.kt`. */
    internal val transcriptionTimeline: TrackTimeline get() = timeline
    internal val transcriptionLocalRoot: File? get() = localRoot

    /** Floating-Bar Play/Pause: Player wirklich bereit (nicht nur `playBook` zurückgekehrt). */
    val isPlaybackControlsReady: Boolean
        get() {
            if (_activeBook.value == null) return true
            val p = exo ?: return false
            if (p.mediaItemCount == 0) return false
            if (p.playbackState == Player.STATE_IDLE || p.playbackState == Player.STATE_BUFFERING) return false
            return !_isBuffering.value
        }

    /** Countdown für die UI in Sekunden — bei Pause konstant; Kapitel-Timer → `null`. */
    fun sleepTimerDisplaySeconds(): Double? {
        if (sleepTimer.sleepTimerMode.value == SleepTimerMode.Off) return null
        // Kapitel-Timer: Echtzeit bis zum Ende des Ziel-Kapitels (Medienzeit ÷ Tempo).
        val target = sleepTimer.chapterTarget
        if (target != null && target < chapters.count) {
            val mediaRemaining = chapters.chapterEndTime(target, _totalDuration.value) - playbackGlobalPosition()
            return maxOf(0.0, mediaRemaining / maxOf(0.1, _playbackRate.value.toDouble()))
        }
        return sleepTimer.displaySeconds()
    }

    val isSleepTimerActive: Boolean get() = sleepTimer.isActive

    val canSkipToPreviousChapter: Boolean get() = chapters.canSkipToPreviousChapter(_globalPosition.value)
    val canSkipToNextChapter: Boolean get() = chapters.canSkipToNextChapter(_globalPosition.value)

    /** Kapitel 1…n (nach `start` sortiert). */
    val sortedChapters: List<AbsChapter> get() = chapters.sortedChapters

    /** Relative Kapitelgrenzen (0…1) für Markierungen im Fortschrittsbalken. */
    val chapterMarkerFractions: List<Double> get() = chapters.chapterMarkerFractions(_totalDuration.value)

    // MARK: - Mini-Player

    fun setMiniPlayerPlaceholder(show: Boolean) {
        _showMiniPlayerPlaceholder.value = show
    }

    // MARK: - Sleep-Timer (iOS: PlaybackController + AppModel.applySleepTimer)

    fun clearSleepTimer() {
        sleepTimer.clear()
        applySleepTimerFadeVolume()
    }

    /** AppModel setzt den Modus vor `applySleepTimerRemaining`. */
    fun setSleepTimerMode(mode: SleepTimerMode) = sleepTimer.setMode(mode)

    fun applySleepTimerRemaining(seconds: Double) {
        sleepTimer.applyRemaining(seconds, _isPlaying.value)
    }

    fun applySleepTimerChapterTarget(targetIndex: Int) {
        sleepTimer.applyChapterTarget(targetIndex)
    }

    /** iOS: `AppModel.applySleepTimer(seconds:)`. */
    fun applySleepTimer(seconds: Double?) {
        if (seconds != null && seconds > 0) {
            applySleepTimerRemaining(seconds)
        } else {
            clearSleepTimer()
            sleepTimer.setMode(SleepTimerMode.Off)
        }
    }

    /** iOS: `AppModel.applySleepTimer(minutes:)` — erneutes Wählen startet den Countdown neu. */
    fun applySleepTimer(minutes: Int) {
        if (minutes <= 0) {
            sleepNight.userTurnedOff(AppSettings.sleepNightWindow)
            applySleepTimer(seconds = null)
        } else {
            sleepNight.userStartedTimer()
            sleepTimer.setMode(SleepTimerMode.Minutes(minutes))
            applySleepTimer(seconds = minutes * 60.0)
        }
        updateShakeMonitor()
    }

    /** iOS: `startNightSleepTimerIfNeeded` — Wiedergabe beginnt im Nachtfenster ohne laufenden Timer. */
    private fun startNightSleepTimerIfNeeded() {
        if (sleepTimer.sleepTimerMode.value != SleepTimerMode.Off) return
        val minutes = sleepNight.durationToStart(
            AppSettings.sleepNightAuto.value, AppSettings.sleepNightWindow, AppSettings.sleepNightDuration.value,
        ) ?: return
        sleepTimer.setMode(SleepTimerMode.Minutes(minutes))
        sleepTimer.applyRemaining(minutes * 60.0, isPlaying = true)
    }

    /** Sensor nur im wirksamen Fenster an; nach dem Ablauf schaltet ein eigener Job ihn wieder ab. */
    private fun updateShakeMonitor() {
        val wanted = AppSettings.sleepShakeExtend.value && sleepTimer.acceptsShake()
        shakeMonitor.setActive(wanted)
        shakeStopJob?.cancel()
        shakeStopJob = if (!wanted) null else scope.launch {
            delay(5_000L)
            updateShakeMonitor()
        }
    }

    /** iOS: `handleSleepTimerShake` — Dauer neu setzen bzw. kurz nach dem Ablauf weiterspielen. */
    private fun handleSleepTimerShake() {
        if (!sleepTimer.acceptsShake()) return
        val mode = sleepTimer.sleepTimerMode.value
        if (mode is SleepTimerMode.Minutes) applySleepTimer(mode.minutes) else play()
        applySleepTimerFadeVolume()
        updateShakeMonitor()
    }

    /** „+5 min“ in Benachrichtigung und Auto: laufenden Minuten-Timer verlängern (Kapitel-Timer: ohne Wirkung). */
    fun extendSleepTimer(minutes: Int) {
        if (sleepTimer.extend(minutes, _isPlaying.value)) applySleepTimerFadeVolume()
    }

    /** iOS: `AppModel.applySleepTimer(chapters:)` — `false`, wenn kein Ziel-Kapitel existiert. */
    fun applySleepTimerChapters(count: Int): Boolean {
        if (count < 1) return false
        val target = chapterTargetIndex(count) ?: return false
        sleepTimer.setMode(SleepTimerMode.Chapters(count))
        applySleepTimerChapterTarget(target)
        return isSleepTimerActive
    }

    /** iOS: `sleepTimerSnapshot()` — vor einem Player-Neuaufbau (Umschalten auf den Download) sichern. */
    fun sleepTimerSnapshot(): SleepTimer.Snapshot? = sleepTimer.snapshot()

    /** iOS: `restoreSleepTimer(_:)` — nach `playBook` wieder anwenden (`tearDownPlayer` hat ihn gelöscht). */
    fun restoreSleepTimer(snapshot: SleepTimer.Snapshot) {
        sleepTimer.restore(snapshot, _isPlaying.value)
        applySleepTimerFadeVolume()
    }

    /** Auswahl „Ende von n Kapiteln“ fürs Sleep-Menü. */
    /** Wanduhr-basiert: funktioniert auch bei pausiertem Player. */
    private fun rescheduleSleepWake(end: Long?) {
        sleepWakeJob?.cancel()
        sleepWakeJob = null
        if (end == null) return
        val delayMs = end - System.currentTimeMillis()
        if (delayMs <= 0) {
            sleepTimer.markExpired()
            pause()
            updateShakeMonitor()
            return
        }
        sleepWakeJob = scope.launch {
            delay(max(1L, delayMs))
            if (sleepTimer.sleepEndDate.value != end) return@launch
            sleepTimer.markExpired()
            pause()
            updateShakeMonitor()
        }
    }

    private fun applySleepTimerFadeVolume() {
        val p = exo ?: return
        val target = SleepTimer.fadeVolume(sleepTimerSecondsUntilStop())
        if (abs(p.volume - target) > 0.001f) p.volume = target
    }

    private fun sleepTimerSecondsUntilStop(): Double? {
        val target = sleepTimer.chapterTarget
        val chapterEnd = if (target != null && target < chapters.count) chapters.chapterEndTime(target, _totalDuration.value) else null
        return sleepTimer.secondsUntilStop(_isPlaying.value, chapterEnd, playbackGlobalPosition(), _playbackRate.value)
    }

    // MARK: - App-Lebenszyklus

    /** iOS: `handleReturnToForeground` — UI an Engine angleichen, Sleep-Timer nachziehen. */
    fun handleReturnToForeground() {
        refreshPlaybackStateFromEngine()
        if (sleepTimer.reconcileAfterBackground(_isPlaying.value)) pause()
    }

    /** iOS: `refreshPlaybackStateFromEngine`. */
    fun refreshPlaybackStateFromEngine() {
        val p = exo
        if (p == null || p.mediaItemCount == 0) {
            if (_isPlaying.value) _isPlaying.value = false
            return
        }
        syncPlayingStateFromEngine()
    }

    // MARK: - Skip-Intervalle

    fun setSkipBackwardSeconds(value: Int) {
        val clamped = PlaybackSkipDefaults.clamped(value, PlaybackSkipDefaults.backwardSeconds)
        if (clamped == _skipBackwardSeconds.value) return
        _skipBackwardSeconds.value = clamped
        Prefs.setInt(SKIP_BACKWARD_KEY, clamped)
        sessionPlayerOrNull?.notifySeekIncrementsChanged()
    }

    fun setSkipForwardSeconds(value: Int) {
        val clamped = PlaybackSkipDefaults.clamped(value, PlaybackSkipDefaults.forwardSeconds)
        if (clamped == _skipForwardSeconds.value) return
        _skipForwardSeconds.value = clamped
        Prefs.setInt(SKIP_FORWARD_KEY, clamped)
        sessionPlayerOrNull?.notifySeekIncrementsChanged()
    }

    // MARK: - Session-Wiederverwendung für Downloads

    /** Gleiche Remote-Session für parallele Downloads — vermeidet ein zweites `POST …/play`. */
    fun playSessionIdForReuseWhenDownloadingSameItem(libraryItemId: String, episodeId: String?): String? {
        val sid = playSessionId?.swiftTrim()?.ifEmpty { null } ?: return null
        val book = _activeBook.value ?: return null
        if (book.id != libraryItemId) return null
        val playingEp = _activePlaybackEpisodeId.value?.swiftTrim() ?: ""
        val wantEp = episodeId?.swiftTrim() ?: ""
        if (playingEp != wantEp) return null
        return sid
    }

    /** Tracks der aktiven Remote-Session — für parallele Downloads ohne zweites `POST …/play`. */
    fun audioTracksForActiveSessionReuse(): List<AbsAudioTrack> =
        if (isRemotePlaySessionActive && !timeline.isEmpty) timeline.tracks else emptyList()

    // MARK: - Übergang zum nächsten Titel

    private val _isHandingOver = MutableStateFlow(false)

    /**
     * Zwischen dem Ende eines Playlist-Titels und dem Start des nächsten: Der Dienst bleibt so lange im
     * Vordergrund ([AbstandPlaybackService]) — aus dem Hintergrund dürfte er sonst nicht wieder starten.
     */
    val isHandingOver: StateFlow<Boolean> = _isHandingOver.asStateFlow()

    /** Hält den Prozessor wach: ExoPlayer gibt seine eigene Sperre am Titelende frei. */
    private val handoverWakeLock by lazy {
        appContext.getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "abstand:next-title")
            ?.apply { setReferenceCounted(false) }
    }

    fun beginTitleHandover() {
        _isHandingOver.value = true
        runCatching { handoverWakeLock?.acquire(HANDOVER_WAKE_MILLIS) }
    }

    fun endTitleHandover() {
        _isHandingOver.value = false
        runCatching { handoverWakeLock?.takeIf { it.isHeld }?.release() }
    }

    // MARK: - Laden / Abriss

    fun tearDownPlayer() {
        // Laufende `playBook`-Aufrufe nach Schließen/Logout nicht mehr anwenden.
        loadGeneration += 1
        clearSleepTimer()
        _showMiniPlayerPlaceholder.value = false
        syncJob?.cancel(); syncJob = null
        tickJob?.cancel(); tickJob = null
        // Eine Recovery des alten Titels läuft generation-geschützt aus; der neue Titel startet bei Bedarf eine eigene.
        sessionRecovery = null
        val sid = playSessionId
        val client = apiClient
        val book = _activeBook.value
        val localCallback = onLocalPlaybackWithoutSessionSync
        if (sid == null && localRoot != null && book != null && localCallback != null) {
            // Lokale Wiedergabe ohne Session: Rest-Hörzeit + Position über den lokalen Pfad sichern
            // (iOS: `flushSync(force: true)` per `Task.immediate`). Der Snapshot hält Titel und Werte fest,
            // der Abriss unten löscht sie.
            accumulateListenTime()
            listeningSnapshot(listenTime.takeWholeSeconds())?.let { snapshot ->
                scope.launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) { localCallback(snapshot) }
            }
        }
        if (sid != null && client != null) settlePlaySession(sid, client) else keepListenTimeWithoutSession()
        activeListeningStorageKey = null
        pausedSince = null
        lastSentPosition = null
        playSessionId = null
        apiClient = null
        _activeBook.value = null
        _activePlaybackEpisodeId.value = null
        exo?.let { p ->
            p.playWhenReady = false
            p.stop()
            p.clearMediaItems()
            p.volume = 1f
        }
        timeline = TrackTimeline.EMPTY
        chapters = ChapterTimeline.EMPTY
        _chapterCount.value = 0
        _currentChapterOrdinal.value = 0
        _currentChapterTitle.value = ""
        listenTime.reset()
        isListenClockStalled = false
        _isPlaying.value = false
        _globalPosition.value = 0.0
        _totalDuration.value = 0.0
        _isBuffering.value = false
        _playbackError.value = null
        localRoot = null
        endDownloadHandover()
        sessionPlayerOrNull?.notifyLogicalItemChanged()
    }

    /**
     * iOS: `playBook(client:book:resumeAt:localDownloadRoot:episodeId:…)`.
     * @param preferClientResumePosition Neustart nach „Fertig“ / expliziter Sprung: Client-Position statt
     *   `max(Server, Client)`.
     * @throws PlaybackNoTracksException ohne abspielbare Spuren; [CancellationException], wenn ein neuerer
     *   Aufruf diesen überholt hat; API-Fehler beim Session-Start.
     */
    suspend fun playBook(
        client: AbsApiClient,
        book: AbsBook,
        resumeAt: Double,
        localDownloadRoot: File?,
        episodeId: String? = null,
        autoPlay: Boolean = true,
        attemptServerPlaySession: Boolean = true,
        preferClientResumePosition: Boolean = false,
    ): Unit = withContext(Dispatchers.Main.immediate) {
        // iOS: `tearDownPlayer` löscht den Sleep-Timer — laufend/pausiert über den Neuaufbau retten;
        // ein Kapitel-Ziel nur beim selben Titel.
        val sameTitle = _activeBook.value?.id == book.id &&
            (_activePlaybackEpisodeId.value ?: "") == (episodeId?.swiftTrim() ?: "")
        val sleepTimerToKeep = sleepTimer.snapshot()?.takeIf { it.chapterTarget == null || sameTitle }
        tearDownPlayer()
        loadGeneration += 1
        val generation = loadGeneration
        shouldAutoPlayAfterLoad = autoPlay
        apiClient = client
        _activeBook.value = book
        _activePlaybackEpisodeId.value = episodeId?.swiftTrim()?.ifEmpty { null }
        localRoot = localDownloadRoot
        activeListeningStorageKey = listeningStorageKey?.invoke()
        attemptServerPlaySessionForLocal = attemptServerPlaySession
        // Launch-Restore darf fremde Wiedergabe nicht unterbrechen — Service erst bei Play binden.
        if (autoPlay) ensureSessionServiceConnected()
        try {
            val useLocal = localDownloadRoot != null && remote == null &&
                withContext(Dispatchers.IO) { allTracksPresent(localDownloadRoot, book) }
            if (useLocal) {
                startLocalPlayback(client, book, localDownloadRoot!!, resumeAt, preferClientResumePosition, generation)
            } else {
                startRemotePlayback(client, book, resumeAt, _activePlaybackEpisodeId.value, preferClientResumePosition, generation)
            }
            throwIfSuperseded(generation)
            sleepTimerToKeep?.let { restoreSleepTimer(it) }
            startPeriodicSync()
            startTickLoop()
        } catch (e: Throwable) {
            // Überholt: der neuere Aufruf besitzt den Player — nicht abreißen.
            if (generation == loadGeneration) tearDownPlayer()
            throw e
        }
    }

    private fun throwIfSuperseded(generation: Int) {
        if (generation != loadGeneration) throw CancellationException("playBook superseded")
    }

    /** Nach `startPlaySession`: überholter Aufruf schließt seine eigene Session, statt sie zu verwaisen. */
    private fun closeSessionIfSuperseded(sessionId: String, client: AbsApiClient, generation: Int) {
        if (generation == loadGeneration) return
        detachedScope.launch { runCatching { client.closePlaySession(sessionId) } }
        throw CancellationException("playBook superseded")
    }

    /**
     * Rotierte Tokens auch in den Client des Players übernehmen (kann eine eigene Instanz sein) — als
     * Compare-and-Swap: eine verspätete Rotation darf weder einen neueren Stand noch einen anderen Account überschreiben.
     */
    fun adoptRefreshedTokens(accessToken: String, refreshToken: String, previousRefreshToken: String) {
        apiClient?.adoptRotatedTokens(accessToken, refreshToken, previousRefreshToken)
    }

    /** Tokens nach erneuter Anmeldung — nur für den Client der abgelaufenen Session, nie für einen anderen Account. */
    fun adoptReauthenticatedTokens(accessToken: String, refreshToken: String, previousAccessToken: String) {
        apiClient?.adoptReauthenticatedTokens(accessToken, refreshToken, previousAccessToken)
    }

    /** Play-Session für lokale Dateien mit harter Deadline (sonst Offline-Modus mit PATCH/Flush). */
    private suspend fun startPlaySessionWithTimeout(client: AbsApiClient, itemId: String, episodeId: String?): AbsPlaySession? =
        withTimeoutOrNull(LOCAL_SESSION_TIMEOUT_MS) {
            try {
                client.startPlaySession(itemId, episodeId, stableDeviceId(), appVersion())
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                null
            }
        }

    private suspend fun startLocalPlayback(
        client: AbsApiClient,
        book: AbsBook,
        root: File,
        resumeHint: Double,
        preferClientResumePosition: Boolean,
        generation: Int,
    ) {
        playSessionId = null
        var resumeAt = resumeHint
        val manifest = withContext(Dispatchers.IO) { AbsDownloadManifest.load(root) }
        val manifestChapters = manifest?.chapters?.map { AbsChapter.fromManifest(it) }

        if (attemptServerPlaySessionForLocal) {
            val session = startPlaySessionWithTimeout(client, book.id, _activePlaybackEpisodeId.value)
            if (session != null) closeSessionIfSuperseded(session.id, client, generation)
            // Auch ohne Session (Timeout): ein überholter Aufruf darf Tracks/Kapitel nicht mehr setzen.
            throwIfSuperseded(generation)
            if (session != null) {
                playSessionId = session.id
                rememberMimeTypes(session)
                _activeBook.value = session.bookForPlayerUI()
                applyChapters(book, session.chapters, session.libraryItem, manifestChapters)
                val serverResume = startPosition(book, resumeAt, session.currentTime, preferClientResumePosition)
                throwIfSuperseded(generation)
                val cap = if (session.duration > 0) session.duration else serverResume
                resumeAt = min(serverResume, cap)
            }
        }

        val fromManifest = manifest?.tracks?.takeIf { it.isNotEmpty() }?.map { row ->
            AbsAudioTrack(index = row.index, startOffset = row.startOffset, duration = row.duration, title = row.title, ino = null)
        }
        val mediaTracks = fromManifest ?: book.media.tracks.orEmpty()
        if (mediaTracks.isEmpty()) throw PlaybackNoTracksException()
        timeline = TrackTimeline(mediaTracks)
        val manifestDur = manifest?.totalDuration?.takeIf { it > 0 }
        _totalDuration.value = manifestDur ?: book.media.duration ?: timeline.summedDuration
        if (chapters.isEmpty) applyChapters(book, null, _activeBook.value, manifestChapters)

        val items = withContext(Dispatchers.IO) {
            timeline.tracks.map { tr ->
                val file = resolvedLocalTrackFile(root, tr.index, manifest) ?: throw PlaybackNoTracksException()
                trackMediaItem(tr, Uri.fromFile(file))
            }
        }
        throwIfSuperseded(generation)
        startPlayer(items, resumeAt)
        onActiveMediaPrepared?.invoke()
    }

    private suspend fun startRemotePlayback(
        client: AbsApiClient,
        book: AbsBook,
        resumeAt: Double,
        episodeId: String?,
        preferClientResumePosition: Boolean,
        generation: Int,
    ) {
        val session = client.startPlaySession(book.id, episodeId, stableDeviceId(), appVersion())
        closeSessionIfSuperseded(session.id, client, generation)
        playSessionId = session.id
        rememberMimeTypes(session)
        val uiBook = session.bookForPlayerUI()
        _activeBook.value = uiBook

        val serverTracks = session.audioTracks ?: book.media.tracks.orEmpty()
        if (serverTracks.isEmpty()) throw PlaybackNoTracksException()
        timeline = TrackTimeline(serverTracks)
        applyChapters(book, session.chapters, session.libraryItem, null)

        val serverResume = startPosition(book, resumeAt, session.currentTime, preferClientResumePosition)
        throwIfSuperseded(generation)
        val safeResume = min(serverResume, if (session.duration > 0) session.duration else serverResume)
        _totalDuration.value = if (session.duration > 0) session.duration
        else uiBook.media.duration ?: book.media.duration ?: timeline.summedDuration

        val items = timeline.tracks.map { tr -> streamMediaItem(tr, client.publicStreamURL(session.id, tr.index)) }
        throwIfSuperseded(generation)
        startPlayer(items, safeResume)
    }

    /** Der neuere Stand gilt, nicht der weiter fortgeschrittene ([de.letzgo.abstand.logic.ListeningPositionRule]). */
    private suspend fun startPosition(book: AbsBook, local: Double, session: Double, preferLocal: Boolean): Double {
        if (preferLocal) return local
        val resolve = resolveStartPosition ?: return if (session > 0) session else local
        return resolve(book.id, _activePlaybackEpisodeId.value, local, session)
    }

    private fun trackMediaItem(track: AbsAudioTrack, uri: Uri): MediaItem =
        MediaItem.Builder().setMediaId("track:${track.index}").setUri(uri).build()

    /** Stream vom Server; für das Cast-Gerät mit gerade erreichbarer Adresse, Dateityp, Titel und Cover. */
    private fun streamMediaItem(track: AbsAudioTrack, url: String): MediaItem {
        if (remote == null) return trackMediaItem(track, Uri.parse(url))
        val book = _activeBook.value
        val metadata = MediaMetadata.Builder()
            .setTitle(book?.displayTitle)
            .setArtist(book?.displayAuthors)
            .setArtworkUri(nowPlayingArtworkUri()?.let { Uri.parse(ServerRoute.current(it.toString())) })
            .setDurationMs((track.duration * 1000).toLong().takeIf { it > 0 })
            .build()
        return MediaItem.Builder()
            .setMediaId("track:${track.index}")
            .setUri(ServerRoute.current(url))
            .setMimeType(track.mimeType ?: trackMimeTypes[track.index] ?: "audio/mpeg")
            .setMediaMetadata(metadata)
            .build()
    }

    private fun rememberMimeTypes(session: AbsPlaySession) {
        trackMimeTypes = session.audioTracks.orEmpty().mapNotNull { t -> t.mimeType?.let { t.index to it } }.toMap()
    }

    /** Playlist setzen, an `resumeAt` positionieren und je nach `shouldAutoPlayAfterLoad` starten. */
    private fun startPlayer(items: List<MediaItem>, resumeAt: Double) {
        val p = ensurePlayer()
        val idx = timeline.trackIndex(resumeAt).coerceIn(0, items.size - 1)
        val offsetMs = (timeline.offsetInTrack(resumeAt) * 1000).toLong()
        sessionPlayer.notifyLogicalItemChanged()
        p.setMediaItems(items, idx, offsetMs)
        p.playbackParameters = p.playbackParameters.withSpeed(_playbackRate.value)
        p.volume = 1f
        p.prepare()
        _globalPosition.value = resumeAt
        updateChapterUI(resumeAt)
        if (shouldAutoPlayAfterLoad) {
            p.playWhenReady = true
            _isPlaying.value = true
            listenTime.resetTick()
            startNightSleepTimerIfNeeded()
            sleepTimer.resumeIfNeeded(true)
        } else {
            p.playWhenReady = false
            _isPlaying.value = false
            pausedSince = System.currentTimeMillis()
        }
        listenTime.resetTick()
    }

    /** Stream-URLs neu binden (neue Session-ID / abgelaufener Stream) bzw. lokale Dateien neu laden. */
    private suspend fun reloadItemsAt(global: Double, play: Boolean): Boolean {
        val items = itemsForReload() ?: return false
        bindItems(items, global, play)
        return true
    }

    private suspend fun itemsForReload(): List<MediaItem>? {
        val book = _activeBook.value ?: return null
        if (timeline.isEmpty) return null
        val root = localRoot
        return if (root != null && remote == null && withContext(Dispatchers.IO) { allTracksPresent(root, book) }) {
            val manifest = withContext(Dispatchers.IO) { AbsDownloadManifest.load(root) }
            timeline.tracks.map { tr ->
                val file = resolvedLocalTrackFile(root, tr.index, manifest) ?: return null
                trackMediaItem(tr, Uri.fromFile(file))
            }
        } else {
            val client = apiClient ?: return null
            val sid = playSessionId ?: return null
            timeline.tracks.map { tr -> streamMediaItem(tr, client.publicStreamURL(sid, tr.index)) }
        }
    }

    private fun bindItems(items: List<MediaItem>, global: Double, play: Boolean) {
        val p = ensurePlayer()
        p.setMediaItems(items, timeline.trackIndex(global), (timeline.offsetInTrack(global) * 1000).toLong())
        p.prepare()
        p.playWhenReady = play
        _globalPosition.value = global
        updateChapterUI(global)
        // Hängen die Dateien jetzt selbst im Player, ist die Übernahme erledigt.
        if (items.none { it.localConfiguration?.uri?.scheme?.startsWith("http") == true }) endDownloadHandover()
    }

    private fun endDownloadHandover() {
        needsPreciseReload = false
        readsHandedOverStream = false
        downloadHandover.clear()
    }

    // MARK: - Download fertig, während der Titel streamt

    /**
     * iOS: `handOverToLocalFiles(root:)` — der laufende Stream liest ab jetzt aus den geladenen Dateien, ohne dass
     * der Player neu lädt ([DownloadHandover]).
     * @return `false`, wenn Stream und Download nicht zusammenpassen — dann läuft der Stream unverändert weiter.
     */
    suspend fun handOverToLocalFiles(root: File): Boolean = withContext(Dispatchers.Main.immediate) {
        val generation = loadGeneration
        val tracks = timeline.tracks
        if (_activeBook.value == null || localRoot != null || tracks.isEmpty()) return@withContext false
        val files = withContext(Dispatchers.IO) {
            val manifest = AbsDownloadManifest.load(root)?.takeIf { DownloadHandover.tracksMatch(tracks, it.tracks) }
            manifest?.let { m -> tracks.map { resolvedLocalTrackFile(root, it.index, m) ?: return@withContext null } }
        } ?: return@withContext false
        // Inzwischen anderer Titel oder schon umgeschaltet.
        if (generation != loadGeneration || localRoot != null || timeline.tracks.size != tracks.size) return@withContext false
        // Ein Cast-Gerät streamt weiter vom Server; die Dateien gelten, sobald das Handy wieder spielt.
        if (remote == null) {
            val p = exo ?: return@withContext false
            if (p.mediaItemCount != files.size) return@withContext false
            val byUrl = files.indices.associate { p.getMediaItemAt(it).localConfiguration?.uri.toString() to files[it] }
            if (!downloadHandover.use(byUrl)) return@withContext false
            readsHandedOverStream = true
            needsPreciseReload = files.any { it.extension.equals("mp3", ignoreCase = true) }
        }
        localRoot = root
        attemptServerPlaySessionForLocal = true
        onActiveMediaPrepared?.invoke()
        if (!_isPlaying.value) reloadPreciselyWhilePaused()
        true
    }

    /** In der Pause unhörbar: MP3-Dateien mit genauen Zeiten neu binden, damit Mitlesen zur Stimme passt. */
    private fun reloadPreciselyWhilePaused() {
        if (!needsPreciseReload || remote != null) return
        val generation = loadGeneration
        scope.launch {
            val items = itemsForReload() ?: return@launch
            // Läuft schon wieder oder ist zu Ende: bis zur nächsten Pause so lassen.
            if (generation != loadGeneration || !needsPreciseReload || remote != null || _isPlaying.value) return@launch
            if (exo?.playbackState != Player.STATE_READY) return@launch
            bindItems(items, playbackGlobalPosition(), play = false)
        }
    }

    // MARK: - ExoPlayer

    private fun ensurePlayer(): Player {
        exo?.let { return it }
        // Bearer + Custom-Header pro Request (Token rotiert; Player-Client kann eine eigene Instanz sein).
        val http = OkHttpDataSource.Factory(Net.client)
        val authed = ResolvingDataSource.Factory(http) { spec ->
            val scheme = spec.uri.scheme ?: ""
            val token = apiClient?.currentToken()?.takeIf { it.isNotBlank() }
            if ((scheme == "http" || scheme == "https") && token != null) {
                spec.withAdditionalHeaders(Net.authorizedAssetHeaders(token, spec.uri.toString()))
            } else spec
        }
        val dataSources = DefaultDataSource.Factory(appContext, authed)
        val renderers = object : DefaultRenderersFactory(appContext) {
            override fun buildAudioSink(context: Context, enableFloatOutput: Boolean, enableAudioTrackPlaybackParams: Boolean): AudioSink =
                DefaultAudioSink.Builder(context)
                    .setEnableFloatOutput(false)
                    .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                    .setAudioProcessors(arrayOf(eqProcessor, volumeLeveler))
                    .build()
        }
        // iOS AudioSessionController: `.playback` + `.spokenAudio` — hier Audio-Fokus durch ExoPlayer.
        val attributes = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_SPEECH)
            .build()
        val p = ExoPlayer.Builder(appContext, renderers)
            .setMediaSourceFactory(LocalAwareMediaSourceFactory(DownloadHandoverDataSource.Factory(dataSources, downloadHandover)))
            .setAudioAttributes(attributes, true)
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .build()
        p.addListener(engineListener)
        local = p
        exo = p
        return p
    }

    // MARK: - Chromecast (nur Android)

    /**
     * Ausgabe auf ein Cast-Gerät ([next]) oder zurück aufs Handy (`null`) legen, an derselben Stelle. Lief der Titel,
     * spielt das Gerät weiter; zurück auf dem Handy bleibt er pausiert, damit es nicht unerwartet laut wird.
     * @return `true`, wenn vor dem Wechsel gespielt wurde.
     */
    fun setRemotePlayer(next: Player?, forcePlay: Boolean = false): Boolean {
        if (next === remote) return false
        val wasPlaying = _isPlaying.value
        val position = playbackGlobalPosition()
        if (next == null) pause()
        // Wechselt der Player, ist er kurz leer: Der Dienst bleibt wie beim Übergang zum nächsten Titel im Vordergrund.
        val hasTitle = _activeBook.value != null && !timeline.isEmpty
        if (hasTitle && next != null) beginTitleHandover()
        exo?.let { old ->
            old.removeListener(engineListener)
            old.playWhenReady = false
            old.stop()
            old.clearMediaItems()
        }
        remote = next
        _isCasting.value = next != null
        exo = next ?: local
        next?.addListener(engineListener)
        exo?.let { it.playbackParameters = it.playbackParameters.withSpeed(_playbackRate.value) }
        errorRecoveryAttempts = 0
        _isBuffering.value = false
        if (sessionPlayerOrNull != null || next != null) {
            sessionPlayerOrNull = BookTimelinePlayer(ensurePlayer(), this)
            _outputChanges.value += 1
        }
        if (next == null) releaseCastWakeLock()
        if (hasTitle) scope.launch { moveTitleToOutput(position, play = next != null && (wasPlaying || forcePlay)) }
        return wasPlaying
    }

    private suspend fun moveTitleToOutput(position: Double, play: Boolean) {
        val target = exo
        val playIntent = playIntentGeneration
        val generation = loadGeneration
        fun isCurrent() = target === exo && generation == loadGeneration
        try {
            // Das Gerät streamt vom Server: Ein Download ohne Play-Session braucht jetzt eine.
            if (remote != null && playSessionId == null) recreatePlaySessionForLocalPlaybackIfNeeded()
            if (!isCurrent()) return
            val stillPlay = play && playIntent == playIntentGeneration
            if (reloadItemsAt(position, stillPlay)) {
                if (stillPlay && isCurrent() && playIntent == playIntentGeneration) beginPlaybackEngine()
            } else if (isCurrent()) {
                _playbackError.value = tr("Playback failed.")
                if (_isPlaying.value) pause()
            }
            if (isCurrent()) sessionPlayer.notifyLogicalItemChanged()
        } finally {
            endTitleHandover()
        }
    }

    /** ExoPlayer hält den Prozessor selbst wach; beim Casten brauchen Fortschritt und Sleep-Timer eine eigene Sperre. */
    private val castWakeLock by lazy {
        appContext.getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "abstand:cast")
            ?.apply { setReferenceCounted(false) }
    }
    private var castWakeLockUntil = 0L

    private fun renewCastWakeLock() {
        val now = SystemClock.elapsedRealtime()
        if (remote == null || !_isPlaying.value) return releaseCastWakeLock()
        if (castWakeLockUntil - now > CAST_WAKE_MILLIS / 2) return
        runCatching { castWakeLock?.acquire(CAST_WAKE_MILLIS) }
        castWakeLockUntil = now + CAST_WAKE_MILLIS
    }

    private fun releaseCastWakeLock() {
        if (castWakeLockUntil == 0L) return
        castWakeLockUntil = 0
        runCatching { castWakeLock?.takeIf { it.isHeld }?.release() }
    }

    private val engineListener = object : Player.Listener {
        override fun onEvents(player: Player, events: Player.Events) {
            if (events.containsAny(
                    Player.EVENT_PLAY_WHEN_READY_CHANGED,
                    Player.EVENT_PLAYBACK_SUPPRESSION_REASON_CHANGED,
                    Player.EVENT_PLAYBACK_STATE_CHANGED,
                )
            ) {
                updateBufferingState()
                syncPlayingStateFromEngine()
            }
        }

        override fun onPlaybackStateChanged(playbackState: Int) {
            if (playbackState == Player.STATE_READY) {
                _playbackError.value = null
                errorRecoveryAttempts = 0
                resumedLoss = null
            }
            if (playbackState == Player.STATE_ENDED && _activeBook.value != null) handleEndOfTracks()
        }

        override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
            refreshGlobalFromPlayer()
            updateChapterUI(_globalPosition.value)
        }

        override fun onPlayerError(error: PlaybackException) {
            handlePlayerError(error)
        }
    }

    private fun updateBufferingState() {
        val p = exo ?: return
        val buffering = p.mediaItemCount > 0 && p.playbackState == Player.STATE_BUFFERING
        if (buffering != isListenClockStalled) {
            // Bis hierher galt noch der alte Zustand.
            accumulateListenTime()
            isListenClockStalled = buffering
        }
        _isBuffering.value = buffering
    }

    /**
     * iOS: `syncPlayingStateFromPlayerIfNeeded` — Fokusverlust (Anruf, andere App), Kopfhörer ziehen,
     * Fehler: UI/`isPlaying` an den echten Engine-Zustand angleichen, Hörzeit sichern, Timer pausieren.
     */
    private fun syncPlayingStateFromEngine() {
        val p = exo ?: return
        if (p.mediaItemCount == 0 || _activeBook.value == null) return
        val state = p.playbackState
        val enginePlaying = p.playWhenReady &&
            p.playbackSuppressionReason == Player.PLAYBACK_SUPPRESSION_REASON_NONE &&
            (state == Player.STATE_READY || state == Player.STATE_BUFFERING)
        if (_isPlaying.value == enginePlaying) return
        if (enginePlaying) {
            applyRewindAfterPause()
            _isPlaying.value = true
            listenTime.resetTick()
            sleepTimer.resumeIfNeeded(true)
        } else {
            rememberPause()
            accumulateListenTime()
            _isPlaying.value = false
            sleepTimer.pause()
            scope.launch { flushSync(force = true) }
        }
    }

    /** iOS: `advanceToNextTrack` am Ende der letzten Spur. */
    private fun handleEndOfTracks() {
        _globalPosition.value = _totalDuration.value
        updateChapterUI(_globalPosition.value)
        pause()
        if (_activePlaybackEpisodeId.value == null) onAudiobookPlaybackCompleted?.invoke()
        else onPodcastEpisodePlaybackCompleted?.invoke()
    }

    /**
     * Stream-Fehler (abgelaufene Session, Netzabbruch): erst dieselbe Session neu binden, beim zweiten
     * Fehler eine neue Play-Session anlegen (iOS: `recoverStaleRemotePlaybackIfNeeded`); danach Fehlerzustand.
     */
    private fun handlePlayerError(error: PlaybackException) {
        Log.w(TAG, "player error ${error.errorCodeName}: ${error.message}")
        val wantPlay = exo?.playWhenReady == true || _isPlaying.value
        // Der Stream war schon vor der Übernahme abgerissen: einmal mit den Dateien selbst weiter.
        if (readsHandedOverStream) {
            readsHandedOverStream = false
            val playIntent = playIntentGeneration
            scope.launch {
                val play = wantPlay && playIntent == playIntentGeneration
                if (!reloadItemsAt(playbackGlobalPosition(), play)) failPlayback(error, play)
                else if (play && playIntent == playIntentGeneration) beginPlaybackEngine()
            }
            return
        }
        if (!playsLocalFiles && apiClient != null && errorRecoveryAttempts < MAX_ERROR_RECOVERY_ATTEMPTS) {
            errorRecoveryAttempts += 1
            val attempt = errorRecoveryAttempts
            // Play-Absicht jetzt festhalten — eine `pause()` während der Wiederherstellung hebt sie auf.
            val playIntent = playIntentGeneration
            scope.launch {
                val resumeAt = playbackGlobalPosition()
                val ok = if (attempt == 1 && playSessionId != null) {
                    val play = wantPlay && playIntent == playIntentGeneration
                    reloadItemsAt(resumeAt, play).also { if (it && play && playIntent == playIntentGeneration) beginPlaybackEngine() }
                } else {
                    recoverPlaySessionAfterSyncFailure(lostTimeListened = 0, forcePlay = wantPlay, playIntent = playIntent)
                }
                if (!ok) failPlayback(error, wantPlay && playIntent == playIntentGeneration)
            }
            return
        }
        failPlayback(error, wantPlay && !playsLocalFiles)
    }

    /** Netz ist zurück: eine nur am Netz gescheiterte Wiedergabe fortsetzen — außer es wurde inzwischen pausiert. */
    fun resumeAfterNetworkLoss() {
        val lost = networkLoss ?: return
        networkLoss = null
        if (lost.playIntent != playIntentGeneration || _isPlaying.value) return
        if (System.currentTimeMillis() - lost.atMs > MAX_NETWORK_LOSS_RESUME_MS) return
        resumedLoss = lost.copy(retries = lost.retries + 1)
        scope.launch {
            // Server antwortet, der Stream scheitert trotzdem: nicht im Sekundentakt neu versuchen.
            if (lost.retries > 0) delay(minOf(lost.retries * RESUME_RETRY_DELAY_MS, MAX_RESUME_RETRY_DELAY_MS))
            if (lost.playIntent != playIntentGeneration || _isPlaying.value) return@launch
            errorRecoveryAttempts = 0
            // Der Abbruch war keine Pause des Nutzers: an derselben Stelle weiter, ohne zurückzuspulen.
            RewindAfterPause.save(null)
            play()
        }
    }

    private fun failPlayback(error: PlaybackException, wantedPlay: Boolean = false) {
        val lostServer = isServerLoss(error)
        if (wantedPlay && lostServer) {
            // Mehrere Versuche für denselben Abbruch zählen ab dem ersten.
            networkLoss = resumedLoss?.takeIf { it.playIntent == playIntentGeneration } ?: NetworkLoss(playIntentGeneration, System.currentTimeMillis())
        }
        _playbackError.value = if (lostServer) tr("The connection to the server was lost. Tap play to continue listening.")
        else error.message ?: tr("Playback failed.")
        if (_isPlaying.value) {
            rememberPause()
            accumulateListenTime()
            _isPlaying.value = false
            sleepTimer.pause()
            scope.launch { flushSync(force = true) }
        }
        // Danach: Antwortet der Server schon wieder, geht es dort sofort weiter.
        if (lostServer) onServerRequestFailed?.invoke()
    }

    /** Server nicht erreichbar, auch über einen Zwischenserver, der dann 502 bis 504 meldet. */
    private fun isServerLoss(error: PlaybackException): Boolean {
        if (error.errorCode in NETWORK_ERROR_CODES) return true
        return generateSequence<Throwable>(error) { it.cause }
            .filterIsInstance<androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException>()
            .any { it.responseCode in GATEWAY_ERRORS }
    }

    /** Session-Service binden: Media3 hält ihn dann beim Abspielen im Vordergrund (Benachrichtigung). */
    private fun ensureSessionServiceConnected() {
        if (sessionController != null) return
        runCatching {
            val token = SessionToken(appContext, ComponentName(appContext, AbstandPlaybackService::class.java))
            sessionController = MediaController.Builder(appContext, token).buildAsync()
        }
    }

    // MARK: - Tick

    private fun startTickLoop() {
        tickJob?.cancel()
        tickJob = scope.launch {
            while (isActive) {
                delay(if (_isPlaying.value) TICK_INTERVAL_MS else IDLE_TICK_INTERVAL_MS)
                tick()
            }
        }
    }

    private fun tick() {
        accumulateListenTime()
        renewCastWakeLock()
        onPlaybackTick?.invoke()
        refreshGlobalFromPlayer()
        updateChapterUI(_globalPosition.value)
        // Zeit-Timer: Wanduhr-abhängig (Wake-Job kann im Doze verspätet sein).
        if (_isPlaying.value && sleepTimer.isWallClockExpired()) {
            sleepTimer.markExpired()
            pause()
            updateShakeMonitor()
        }
        // Kapitel-Timer: positionsbasiert, feuert am Ende des Ziel-Kapitels.
        val target = sleepTimer.chapterTarget
        if (_isPlaying.value && target != null && target < chapters.count &&
            playbackGlobalPosition() >= chapters.chapterEndTime(target, _totalDuration.value)
        ) {
            clearSleepTimer()
            // iOS lässt den Modus hier stehen (Sink sieht noch das Kapitel-Ziel) — Menü zeigt danach „Off“.
            sleepTimer.setMode(SleepTimerMode.Off)
            pause()
        }
        applySleepTimerFadeVolume()
        if (AppSettings.sleepShakeExtend.value) updateShakeMonitor()
    }

    private fun refreshGlobalFromPlayer() {
        val p = exo ?: return
        if (p.mediaItemCount == 0 || timeline.isEmpty) return
        // iOS: `reliablePlayerGlobalPosition` — nach einem Wiedergabefehler nicht der Engine-Zeit trauen
        // (Wiederherstellung soll an der letzten guten Position weitermachen, nicht bei 0).
        if (p.playerError != null) return
        val g = timeline.globalTime(p.currentMediaItemIndex, p.currentPosition / 1000.0)
        if (g.isFinite() && g >= 0) _globalPosition.value = g
    }

    /** Aktuelle Abspielposition (frisch vom Player, falls möglich). */
    fun playbackGlobalPosition(): Double {
        refreshGlobalFromPlayer()
        return _globalPosition.value
    }

    /** Frische Position in ganzen Sekunden (z. B. Lesezeichen). */
    fun snapshotPlaybackTimeSeconds(): Int = max(0, floor(playbackGlobalPosition()).toInt())

    /** Globale Position in ms für [BookTimelinePlayer] (ohne Zustandsänderung). */
    internal fun globalPositionMsForSession(): Long {
        val p = exo ?: return (_globalPosition.value * 1000).toLong()
        if (p.mediaItemCount == 0 || timeline.isEmpty) return (_globalPosition.value * 1000).toLong()
        return (timeline.globalTime(p.currentMediaItemIndex, p.currentPosition / 1000.0) * 1000).toLong()
    }

    internal fun globalTimeForSession(trackIndex: Int, localSeconds: Double): Double = timeline.globalTime(trackIndex, localSeconds)

    internal fun bufferedGlobalPositionMsForSession(): Long {
        val p = exo ?: return 0
        if (p.mediaItemCount == 0 || timeline.isEmpty) return 0
        return (timeline.globalTime(p.currentMediaItemIndex, p.bufferedPosition / 1000.0) * 1000).toLong()
    }

    /** Cover für Benachrichtigung/Sperrbildschirm (iOS: `loadNowPlayingArtwork`, Hero-Stufe). */
    internal fun nowPlayingArtworkUri(): Uri? {
        val book = _activeBook.value ?: return null
        val client = apiClient ?: return null
        return Uri.parse(client.coverURL(book.id, CoverImageTier.hero))
    }

    // MARK: - Transport

    /** iOS: `play()` / `performPlayResume()`. */
    fun play() {
        // Der Nutzer will hören: ein ladender Launch-Restore darf danach nicht wieder pausieren.
        shouldAutoPlayAfterLoad = true
        // Play-Befehl (Kopfhörer/Benachrichtigung) ohne geladenen Titel: nichts aktivieren. Nach einem Wechsel der
        // Ausgabe kann der Titel geladen, der Player aber leer sein — dann unten neu binden.
        val loaded = (exo?.mediaItemCount ?: 0) > 0 || (_outputChanges.value > 0 && !timeline.isEmpty && !_isHandingOver.value)
        if (_activeBook.value == null || exo == null || !loaded) return
        ensureSessionServiceConnected()
        // Play-Absicht zum Start — eine `pause()` währenddessen hebt sie auf (iOS: `playIntentGeneration`).
        val playIntent = playIntentGeneration
        scope.launch {
            jumpToNewerServerPosition(playIntent)
            if (playIntent != playIntentGeneration) return@launch
            if (localRoot != null && playSessionId == null && attemptServerPlaySessionForLocal) {
                recreatePlaySessionForLocalPlaybackIfNeeded()
            }
            if (playIntent != playIntentGeneration) return@launch
            if (!playsLocalFiles && apiClient != null && playSessionId == null) {
                recoverPlaySessionAfterSyncFailure(lostTimeListened = 0, forcePlay = true, playIntent = playIntent)
                if (playSessionId != null || playIntent != playIntentGeneration) return@launch
            }
            val p = exo ?: return@launch
            if (p.playerError != null || p.playbackState == Player.STATE_IDLE) {
                // Fehlerzustand: Stream/Datei neu binden statt stumm „spielt“ anzuzeigen.
                if (!reloadItemsAt(playbackGlobalPosition(), play = true)) return@launch
                // Inzwischen pausiert: `reloadItemsAt` hat `playWhenReady` gesetzt — zurücknehmen.
                if (playIntent != playIntentGeneration) {
                    p.playWhenReady = false
                    return@launch
                }
            } else if (p.playbackState == Player.STATE_ENDED) {
                seek(global = 0.0)
            }
            if (playIntent != playIntentGeneration) return@launch
            beginPlaybackEngine()
        }
    }

    /** Inzwischen auf einem anderen Gerät weitergehört: dort weitermachen. */
    private suspend fun jumpToNewerServerPosition(playIntent: Int) {
        val since = pausedSince ?: return
        val ask = newerServerPosition ?: return
        val book = _activeBook.value ?: return
        if (_isPlaying.value || System.currentTimeMillis() - since < ListeningPositionRule.RESUME_CHECK_AFTER_PAUSE_MS) return
        val generation = loadGeneration
        val position = playbackGlobalPosition()
        val seeks = seekGeneration
        val target = ask(book.id, _activePlaybackEpisodeId.value, position, since, lastSentPosition) ?: return
        // Inzwischen anderer Titel, Pause oder ein eigener Sprung: nichts mehr verschieben.
        if (generation != loadGeneration || playIntent != playIntentGeneration || seeks != seekGeneration || _isPlaying.value) return
        seek(target)
        // Vom Server kam die genaue Stelle: nicht zusätzlich zurückspulen.
        RewindAfterPause.save(null)
        pausedSince = null
    }

    /** Die Position ging ohne Play-Session an den Server (Download). */
    fun noteSentPosition(libraryItemId: String, episodeId: String?, position: Double) {
        if (_activeBook.value?.id == libraryItemId && _activePlaybackEpisodeId.value.orEmpty() == episodeId.orEmpty()) lastSentPosition = position
    }

    private fun beginPlaybackEngine() {
        val p = exo ?: return
        networkLoss = null
        if (!_isPlaying.value) applyRewindAfterPause()
        pausedSince = null
        p.volume = 1f
        p.playWhenReady = true
        _isPlaying.value = true
        _playbackError.value = null
        listenTime.resetTick()
        // Intelligenter Restart nur ohne aktiven Timer (sonst hat der Nutzer selbst neu gesetzt).
        if (sleepTimer.sleepTimerMode.value == SleepTimerMode.Off) sleepTimer.restoreIfWithinGrace(true)
        startNightSleepTimerIfNeeded()
        sleepTimer.resumeIfNeeded(true)
        applySleepTimerFadeVolume()
    }

    fun pause() {
        // Laufende Play-Absichten aufheben: Initial-Laden, Resume und Recovery starten danach nicht neu.
        shouldAutoPlayAfterLoad = false
        playIntentGeneration += 1
        rememberPause()
        accumulateListenTime()
        sleepTimer.pause()
        exo?.let { p ->
            p.playWhenReady = false
            // Nach Sleep-Timer-Ausblenden: nächstes Play wieder in voller Lautstärke.
            p.volume = 1f
        }
        _isPlaying.value = false
        scope.launch { flushSync(force = true) }
        reloadPreciselyWhilePaused()
    }

    private fun pauseMediaKey(): String? = _activeBook.value?.let { "${it.id}|${_activePlaybackEpisodeId.value.orEmpty()}" }

    /** Beginn einer Pause merken (nur der Übergang von laufend zu pausiert zählt). */
    private fun rememberPause() {
        if (!_isPlaying.value) return
        pausedSince = System.currentTimeMillis()
        val key = pauseMediaKey() ?: return
        RewindAfterPause.save(RewindAfterPause.Pause(key, System.currentTimeMillis(), playbackGlobalPosition()))
    }

    /** „Rewind after pause“: vor dem Weiterspielen je nach Pausenlänge ein Stück zurück. */
    private fun applyRewindAfterPause() {
        val pause = RewindAfterPause.load() ?: return
        RewindAfterPause.save(null)
        if (!de.letzgo.abstand.model.AppSettings.rewindAfterPause.value) return
        val key = pauseMediaKey() ?: return
        val position = playbackGlobalPosition()
        val chapterStart = chapters.chapterIndex(position)?.let { chapters.sortedChapters[it].start } ?: 0.0
        RewindAfterPause.target(pause, key, System.currentTimeMillis(), position, chapterStart)?.let { seekEngine(it) }
    }

    fun togglePlayPause() {
        if (_isPlaying.value) pause() else play()
    }

    fun skip(seconds: Double) {
        seek(global = playbackGlobalPosition() + seconds)
    }

    fun skipBackward() = skip(-_skipBackwardSeconds.value.toDouble())

    fun skipForward() = skip(_skipForwardSeconds.value.toDouble())

    /** Vorheriges Kapitel: zuerst Kapitelanfang, sonst vorheriges Kapitel. */
    fun skipToPreviousChapter() {
        chapters.previousChapterTarget(playbackGlobalPosition())?.let { seek(it) }
    }

    /** Nächstes Kapitel (Anfang). */
    fun skipToNextChapter() {
        chapters.nextChapterTarget(playbackGlobalPosition())?.let { seek(it) }
    }

    fun seek(global: Double) {
        // Remote-Befehl während Laden/nach Abriss: nichts zu seeken.
        if (_activeBook.value == null || timeline.isEmpty) return
        seekGeneration += 1
        // Selbst gewählte Stelle: beim Weiterspielen nicht davor zurückspulen.
        if (!_isPlaying.value) RewindAfterPause.save(null)
        seekEngine(global)
    }

    private fun seekEngine(global: Double) {
        val p = exo ?: return
        val g = min(max(0.0, global), max(_totalDuration.value - 0.25, 0.0))
        val idx = timeline.trackIndex(g)
        if (idx >= p.mediaItemCount) return
        p.seekTo(idx, (timeline.offsetInTrack(g) * 1000).toLong())
        _globalPosition.value = g
        updateChapterUI(g)
    }

    fun setPlaybackRate(rate: Float) {
        val snapped = PlaybackRates.snapped(rate)
        _playbackRate.value = snapped
        Prefs.setDouble(PLAYBACK_RATE_KEY, snapped.toDouble())
        exo?.let { it.playbackParameters = it.playbackParameters.withSpeed(snapped) }
    }

    /** Android Auto / CarPlay: nächstes Geschwindigkeits-Preset zyklisch. */
    fun advancePlaybackRate() = setPlaybackRate(PlaybackRates.next(_playbackRate.value))

    // MARK: - EQ

    /** Preset wechseln — Live-Rekonfiguration des Prozessors, kein Pipeline-Neuaufbau. */
    fun setEQPreset(preset: AudioEQPreset) {
        if (preset == _eqPreset.value) return
        _eqPreset.value = preset
        Prefs.setString(AudioEQPreset.DEFAULTS_KEY, preset.rawValue)
        eqProcessor.filters = activeEQFilters
    }

    /** Bänder aus dem EQ-Panel, live beim Ziehen. [persist] erst am Ende der Geste. */
    fun setEQCustomGains(gains: List<Double>, persist: Boolean) {
        if (gains.size != AudioEQBands.frequencies.size) return
        _eqCustomGains.value = gains
        if (persist) AudioEQBands.save(gains)
        if (_eqPreset.value != AudioEQPreset.custom) setEQPreset(AudioEQPreset.custom) else eqProcessor.filters = activeEQFilters
    }

    // MARK: - Kapitel

    /** Index des laufenden Kapitels (0-basiert). */
    fun currentChapterIndex(): Int? = if (chapters.isEmpty) null else chapters.chapterIndex(playbackGlobalPosition())

    /** Fortschritt im aktuellen Kapitel — für den Kapitel-Fortschrittsbalken im Vollplayer. */
    fun currentChapterProgress(global: Double? = null): ChapterTimeline.ChapterProgress? =
        chapters.chapterProgress(global ?: playbackGlobalPosition(), _totalDuration.value)

    fun chapterTargetIndex(forCount: Int): Int? = chapters.chapterTargetIndex(forCount, playbackGlobalPosition())

    fun maxSleepChapterCount(): Int = chapters.maxSleepChapterCount(playbackGlobalPosition())

    /** Nach Metadaten-/Cover-Änderung: Titel/Autor/Cover ohne Neustart übernehmen. */
    fun refreshActiveBookMetadata(fresh: AbsBook) {
        val current = _activeBook.value ?: return
        if (current.id != fresh.id) return
        if (!_activePlaybackEpisodeId.value.isNullOrBlank()) return
        _activeBook.value = current.replacingMetadata(fresh)
        sessionPlayer.notifyLogicalItemChanged()
    }

    /** Nach „Edit Chapters“: Kapitel der aktiven Hörbuch-Wiedergabe ohne Neustart aktualisieren. */
    fun refreshActiveBookChapters(libraryItemId: String, newChapters: List<AbsChapter>) {
        if (_activeBook.value?.id != libraryItemId) return
        if (!_activePlaybackEpisodeId.value.isNullOrBlank()) return
        if (newChapters.isNotEmpty()) _activeBook.value?.let { _activeBook.value = it.withChapters(newChapters) }
        val book = _activeBook.value ?: return
        applyChapters(book, newChapters.ifEmpty { null }, null, null)
    }

    private fun applyChapters(book: AbsBook, sessionChapters: List<AbsChapter>?, libraryItemFallback: AbsBook?, manifestChapters: List<AbsChapter>?) {
        chapters = ChapterTimeline(
            ChapterTimeline.select(sessionChapters, manifestChapters, book.media.chapters, libraryItemFallback?.media?.chapters),
        )
        _chapterCount.value = chapters.count
        updateChapterUI(_globalPosition.value)
    }

    private fun updateChapterUI(global: Double) {
        if (chapters.isEmpty) {
            _chapterCount.value = 0
            _currentChapterOrdinal.value = 0
            _currentChapterTitle.value = ""
            return
        }
        _chapterCount.value = chapters.count
        val idx = chapters.chapterIndex(global) ?: 0
        _currentChapterOrdinal.value = idx + 1
        _currentChapterTitle.value = chapters.sortedChapters[idx].title
    }

    // MARK: - Sync

    private fun startPeriodicSync() {
        syncJob?.cancel()
        syncJob = scope.launch {
            while (isActive) {
                delay(SyncPlan.PERIODIC_SYNC_INTERVAL_MS)
                flushSync(force = false)
            }
        }
    }

    /**
     * Der Titel liegt im Player, seine Stelle steht fest. Beim Laden gibt es schon eine Play-Session, die Stelle ist
     * aber noch 0: Dieser Wert darf weder zum Server noch in den gespeicherten Fortschritt.
     */
    val hasLoadedPosition: Boolean get() = (exo?.mediaItemCount ?: 0) > 0

    private suspend fun flushSync(force: Boolean) {
        if (!hasLoadedPosition) return
        accumulateListenTime()
        val sid = playSessionId
        val client = apiClient
        val plan = SyncPlan.decide(
            pendingSeconds = listenTime.pendingListenSeconds,
            force = force,
            hasSession = sid != null && client != null,
            isLocalPlayback = localRoot != null,
        )
        when (plan) {
            SyncPlan.Skip -> if (force) keepListenTimeWithoutSession()
            is SyncPlan.SessionSync -> {
                val tl = listenTime.takeWholeSeconds()
                val generation = loadGeneration
                val snapshot = listeningSnapshot(tl) ?: return
                try {
                    client!!.syncPlaySession(sid!!, tl, snapshot.position)
                    if (generation == loadGeneration) lastSentPosition = snapshot.position
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Inzwischen anderer Titel geladen: Zeit nicht dem neuen Titel gutschreiben.
                    if (generation != loadGeneration || playSessionId != sid) {
                        onUndeliveredListening?.invoke(snapshot)
                        return
                    }
                    if (isTransientNetworkError(e)) {
                        // Kurze Aussetzer holt der nächste Versuch nach; länger bleibt nichts nur im Speicher.
                        if (force || tl >= UNDELIVERED_HANDOVER_SECONDS) onUndeliveredListening?.invoke(snapshot) else listenTime.restore(tl)
                        onServerRequestFailed?.invoke()
                        return
                    }
                    // Die Recovery schickt `tl` an die neue Session (oder legt es bei Misserfolg zurück) — nicht
                    // zusätzlich in den Zähler, sonst zählt der nächste Sync dieselben Sekunden ein zweites Mal.
                    recoverPlaySessionAfterSyncFailure(lostTimeListened = tl)
                }
            }
            is SyncPlan.LocalWithoutSession -> {
                val snapshot = listeningSnapshot(listenTime.takeWholeSeconds()) ?: return
                onLocalPlaybackWithoutSessionSync?.invoke(snapshot)
            }
        }
    }

    /** Stream, dessen Play-Session schon verloren ist: Die Zeit wäre sonst nur im Speicher. */
    private fun keepListenTimeWithoutSession() {
        if (playSessionId != null && apiClient != null) return
        val snapshot = listeningSnapshot(listenTime.takeWholeSeconds()) ?: return
        if (snapshot.timeListened > 0) onUndeliveredListening?.invoke(snapshot)
    }

    /** Absorb `_resumeServerSync`: Session für lokale Wiedergabe nach Pause/Offline neu anlegen. */
    private suspend fun recreatePlaySessionForLocalPlaybackIfNeeded() {
        if (playSessionId != null || !attemptServerPlaySessionForLocal) return
        val client = apiClient ?: return
        val book = _activeBook.value ?: return
        val generation = loadGeneration
        val session = startPlaySessionWithTimeout(client, book.id, _activePlaybackEpisodeId.value) ?: return
        // Inzwischen anderer Titel oder schon eine Session (paralleles Resume): diese nicht verwaisen lassen.
        if (generation != loadGeneration || playSessionId != null) {
            detachedScope.launch { runCatching { client.closePlaySession(session.id) } }
            return
        }
        playSessionId = session.id
        rememberMimeTypes(session)
    }

    /**
     * Absorb: bei ungültiger Session neue starten, verlorene Hörzeit nachsyncen und den Stream an die
     * aktuelle Position neu binden. `true`, wenn eine neue Session steht.
     */
    /**
     * [playIntent]: Play-Absicht des Aufrufers, synchron vor jedem Suspend/Launch erfasst — eine `pause()` danach
     * (Sleep-Timer, Nutzer) hebt sie auf (iOS-Review R2).
     */
    private suspend fun recoverPlaySessionAfterSyncFailure(
        lostTimeListened: Int,
        forcePlay: Boolean = false,
        playIntent: Int = playIntentGeneration,
    ): Boolean {
        // Single-Flight: läuft schon eine Recovery, wartet der Aufrufer auf sie — seine verlorene Hörzeit geht
        // zurück in den Zähler und mit dem nächsten Sync an die neue Session.
        sessionRecovery?.let { running ->
            if (lostTimeListened > 0) listenTime.restore(lostTimeListened)
            return running.await()
        }
        val job = scope.async(start = kotlinx.coroutines.CoroutineStart.LAZY) { performPlaySessionRecovery(lostTimeListened, forcePlay, playIntent) }
        sessionRecovery = job
        return try {
            job.await()
        } finally {
            // `tearDownPlayer` leert den Slot; eine danach gestartete Recovery hier nicht austragen.
            if (sessionRecovery === job) sessionRecovery = null
        }
    }

    private suspend fun performPlaySessionRecovery(lostTimeListened: Int, forcePlay: Boolean, playIntent: Int): Boolean {
        val generation = loadGeneration
        // Nicht an den Server gebrachte Hörzeit bleibt im Zähler (gleicher Titel vorausgesetzt).
        var undelivered = lostTimeListened
        val lost = listeningSnapshot(lostTimeListened)
        try {
            val client = apiClient ?: return false
            val book = _activeBook.value ?: return false
            val resumeAt = playbackGlobalPosition()
            val wantPlay = forcePlay || _isPlaying.value
            val episodeId = _activePlaybackEpisodeId.value?.swiftTrim()?.ifEmpty { null }
            return try {
                val session = client.startPlaySession(book.id, episodeId, stableDeviceId(), appVersion())
                // Inzwischen anderer Titel: Session des alten Titels nicht übernehmen, sondern schließen.
                if (generation != loadGeneration) {
                    detachedScope.launch { runCatching { client.closePlaySession(session.id) } }
                    return false
                }
                playSessionId = session.id
                rememberMimeTypes(session)
                if (undelivered > 0) {
                    client.syncPlaySession(session.id, undelivered, resumeAt)
                    undelivered = 0
                }
                if (generation != loadGeneration) return false
                if (!playsLocalFiles && !timeline.isEmpty) {
                    val play = wantPlay && playIntent == playIntentGeneration
                    if (reloadItemsAt(resumeAt, play) && play && generation == loadGeneration && playIntent == playIntentGeneration) {
                        beginPlaybackEngine()
                    }
                }
                true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (isTransientNetworkError(e)) onServerRequestFailed?.invoke()
                else if (generation == loadGeneration) playSessionId = null
                false
            }
        } finally {
            if (undelivered > 0) {
                if (generation == loadGeneration) listenTime.restore(undelivered) else lost?.let { onUndeliveredListening?.invoke(it) }
            }
        }
    }

    /**
     * Offline-Modus: keine weiteren Play-Session-Requests. Lokale Wiedergabe läuft weiter und schreibt ihre Hörzeit
     * über den lokalen Pfad fort. [keepsStream] (automatisch umgeschaltet): Ein Stream behält seine Sitzung und
     * macht an derselben Stelle weiter, sobald der Server antwortet.
     */
    fun suspendServerNetworkingForOfflineMode(keepsStream: Boolean = false) {
        if (_activeBook.value == null) return
        if (keepsStream && !playsLocalFiles) return
        val sid = playSessionId
        val client = apiClient
        if (sid != null && client != null) settlePlaySession(sid, client)
        playSessionId = null
        apiClient = null
    }

    /** Offline-Modus beendet: der geladene Titel darf wieder mit dem Server sprechen. */
    fun resumeServerNetworking(client: AbsApiClient) {
        if (_activeBook.value == null || apiClient != null) return
        apiClient = client
        attemptServerPlaySessionForLocal = true
    }

    /** Aufgelaufene Hörzeit abholen und Zähler leeren (Offline-Persistenz vor Session-Clear). */
    fun consumePendingListening(): LocalPlaybackSyncSnapshot? {
        accumulateListenTime()
        return listeningSnapshot(listenTime.takeWholeSeconds())
    }

    suspend fun closeSessionIfNeeded(): Unit = withContext(Dispatchers.Main.immediate) {
        flushSync(force = true)
        val sid = playSessionId
        val client = apiClient
        if (sid != null && client != null) runCatching { client.closePlaySession(sid) }
        playSessionId = null
    }

    /** Für `syncOfflineProgressToServer`: offene Play-Session-Zeit an den Server schreiben. */
    suspend fun flushPendingPlaySessionSync(): Unit = withContext(Dispatchers.Main.immediate) { flushSync(force = true) }

    companion object {
        private const val HANDOVER_WAKE_MILLIS = 120_000L
        private const val CAST_WAKE_MILLIS = 60_000L

        private const val TAG = "AbstandPlayback"
        const val PLAYBACK_RATE_KEY = "abstand_playback_rate"
        const val SKIP_BACKWARD_KEY = "abstand_skip_backward_seconds"
        const val SKIP_FORWARD_KEY = "abstand_skip_forward_seconds"
        const val DEVICE_ID_KEY = "abstand_device_id"

        /** iOS: periodischer Time-Observer 0,35 s. */
        const val TICK_INTERVAL_MS = 350L
        private const val IDLE_TICK_INTERVAL_MS = 1_000L
        private const val LOCAL_SESSION_TIMEOUT_MS = 3_000L
        private const val MAX_ERROR_RECOVERY_ATTEMPTS = 2
        /** Danach nicht mehr von selbst weiterspielen — niemand rechnet nach einer Stunde noch mit Ton. */
        private const val MAX_NETWORK_LOSS_RESUME_MS = 10 * 60_000L
        private const val RESUME_RETRY_DELAY_MS = 5_000L
        private const val MAX_RESUME_RETRY_DELAY_MS = 30_000L
        /** Ab so viel nicht angenommener Zeit dauerhaft speichern statt nur im Speicher weiterzuzählen. */
        private const val UNDELIVERED_HANDOVER_SECONDS = 60
        private val GATEWAY_ERRORS = 502..504
        private val NETWORK_ERROR_CODES = setOf(
            PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED,
            PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT,
            PlaybackException.ERROR_CODE_IO_UNSPECIFIED,
        )

        @Volatile private var instance: PlaybackController? = null

        /** Prozessweiter Player (iOS: `AppModel.player`). */
        fun shared(context: Context): PlaybackController =
            instance ?: synchronized(this) {
                instance ?: PlaybackController(context.applicationContext).also { instance = it }
            }

        /** Bereits erzeugte Instanz (für Service-Callbacks ohne Context). */
        fun sharedOrNull(): PlaybackController? = instance

        val playbackRatePresets: List<Float> get() = PlaybackRates.presets
        val skipIntervalOptions: List<Int> get() = PlaybackSkipDefaults.intervalOptions

        private fun loadSkipSeconds(key: String, fallback: Int): Int =
            if (!Prefs.has(key)) fallback else PlaybackSkipDefaults.clamped(Prefs.int(key), fallback)

        /** iOS: `stableDeviceId()` — gleicher Key wie iOS. */
        fun stableDeviceId(): String {
            Prefs.string(DEVICE_ID_KEY)?.let { return it }
            val id = UUID.randomUUID().toString().uppercase()
            Prefs.setString(DEVICE_ID_KEY, id)
            return id
        }

        fun appVersion(): String = BuildConfig.VERSION_NAME

        /** Nur Vorschlagsname für den Download-Stamm (`track_3`); die echte Endung setzt der Client. */
        fun trackFilename(index: Int): String = "track_$index.abs"

        /** Lokale Track-Datei mit erkennbarer Endung (Manifest-Endung zuerst, dann Standardliste, dann Präfix). */
        fun resolvedLocalTrackFile(root: File, trackIndex: Int, manifest: AbsDownloadManifest?): File? {
            val preferred = manifest?.audioFileExtension?.swiftTrim()?.lowercase()?.replace(".", "")
            val exts = LinkedHashSet<String>()
            if (!preferred.isNullOrEmpty()) exts.add(preferred)
            exts.addAll(listOf("m4a", "mp3", "aac", "flac", "ogg", "wav", "abs"))
            for (ext in exts) {
                val f = File(root, "track_$trackIndex.$ext")
                if (f.exists()) return f
            }
            val prefix = "track_$trackIndex."
            return root.listFiles()?.firstOrNull { it.name.startsWith(prefix) && !it.name.endsWith(".part") }
        }

        private fun allTracksPresent(root: File, book: AbsBook): Boolean {
            val manifest = AbsDownloadManifest.load(root)
            if (manifest != null && manifest.tracks.isNotEmpty()) {
                return manifest.tracks.all { resolvedLocalTrackFile(root, it.index, manifest) != null }
            }
            val list = book.media.tracks.orEmpty()
            if (list.isEmpty()) return false
            return list.all { resolvedLocalTrackFile(root, it.index, manifest) != null }
        }

        /** Alle erwarteten Track-Dateien im Download-Ordner vorhanden. */
        fun allLocalTracksPresentForOfflinePlayback(root: File, book: AbsBook): Boolean = allTracksPresent(root, book)

        /** Keine neue Play-Session bei Netzwerkfehler — sonst wirkt die alte Server-Session „gelöscht“. */
        fun isTransientNetworkError(e: Throwable): Boolean {
            if (e is AbsApiError.HttpStatus) return e.code in GATEWAY_ERRORS
            if (e is AbsApiError) return false
            return e is UnknownHostException || e is ConnectException || e is NoRouteToHostException ||
                e is SocketException || e is InterruptedIOException ||
                (e is IOException && e.cause?.let { isTransientNetworkError(it) } == true)
        }
    }
}
