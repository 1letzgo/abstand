package de.letzgo.abstand.watch

import android.graphics.Bitmap
import android.media.AudioManager
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsDownloadManifest
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.CoverImageTier
import de.letzgo.abstand.data.Keys
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.downloads.DownloadManager
import de.letzgo.abstand.model.AppModel
import de.letzgo.abstand.model.DownloadStatusSource
import de.letzgo.abstand.model.HomeShelfLogic
import de.letzgo.abstand.model.NowPlayingState
import de.letzgo.abstand.player.OfflineListeningStore
import de.letzgo.abstand.player.PlaybackController
import de.letzgo.abstand.player.PlaybackHostBridge
import de.letzgo.abstand.store.CoverImageCache
import de.letzgo.abstand.store.CoverRequest
import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.watchlink.WatchChapter
import de.letzgo.abstand.watchlink.WatchCodec
import de.letzgo.abstand.watchlink.WatchControl
import de.letzgo.abstand.watchlink.WatchNowPlaying
import de.letzgo.abstand.watchlink.WatchPaths
import de.letzgo.abstand.watchlink.WatchProgressRules
import de.letzgo.abstand.watchlink.WatchReport
import de.letzgo.abstand.watchlink.WatchRequest
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.watchlink.WatchTrack
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.MessageDigest

/**
 * Handy-Seite der Uhr-App: beantwortet [WatchRequest]s aus dem laufenden [AppModel]. Ohne Uhr passiert
 * hier nichts; gemeldet wird nur, solange die Uhr-App sichtbar ist ([WATCHING_MS] nach dem letzten Hallo).
 */
object WatchBridge {
    private const val TAG = "WatchBridge"
    private const val WATCHING_MS = 45_000L
    private const val READY_TIMEOUT_MS = 6_000L
    private const val MAX_TITLES = 25
    private const val COVER_PIXELS = 220
    private const val KEPT_REPORT_IDS = 200

    @Volatile
    var transport: WatchTransport? = null

    private var watchingUntil = 0L
    private var watchJob: Job? = null

    private val model: AppModel get() = AppModel.shared
    private val player: PlaybackController get() = model.player.player

    /** Einstieg des Dienstes: arbeitet auf dem Main-Thread, kehrt zurück, wenn die Anfrage erledigt ist. */
    suspend fun handle(node: String, request: WatchRequest) = withContext(Dispatchers.Main) {
        if (transport == null) transport = DataLayerTransport(model.appContext)
        try {
            when (request) {
                is WatchRequest.Hello -> { awaitReady(); send(node, state()); keepReporting() }
                is WatchRequest.Control -> control(request.action)
                is WatchRequest.Play -> play(node, request)
                is WatchRequest.Contents -> contents(node, request)
                is WatchRequest.File -> file(node, request)
                is WatchRequest.Cover -> send(node, PhoneUpdate.Cover(request.itemId, cover(request.itemId)))
                is WatchRequest.Reports -> reports(node, request.reports)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "Anfrage der Uhr fehlgeschlagen: ${e.message}")
        }
    }

    // MARK: - Stand melden

    private fun account(): String? = model.session.activeAccountKey.value?.takeIf { it.isNotBlank() }?.let(::fingerprint)

    /** Die Uhr braucht das Konto nur zum Unterscheiden, nicht Server oder Namen. */
    internal fun fingerprint(accountKey: String): String =
        MessageDigest.getInstance("SHA-256").digest(accountKey.toByteArray()).take(8).joinToString("") { "%02x".format(it) }

    /** Von der Uhr geweckt: Anmeldung und gespeicherte Regale brauchen einen Moment. */
    private suspend fun awaitReady() {
        withTimeoutOrNull(READY_TIMEOUT_MS) {
            while (model.session.client == null && !model.session.offlineHomeUIActive && account() != null) delay(100)
        }
        if (account() != null) model.progress.ensureLocalProgressLoaded()
    }

    private fun state(): PhoneUpdate.State {
        val account = account() ?: return PhoneUpdate.State()
        val shelf = model.home.startShelves.value.firstOrNull { HomeShelfLogic.isContinueCategory(it.category) }
        val continued = shelf?.let { it.books.map(::title) + it.podcastEpisodes.map(::title) }.orEmpty()
        val downloads = model.player.downloads.run { downloadedBooks().map(::title) + downloadedEpisodes().map(::title) }
        return PhoneUpdate.State(
            account = account,
            nowPlaying = nowPlaying(),
            continueListening = continued.sortedByDescending { it.updatedAt }.take(MAX_TITLES),
            downloads = downloads.sortedBy { it.title.lowercase() }.take(MAX_TITLES),
            backSeconds = player.skipBackwardSeconds.value,
            forwardSeconds = player.skipForwardSeconds.value,
        )
    }

    private fun nowPlaying(): WatchNowPlaying? {
        val book = player.activeBook.value ?: return null
        val episode = player.activePlaybackEpisodeId.value?.let { model.player.podcastEpisodeForActivePlayback() }
        val base = episode?.let(::title) ?: title(book)
        return WatchNowPlaying(
            title = base.copy(
                episodeId = player.activePlaybackEpisodeId.value?.trim()?.ifEmpty { null },
                position = player.globalPosition.value,
                duration = player.totalDuration.value,
            ),
            chapter = player.currentChapterTitle.value,
            isPlaying = player.isPlaying.value,
            rate = player.playbackRate.value,
        )
    }

    private fun title(book: AbsBook) = title(book.id, null, book.displayTitle, book.displayAuthors, book.media.duration ?: 0.0)

    private fun title(episode: AbsPodcastEpisodeListItem) =
        title(episode.libraryItemId, episode.episodeId, episode.episodeTitle, episode.showTitle, episode.duration)

    private fun title(itemId: String, episodeId: String?, name: String, author: String, duration: Double): WatchTitle {
        val row = model.progress.progress(NowPlayingState.progressKeyOf(itemId, episodeId))
        return WatchTitle(
            itemId = itemId, episodeId = episodeId, title = name, author = author.takeUnless { it == "—" }.orEmpty(),
            duration = duration.takeIf { it > 0 } ?: row?.duration ?: 0.0,
            position = row?.takeUnless { it.isFinished }?.currentTime ?: 0.0,
            updatedAt = row?.lastUpdate ?: 0L,
            onPhone = model.player.downloads.isDownloaded(DownloadStatusSource.storageId(itemId, episodeId)),
        )
    }

    /** Bei sichtbaren Änderungen nachmelden, bis die Uhr sich nicht mehr meldet. */
    @OptIn(FlowPreview::class)
    private fun keepReporting() {
        watchingUntil = SystemClock.elapsedRealtime() + WATCHING_MS
        if (watchJob?.isActive == true) return
        watchJob = model.scope.launch {
            val changes = launch {
                merge(
                    player.activeBook.map { it?.id }, player.isPlaying, player.playbackRate, player.currentChapterTitle, player.activePlaybackEpisodeId,
                    player.totalDuration, jumps(), model.player.downloads.downloadedIds, model.session.activeAccountKey,
                    model.home.startShelves.map { shelves -> shelves.map { it.id to (it.books.map(AbsBook::id) + it.podcastEpisodes.map { e -> e.progressLookupKey }) } }.distinctUntilChanged(),
                ).debounce(250).collect { runCatching { send(null, state()) } }
            }
            while (SystemClock.elapsedRealtime() < watchingUntil) delay(1_000)
            changes.cancel()
        }
    }

    /** Sprünge erkennen: die Uhr rechnet die Position sonst selbst weiter. */
    private fun jumps() = run {
        var expected = player.globalPosition.value
        var at = SystemClock.elapsedRealtime()
        var count = 0
        player.globalPosition.map { position ->
            val now = SystemClock.elapsedRealtime()
            val predicted = expected + if (player.isPlaying.value) (now - at) / 1000.0 * player.playbackRate.value else 0.0
            if (kotlin.math.abs(position - predicted) > 2.0) count++
            expected = position
            at = now
            count
        }.distinctUntilChanged()
    }

    private suspend fun send(node: String?, update: PhoneUpdate) {
        val bytes = WatchCodec.encode(update)
        if (bytes.size > WatchCodec.MAX_BYTES) return Unit.also { Log.w(TAG, "Nachricht an die Uhr zu groß: ${bytes.size}") }
        transport?.send(node, WatchPaths.UPDATE, bytes)
    }

    // MARK: - Fernbedienung

    private suspend fun control(action: WatchControl) {
        when (action) {
            WatchControl.Toggle -> if (player.isPlaying.value) player.pause() else if (ensureLoaded()) player.play()
            WatchControl.Pause -> player.pause()
            WatchControl.Back -> player.skipBackward()
            WatchControl.Forward -> player.skipForward()
            WatchControl.NextRate -> player.advancePlaybackRate()
            WatchControl.VolumeUp -> adjustVolume(AudioManager.ADJUST_RAISE)
            WatchControl.VolumeDown -> adjustVolume(AudioManager.ADJUST_LOWER)
        }
        keepReporting()
    }

    private suspend fun ensureLoaded(): Boolean {
        if (player.activeBook.value != null) return true
        awaitReady()
        withTimeoutOrNull(READY_TIMEOUT_MS) { while (model.player.isRestoringLaunchPlayback.value) delay(100) }
        return player.activeBook.value != null || model.player.restoreLastPlayback()
    }

    private fun adjustVolume(direction: Int) {
        model.appContext.getSystemService(AudioManager::class.java)?.adjustStreamVolume(AudioManager.STREAM_MUSIC, direction, AudioManager.FLAG_SHOW_UI)
    }

    private suspend fun play(node: String, request: WatchRequest.Play) {
        awaitReady()
        val key = NowPlayingState.progressKeyOf(request.itemId, request.episodeId)
        if (model.player.nowPlaying.value.isActive(request.itemId, request.episodeId)) player.play()
        else model.player.playItem(request.itemId, request.episodeId)
        if (!model.player.nowPlaying.value.isActive(request.itemId, request.episodeId) && player.activeBook.value?.id != request.itemId) send(node, PhoneUpdate.PlayFailed(key))
        keepReporting()
    }

    // MARK: - Download auf die Uhr

    private suspend fun contents(node: String, request: WatchRequest.Contents) {
        awaitReady()
        val key = NowPlayingState.progressKeyOf(request.itemId, request.episodeId)
        val account = account() ?: return send(node, PhoneUpdate.ContentsMissing(key, isLoading = false))
        val found = withContext(Dispatchers.IO) { folder(request.itemId, request.episodeId)?.let { root -> AbsDownloadManifest.load(root)?.let { it to tracks(root, it) } } }
        if (found == null || found.second.isEmpty()) return send(node, PhoneUpdate.ContentsMissing(key, isLoading = loadOnPhone(request)))
        val (manifest, tracks) = found
        val title = title(request.itemId, request.episodeId, manifest.displayTitle.orEmpty(), manifest.displayAuthor.orEmpty(), manifest.totalDuration ?: tracks.sumOf { it.duration })
        send(node, PhoneUpdate.Contents(account, title, tracks, manifest.chapters.orEmpty().map { WatchChapter(it.start, it.title) }))
    }

    /** Nur Downloads des angemeldeten Kontos. */
    private fun folder(itemId: String, episodeId: String?): File? =
        DownloadManager.localDownloadRoot(DownloadStatusSource.storageId(itemId, episodeId), model.player.downloads.downloadedIds.value)

    /** Leer, wenn auch nur eine Datei fehlt. */
    internal fun tracks(root: File, manifest: AbsDownloadManifest): List<WatchTrack> {
        val tracks = manifest.tracks.sortedBy { it.startOffset }.map { track ->
            val file = PlaybackController.resolvedLocalTrackFile(root, track.index, manifest)?.takeIf { it.length() > 0 } ?: return emptyList()
            WatchTrack(track.index, track.startOffset, track.duration, file.length(), file.extension)
        }
        return tracks
    }

    /** Noch nicht auf dem Handy: erst hier laden; die Uhr fragt nach, sobald der Titel da ist. */
    private suspend fun loadOnPhone(request: WatchRequest.Contents): Boolean {
        val storageId = DownloadStatusSource.storageId(request.itemId, request.episodeId)
        if (DownloadManager.isActiveOrQueued(storageId)) return true
        if (!model.session.mayUseServerNetwork || model.session.client == null) return false
        val episodeId = request.episodeId
        if (episodeId == null) DownloadManager.startDownload(model.player.resolveBook(request.itemId) ?: return false)
        else DownloadManager.startDownloadPodcastEpisode(model.player.resolveEpisode(request.itemId, episodeId), model.session.resolvedPodcastLibraryId())
        return true
    }

    private suspend fun file(node: String, request: WatchRequest.File) {
        awaitReady()
        val file = withContext(Dispatchers.IO) {
            folder(request.itemId, request.episodeId)?.let { root -> PlaybackController.resolvedLocalTrackFile(root, request.track, AbsDownloadManifest.load(root)) }
        }
        if (file == null || request.offset !in 0 until file.length()) return send(node, PhoneUpdate.FileMissing(request.transferId))
        transport?.sendFile(node, WatchPaths.FILE + request.transferId, file, request.offset)
    }

    // MARK: - Cover

    private suspend fun cover(itemId: String): String {
        awaitReady()
        val url = model.player.coverUrl(itemId) ?: return ""
        val request = CoverRequest(CoverImageCache.scopeId(itemId, CoverImageTier.thumbnail), url, model.session.cacheAccountDir())
        val bitmap = CoverImageCache.loadHeroImage(model.appContext, request) ?: return ""
        return withContext(Dispatchers.Default) {
            val scale = minOf(1f, COVER_PIXELS.toFloat() / maxOf(bitmap.width, bitmap.height))
            val small = Bitmap.createScaledBitmap(bitmap, maxOf(1, (bitmap.width * scale).toInt()), maxOf(1, (bitmap.height * scale).toInt()), true)
            val out = ByteArrayOutputStream().also { small.compress(Bitmap.CompressFormat.JPEG, 80, it) }
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        }
    }

    // MARK: - Fortschritt von der Uhr

    /** Nacheinander: kommt dieselbe Meldung doppelt an, zählt die Hörzeit trotzdem einmal. */
    private val reportLock = Mutex()

    private suspend fun reports(node: String, reports: List<WatchReport>) = reportLock.withLock {
        awaitReady()
        // Anderes Konto: die Uhr behält die Meldung, bis es wieder angemeldet ist.
        val mine = reports.filter { it.account == account() }
        if (mine.isEmpty()) return@withLock
        val done = Prefs.string(Keys.watchReportIds)?.split(',').orEmpty()
        val fresh = mine.filter { it.id !in done }
        for (report in fresh.sortedBy { it.updatedAt }) apply(report)
        Prefs.setString(Keys.watchReportIds, (done + fresh.map { it.id }).filter { it.isNotEmpty() }.takeLast(KEPT_REPORT_IDS).joinToString(","))
        send(node, PhoneUpdate.ReportsDone(mine.map { it.id }))
        if (fresh.isNotEmpty()) model.scope.launch { model.player.syncPendingProgressToServer() }
        Unit
    }

    private suspend fun apply(report: WatchReport) {
        val episodeId = report.episodeId?.trim()?.ifEmpty { null }
        val key = NowPlayingState.progressKeyOf(report.itemId, episodeId)
        val existing = model.progress.progress(key)
        val isLoaded = player.activeBook.value?.id == report.itemId && model.player.nowPlaying.value.progressKey == key
        // Eine vorgehende Uhr darf spätere Stände nicht auf Dauer aussperren.
        val at = minOf(report.updatedAt, System.currentTimeMillis())
        if (WatchProgressRules.accepts(report.copy(updatedAt = at), existing?.lastUpdate, isLoaded && player.isPlaying.value)) {
            if (report.isFinished) {
                model.player.markPlaybackFinished(report.itemId, episodeId)
            } else {
                val row = PlaybackHostBridge.optimisticProgress(existing, report.itemId, episodeId, report.position, report.duration, at)
                model.progress.clearLocallyFinishedProgressKey(key)
                model.player.upsertProgress(row, markPendingServerSync = true)
                if (isLoaded) player.seek(report.position)
            }
        }
        OfflineListeningStore.add(
            PlaybackController.LocalPlaybackSyncSnapshot(report.itemId, episodeId, report.listenedSeconds, report.position, report.duration),
            model.player.offlineListeningStorageKey, at,
        )
    }
}
