package de.letzgo.abstand.downloads

import android.content.Context
import android.util.Log
import android.text.format.Formatter
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsApiError
import de.letzgo.abstand.data.AbsAudioTrack
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsChapter
import de.letzgo.abstand.data.AbsDownloadManifest
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.AbsPlaySession
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.data.DownloadCatalogEntry
import de.letzgo.abstand.data.Keys
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.data.swiftTrim
import de.letzgo.abstand.data.trimmedOrEmpty
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.player.PlaybackController
import de.letzgo.abstand.transcript.SubtitleLibrary
import de.letzgo.abstand.player.PlaybackNoTracksException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Was der Download-Teil vom App-Zustand braucht (iOS: `AppModel.client` und der Completion-Block in
 * `beginOfflineItemDownload`). Implementiert vom Integrator, gesetzt in `Application.onCreate`
 * (muss vor einem Worker-Neustart nach Prozess-Tod stehen).
 */
interface DownloadHost {
    /** iOS: `AppModel.client` — `null` ohne Login (Download wartet dann). */
    val apiClient: AbsApiClient?

    /** Schlüssel des aktiven Kontos; `null` ohne Login. */
    val activeAccountKey: String?

    /**
     * Lauf beendet (iOS: Completion): `ok` → Speicher-ID in die Download-Liste des Accounts
     * (`Keys.downloads.<account>`), Transkript-Vorproduktion, ggf. laufende Wiedergabe auf die
     * lokalen Dateien umstellen; `!ok` → [message] anzeigen. Nicht bei Nutzer-Abbruch. [accountKey]:
     * Konto, das den Download gestartet hat (kann inzwischen gewechselt haben).
     */
    fun onDownloadFinished(storageItemId: String, ok: Boolean, accountKey: String?, message: String?)
}

/** iOS: Ergebnis eines Laufs (Completion `Bool`), als Ereignis für die UI. */
data class DownloadCompletion(val storageItemId: String, val ok: Boolean)

/**
 * iOS: `DownloadManager` — sequenzielle FIFO-Downloads der Spuren nach `filesDir/Downloads/<Speicher-ID>/`
 * (iOS: `Documents/Downloads`), je Titel ein `download.json` im iOS-Format, Wiederaufnahme über
 * `download-wip.json`. Ausgeführt in [DownloadWorker] (WorkManager, Vordergrund-Dienst `dataSync`
 * mit Fortschritts-Benachrichtigung), damit Downloads Hintergrund und Prozess-Tod überstehen.
 */
object DownloadManager {
    private const val TAG = "AbstandDownloads"
    const val DOWNLOADS_DIR = "Downloads"
    private const val QUEUE_FILE = "DownloadsQueue.json"
    const val WORK_NAME = "abstand-downloads"
    private const val RETRY_BACKOFF_SECONDS = 30L
    private const val TRACK_DOWNLOAD_MAX_ATTEMPTS = 3
    /** iOS: Throttling der Byte-Callbacks (0,08 s). */
    private const val INTRA_TRACK_EMIT_INTERVAL_MS = 80L
    /** Automatische Wiederholungen nach Netz-/Serverfehlern; danach meldet der Download einen Fehler. */
    internal const val MAX_AUTOMATIC_ATTEMPTS = 8

    @Volatile var host: DownloadHost? = null

    private val _activeItemId = MutableStateFlow<String?>(null)
    val activeItemId: StateFlow<String?> = _activeItemId.asStateFlow()

    private val _progress = MutableStateFlow(0.0)
    val progress: StateFlow<Double> = _progress.asStateFlow()

    /** Wartende Downloads (FIFO); `activeItemId`/`progress` beschreiben nur den aktiven Lauf. */
    private val _queuedItemIds = MutableStateFlow<List<String>>(emptyList())
    val queuedItemIds: StateFlow<List<String>> = _queuedItemIds.asStateFlow()

    /** Zähler abgeschlossener Downloads — Trigger für Haptik/Feedback in der UI. */
    private val _completedDownloadCount = MutableStateFlow(0)
    val completedDownloadCount: StateFlow<Int> = _completedDownloadCount.asStateFlow()

    private val _completions = MutableSharedFlow<DownloadCompletion>(extraBufferCapacity = 16)
    val completions: SharedFlow<DownloadCompletion> = _completions.asSharedFlow()

    private val lock = Any()
    private val queue = DownloadQueue<QueuedDownloadRecord> { it.storageItemId }
    private var activeJob: Job? = null
    private var activeClient: AbsApiClient? = null
    /** Vom Nutzer abgebrochene aktive Läufe — kein Completion-Callback (iOS-Kommentar in `removeLocalDownload`). */
    private val userCancelled = HashSet<String>()
    /** Ein [runQueue]-Lauf arbeitet gerade; nur unter [lock]. */
    private var running = false
    /** Kontowechsel läuft: nichts Neues starten, bis [resumeQueue] kommt; nur unter [lock]. */
    private var suspendedForAccountSwitch = false
    private val runMutex = Mutex()
    private lateinit var appContext: Context

    /** Einmal in `Application.onCreate`: persistierte Queue wiederherstellen und ggf. fortsetzen. */
    fun init(context: Context) {
        if (::appContext.isInitialized) return
        appContext = context.applicationContext
        val restored = loadPersistedQueue()
        synchronized(lock) { queue.restore(restored) }
        publishState()
        if (restored.isNotEmpty()) enqueueWorker()
    }

    // MARK: - Ordner

    /** Kontext; ohne explizites [init] der von `Prefs.init` (Application.onCreate). */
    private fun ctx(): Context {
        if (!::appContext.isInitialized) init(Prefs.appContext)
        return appContext
    }

    /** Wurzel `…/Downloads` (ohne Item-ID). */
    fun downloadsRoot(): File = File(ctx().filesDir, DOWNLOADS_DIR)

    /** Ordner eines Downloads (wird angelegt). */
    fun downloadFolder(itemId: String): File = File(downloadsRoot(), itemId).apply { mkdirs() }

    /** Ordner ohne Anlegen (Existenzprüfung). */
    fun existingDownloadFolder(itemId: String): File? = File(downloadsRoot(), itemId).takeIf { it.isDirectory }

    /** Entfernt den kompletten Download-Ordner inkl. partieller Tracks. */
    fun deleteDownload(itemId: String) {
        if (itemId.isBlank()) return
        File(downloadsRoot(), itemId).takeIf { it.exists() }?.deleteRecursively()
    }

    /** iOS: `podcastEpisodeOfflineStorageId` — Ordnername einer Podcast-Folge. */
    fun podcastEpisodeOfflineStorageId(episode: AbsPodcastEpisodeListItem): String =
        episode.progressLookupKey.replace("/", "_")

    // MARK: - Einreihen / Abbrechen

    /**
     * iOS: `startDownload(client:book:episodeId:storageItemId:reusePlaySessionId:reusePlaySessionTracks:)`.
     * Bereits aktiv oder wartend → No-Op. Läuft gerade dieselbe Remote-Session im Player, werden deren
     * ID und Spuren wiederverwendet (sonst würde ein zweites `POST …/play` die Wiedergabe beenden).
     */
    fun startDownload(
        book: AbsBook,
        episodeId: String? = null,
        storageItemId: String? = null,
        reusePlaySessionId: String? = null,
        reusePlaySessionTracks: List<AbsAudioTrack>? = null,
    ) {
        val id = storageItemId ?: book.id
        val ep = episodeId?.swiftTrim()?.ifEmpty { null }
        val player = PlaybackController.sharedOrNull()
        val reuse = reusePlaySessionId ?: player?.playSessionIdForReuseWhenDownloadingSameItem(book.id, ep)
        val reuseTracks = reusePlaySessionTracks
            ?: if (reuse != null) player?.audioTracksForActiveSessionReuse()?.ifEmpty { null } else null
        val record = QueuedDownloadRecord(
            storageItemId = id,
            book = book,
            episodeId = ep,
            reusePlaySessionId = reuse,
            reusePlaySessionTracks = reuseTracks,
            title = book.displayTitle,
            subtitle = book.displayAuthors,
            accountKey = host?.activeAccountKey,
        )
        ctx()
        val added = synchronized(lock) {
            // Derselbe Titel wartet noch für ein anderes Konto: das aktive hat Vorrang (gleicher Ordner).
            queue.removeQueuedWhere { it.storageItemId == id && !it.belongsTo(record.accountKey) }
            queue.enqueue(record)
        }
        if (!added) return
        persistQueue()
        publishState()
        enqueueWorker()
    }

    /** iOS: `startDownloadPodcastEpisode` — Stub-Buch + Speicher-ID der Folge. */
    fun startDownloadPodcastEpisode(episode: AbsPodcastEpisodeListItem, libraryId: String?) {
        startDownload(
            book = episode.playbackStubBook(libraryId),
            episodeId = episode.episodeId,
            storageItemId = podcastEpisodeOfflineStorageId(episode),
        )
    }

    /** Bricht nur den aktuell laufenden Download ab (Queue bleibt). */
    fun cancel() {
        val id = synchronized(lock) { queue.activeId } ?: return
        cancel(id)
    }

    /** Gezielt abbrechen: aus der Queue entfernen (wartet noch) oder den aktiven Lauf stoppen. */
    fun cancel(itemId: String) {
        val wasActive: Boolean
        synchronized(lock) {
            if (queue.removeQueued(itemId)) {
                wasActive = false
            } else if (queue.activeId == itemId) {
                wasActive = true
                userCancelled.add(itemId)
            } else return
        }
        if (wasActive) {
            // Erst laufende HTTP-Calls abbrechen, dann den Job — sonst trifft `cancelInFlightDownloads`
            // (alle Calls des Download-Clients) den gerade gestarteten nächsten Download.
            activeClient?.cancelInFlightDownloads()
            activeJob?.cancel()
            _activeItemId.value = null
            _progress.value = 0.0
        }
        persistQueue()
        publishState()
    }

    /** iOS: `pendingDownloadCatalog[id]` — Anzeige für aktive/wartende Downloads ohne Manifest. */
    fun catalogEntry(storageItemId: String): DownloadCatalogEntry? {
        val record = synchronized(lock) { queue.snapshot().firstOrNull { it.storageItemId == storageItemId } } ?: return null
        return DownloadCatalogEntry(
            libraryItemId = record.book.id,
            title = record.title,
            subtitle = record.subtitle,
            isPodcastEpisode = record.episodeId != null,
        )
    }

    fun isActiveOrQueued(storageItemId: String): Boolean = synchronized(lock) { queue.contains(storageItemId) }

    // MARK: - Fortsetzen / Kontowechsel

    /**
     * Wartende Downloads des aktiven Kontos fortsetzen: neues Netz, erneute Anmeldung, Kontowechsel, App-Start.
     * [resetAttempts] gibt gescheiterten Einträgen wieder alle Versuche.
     */
    fun resumeQueue(resetAttempts: Boolean = true) {
        if (!::appContext.isInitialized) return
        val hasWork = synchronized(lock) {
            suspendedForAccountSwitch = false
            if (resetAttempts) queue.updateQueued { if (it.attempts == 0) it else it.copy(attempts = 0) }
            !queue.isIdle
        }
        publishState()
        if (hasWork) enqueueWorker()
    }

    /** Vor einem Kontowechsel: laufenden Download anhalten. Er bleibt mit seinem Teilstand für sein Konto stehen. */
    fun pauseForAccountSwitch() {
        synchronized(lock) { suspendedForAccountSwitch = true }
        activeClient?.cancelInFlightDownloads()
        activeJob?.cancel()
    }

    /** Konto entfernt: seine wartenden Downloads samt Teilständen verwerfen. */
    fun discardQueuedDownloads(accountKey: String) {
        val removed = synchronized(lock) {
            val waiting = queue.removeQueuedWhere { it.accountKey == accountKey }.map { it.storageItemId }
            queue.active?.takeIf { it.accountKey == accountKey }?.let { userCancelled.add(it.storageItemId); discardAfterCancel.add(it.storageItemId) }
            waiting
        }
        if (synchronized(lock) { queue.activeId in discardAfterCancel }) {
            activeClient?.cancelInFlightDownloads()
            activeJob?.cancel()
        }
        removed.forEach { deletePartialDownload(it) }
        persistQueue()
        publishState()
    }

    /** Aktive Läufe, deren Teilstand nach dem Abbruch weg soll (Konto entfernt); nur unter [lock]. */
    private val discardAfterCancel = HashSet<String>()

    /** Nur einen unfertigen Ordner löschen — ein fertiger Download (Manifest vorhanden) bleibt. */
    private fun deletePartialDownload(itemId: String) {
        val dir = existingDownloadFolder(itemId) ?: return
        if (AbsDownloadManifest.load(dir) == null) dir.deleteRecursively()
    }

    /** Nur Android: Downloads nur über WLAN (nicht getaktetes Netz) laden. Gilt auch für von Hand gestartete. */
    var downloadOnlyOnWiFi: Boolean
        get() = Prefs.bool(Keys.downloadOnlyOnWiFi)
        set(value) {
            Prefs.setBool(Keys.downloadOnlyOnWiFi, value)
            // Bedingung gilt je WorkManager-Auftrag — einen laufenden mit der neuen ersetzen (Teilstand bleibt).
            if (::appContext.isInitialized && synchronized(lock) { !queue.isIdle }) enqueueWorker(replaceRunning = true)
        }

    // MARK: - Smart-Download-Einstellungen (iOS: AppModel `smartDownloadOnWiFi` / `…RemoveWhenFinished`)

    var smartDownloadOnWiFi: Boolean
        get() = Prefs.bool(Keys.smartDlAutoWifi)
        set(value) = Prefs.setBool(Keys.smartDlAutoWifi, value)

    var smartDownloadRemoveWhenFinished: Boolean
        get() = Prefs.bool(Keys.smartDlRemoveWhenFinished)
        set(value) = Prefs.setBool(Keys.smartDlRemoveWhenFinished, value)

    /**
     * iOS: `removeLocalDownloadIfFinishedSetting` — Dateien eines fertig gehörten Titels entfernen, wenn
     * „Remove when finished“ aktiv ist. `true`, wenn gelöscht wurde (Aufrufer: Download-Liste + Regale).
     */
    fun removeLocalDownloadIfFinishedSetting(storageItemId: String, isDownloaded: Boolean): Boolean {
        if (!smartDownloadRemoveWhenFinished || !isDownloaded) return false
        cancel(storageItemId)
        deleteDownload(storageItemId)
        return true
    }

    // MARK: - Offline-Stubs aus Manifesten

    /** Ein fertiger Download auf der Platte. */
    data class OfflineDownload(val storageItemId: String, val folder: File, val manifest: AbsDownloadManifest)

    /** Alle `download.json` unter `Downloads/<id>` (unvollständige Ordner ohne Manifest zählen nicht). */
    fun scanDownloads(): List<OfflineDownload> =
        downloadsRoot().listFiles()?.filter { it.isDirectory }?.mapNotNull { dir ->
            AbsDownloadManifest.load(dir)?.let { OfflineDownload(dir.name, dir, it) }
        }?.sortedBy { it.storageItemId }.orEmpty()

    /** iOS: Basis für `loadDownloadedItemIdsForActiveAccount` — vorhandene Speicher-IDs auf der Platte. */
    fun scanDownloadedStorageIds(): Set<String> = scanDownloads().mapTo(LinkedHashSet()) { it.storageItemId }

    /**
     * iOS: `downloadedRowsForCarPlay()` — Hörbuch-Stubs per `ABSBook.fromDownloadManifest`, Folgen als
     * `ABSPodcastEpisodeListItem`; nach Speicher-ID sortiert, gefiltert auf den aktiven Account.
     */
    fun downloadedRows(
        storageIds: Collection<String>? = null,
        belongsToActiveAccount: (AbsDownloadManifest) -> Boolean = { true },
    ): List<AbsStartShelfMergedRow> {
        val wanted = storageIds?.toSet()
        return scanDownloads()
            .filter { wanted == null || it.storageItemId in wanted }
            .filter { belongsToActiveAccount(it.manifest) }
            .map { offlineRow(it.manifest) }
    }

    /** Stub-Zeile aus einem Manifest. */
    fun offlineRow(manifest: AbsDownloadManifest): AbsStartShelfMergedRow {
        val ep = manifest.episodeId.trimmedOrEmpty()
        if (ep.isEmpty()) return AbsStartShelfMergedRow.Book(AbsBook.fromDownloadManifest(manifest))
        val title = manifest.displayTitle.trimmedOrEmpty()
        val show = manifest.displayAuthor.trimmedOrEmpty()
        return AbsStartShelfMergedRow.PodcastEpisode(
            AbsPodcastEpisodeListItem(
                libraryItemId = manifest.libraryItemId,
                libraryId = manifest.libraryId,
                episodeId = ep,
                episodeTitle = title.ifEmpty { tr("Episode") },
                showTitle = show,
                authorLine = show,
                duration = manifest.totalDuration ?: 0.0,
                publishedAt = null,
            ),
        )
    }

    /** iOS: `resolvedLocalDownloadForPlayback(book:)` — Ordner + Item-/Folgen-ID (Ordner kann ≠ `book.id` sein). */
    data class LocalPlaybackDownload(val root: File, val libraryItemId: String, val episodeId: String?)

    fun resolvedLocalDownloadForPlayback(book: AbsBook, downloadedIds: Collection<String>): LocalPlaybackDownload? {
        if (book.id in downloadedIds) {
            val root = downloadFolder(book.id)
            val manifest = AbsDownloadManifest.load(root)
            val ep = manifest?.episodeId.trimmedOrEmpty()
            return LocalPlaybackDownload(root, manifest?.libraryItemId ?: book.id, ep.ifEmpty { null })
        }
        for (storageId in downloadedIds) {
            val root = existingDownloadFolder(storageId) ?: continue
            val manifest = AbsDownloadManifest.load(root) ?: continue
            if (manifest.libraryItemId != book.id) continue
            val ep = manifest.episodeId.trimmedOrEmpty()
            return LocalPlaybackDownload(root, manifest.libraryItemId, ep.ifEmpty { null })
        }
        return null
    }

    /** iOS: `localDownloadRoot(for:)`. */
    fun localDownloadRoot(itemId: String, downloadedIds: Collection<String>): File? =
        if (itemId in downloadedIds) downloadFolder(itemId) else null

    // MARK: - Worker-Lauf

    private fun enqueueWorker(replaceRunning: Boolean = false) {
        // Ein laufender Worker holt sich neue Einträge selbst; `running` fällt unter demselben Lock wie sein
        // letztes `takeNext`, ein neuer Eintrag kann also nicht dazwischen verloren gehen.
        if (!replaceRunning && synchronized(lock) { running }) return
        val network = if (downloadOnlyOnWiFi) NetworkType.UNMETERED else NetworkType.CONNECTED
        val request = OneTimeWorkRequestBuilder<DownloadWorker>()
            .setConstraints(Constraints.Builder().setRequiredNetworkType(network).build())
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, RETRY_BACKOFF_SECONDS, TimeUnit.SECONDS)
            .build()
        // REPLACE: ein Auftrag, der nur noch seine Wartezeit absitzt, soll sofort neu starten.
        WorkManager.getInstance(ctx()).enqueueUniqueWork(WORK_NAME, ExistingWorkPolicy.REPLACE, request)
    }

    /** Titel des aktiven Downloads für die Benachrichtigung. */
    internal fun activeTitle(): String? = synchronized(lock) { queue.active?.title }

    /**
     * Arbeitet die Queue des aktiven Kontos ab (iOS: `startNextQueuedDownload`-Kette). Wird der Worker vom System
     * gestoppt, bleibt der aktive Eintrag für die Wiederaufnahme vorn. Vorübergehend gescheiterte Einträge bleiben
     * ebenfalls stehen; `true` = der Worker soll es später noch einmal versuchen.
     */
    internal suspend fun runQueue(): Boolean = runMutex.withLock {
        try {
            runQueueLocked()
        } finally {
            synchronized(lock) { running = false }
        }
    }

    private suspend fun runQueueLocked(): Boolean = coroutineScope {
        val deferredIds = HashSet<String>()
        while (true) {
            val account = host?.activeAccountKey
            val entry = synchronized(lock) {
                val next = if (suspendedForAccountSwitch || account == null) {
                    null
                } else {
                    queue.takeNext { it.storageItemId !in deferredIds && it.belongsTo(account) }
                }
                running = next != null
                next
            } ?: break
            _activeItemId.value = entry.storageItemId
            _progress.value = 0.0
            publishState()
            var failure: Throwable? = null
            val job = async { runDownload(entry) { failure = it } }
            activeJob = job
            val outcome = try {
                job.await()
            } catch (e: CancellationException) {
                if (!currentCoroutineContext().isActive) {
                    // Worker gestoppt (Constraints, System): Eintrag bleibt, WIP sichert den Stand.
                    synchronized(lock) { queue.requeueActiveAtFront(::withoutPlaySession) }
                    clearActive()
                    persistQueue()
                    publishState()
                    throw e
                }
                Outcome.Interrupted
            }
            val cancelledByUser = synchronized(lock) { userCancelled.remove(entry.storageItemId) }
            val discard = synchronized(lock) { discardAfterCancel.remove(entry.storageItemId) }
            val accountKey = entry.accountKey ?: account
            when {
                outcome == Outcome.Success -> {
                    finishActive()
                    _progress.value = 1.0
                    _completedDownloadCount.value += 1
                    notifyFinished(entry.storageItemId, true, accountKey)
                }
                cancelledByUser -> {
                    finishActive()
                    if (discard) deletePartialDownload(entry.storageItemId)
                }
                outcome == Outcome.Interrupted -> {
                    // Kontowechsel oder fremder Abbruch: Eintrag wartet mit seinem Teilstand weiter.
                    synchronized(lock) { queue.requeueActiveAtFront(::withoutPlaySession) }
                    deferredIds.add(entry.storageItemId)
                }
                outcome == Outcome.NeedsSignIn -> {
                    // Der Anmelde-Dialog steht schon; nach der Anmeldung geht es über [resumeQueue] weiter.
                    synchronized(lock) {
                        queue.requeueActiveAtFront(::withoutPlaySession)
                        running = false
                    }
                    clearActive()
                    persistQueue()
                    publishState()
                    return@coroutineScope false
                }
                outcome == Outcome.RetryLater && entry.attempts + 1 < MAX_AUTOMATIC_ATTEMPTS -> {
                    synchronized(lock) { queue.requeueActiveAtFront { withoutPlaySession(it).copy(attempts = it.attempts + 1) } }
                    deferredIds.add(entry.storageItemId)
                }
                else -> {
                    // Teilstand nur bei endgültigen Fehlern löschen, sonst setzt der nächste Versuch dort fort.
                    if (outcome == Outcome.Discard) deleteDownload(entry.storageItemId)
                    finishActive()
                    notifyFinished(entry.storageItemId, false, accountKey, failureMessage(failure))
                }
            }
            clearActive(resetProgress = outcome != Outcome.Success)
            persistQueue()
            publishState()
        }
        synchronized(lock) {
            !suspendedForAccountSwitch && queue.snapshot().any { it.storageItemId in deferredIds && it.belongsTo(host?.activeAccountKey) }
        }
    }

    private fun finishActive() = synchronized(lock) { queue.finishActive() }

    private fun clearActive(resetProgress: Boolean = true) {
        activeJob = null
        activeClient = null
        _activeItemId.value = null
        if (resetProgress) _progress.value = 0.0
    }

    /** Eine Wiederholung darf die (dann geschlossene) Play-Session des ersten Versuchs nicht mehr benutzen. */
    private fun withoutPlaySession(record: QueuedDownloadRecord): QueuedDownloadRecord =
        record.copy(reusePlaySessionId = null, reusePlaySessionTracks = null)

    private fun failureMessage(error: Throwable?): String = when (error) {
        is DownloadStorageException -> DownloadStorage.message(
            Formatter.formatFileSize(ctx(), error.neededBytes),
            Formatter.formatFileSize(ctx(), error.freeBytes),
        )
        else -> tr("Download failed.")
    }

    private fun notifyFinished(storageItemId: String, ok: Boolean, accountKey: String?, message: String? = null) {
        runCatching { host?.onDownloadFinished(storageItemId, ok, accountKey, message) }
        _completions.tryEmit(DownloadCompletion(storageItemId, ok))
    }

    /**
     * [Interrupted]: abgebrochen (Nutzer, Kontowechsel). [RetryLater]/[NeedsSignIn]: Eintrag und Teilstand bleiben.
     * [KeepPartial]: Fehler melden, fertige Tracks + WIP bleiben. [Discard]: endgültig, Teilstand löschen.
     */
    internal enum class Outcome { Success, Interrupted, RetryLater, NeedsSignIn, KeepPartial, Discard }

    /** Aufgelöste Tracks + Session für einen Lauf (iOS: `DownloadTrackResolution`). */
    private data class TrackResolution(
        val book: AbsBook,
        val tracks: List<AbsAudioTrack>,
        val streamSessionId: String,
        val ownsPlaySession: Boolean,
        val serverSession: AbsPlaySession?,
    )

    /** iOS: `resolveDownloadTracks` — Bücher direkt per `ino`, sonst / Podcasts über eine Play-Session. */
    private suspend fun resolveDownloadTracks(client: AbsApiClient, record: QueuedDownloadRecord): TrackResolution {
        val episodeId = record.episodeId
        val isPodcastEpisode = episodeId != null
        var workingBook = record.book
        var sorted = workingBook.media.tracks.orEmpty().sortedBy { it.index }
        val reuseSid = record.reusePlaySessionId?.swiftTrim()?.ifEmpty { null }
        if (reuseSid != null) {
            val reused = record.reusePlaySessionTracks.orEmpty().sortedBy { it.index }
            if (reused.isNotEmpty()) return TrackResolution(workingBook, reused, reuseSid, false, null)
            // Parallele Session ohne Track-Liste: bei Podcast kein zweites `POST …/play`.
            if (isPodcastEpisode) throw PlaybackNoTracksException()
        }
        if (!isPodcastEpisode && sorted.isEmpty()) {
            workingBook = client.item(workingBook.id, expanded = true)
            sorted = workingBook.media.tracks.orEmpty().sortedBy { it.index }
        }
        if (isPodcastEpisode) {
            val session = client.startPlaySession(workingBook.id, episodeId, PlaybackController.stableDeviceId(), PlaybackController.appVersion())
            val sessionTracks = session.audioTracks.orEmpty().sortedBy { it.index }
            if (sessionTracks.isEmpty()) throw PlaybackNoTracksException()
            return TrackResolution(workingBook, sessionTracks, session.id, true, session)
        }
        if (sorted.isNotEmpty() && sorted.all { !it.ino.isNullOrBlank() }) {
            return TrackResolution(workingBook, sorted, "", false, null)
        }
        val session = client.startPlaySession(workingBook.id, null, PlaybackController.stableDeviceId(), PlaybackController.appVersion())
        val sessionTracks = session.audioTracks.orEmpty().sortedBy { it.index }
        val tracks = sessionTracks.ifEmpty { sorted }
        if (tracks.isEmpty()) throw PlaybackNoTracksException()
        return TrackResolution(workingBook, tracks, session.id, true, session)
    }

    /** Ordner vorbereiten: WIP-Stand übernehmen oder Reste löschen (iOS: Disk-I/O off-Main). */
    private fun prepareFolder(id: String, episodeId: String?): Pair<File, Set<Int>> {
        val root = downloadsRoot().apply { mkdirs() }
        val itemDir = File(root, id)
        var resume = emptySet<Int>()
        if (itemDir.exists() && AbsDownloadManifest.load(itemDir) == null) {
            val wip = loadWip(itemDir)
            if (wip != null && wip.storageItemId == id && (wip.episodeId ?: "") == (episodeId ?: "") &&
                wip.completedTrackIndexes.isNotEmpty()
            ) {
                resume = wip.completedTrackIndexes.toSet()
            } else {
                itemDir.deleteRecursively()
            }
        } else if (itemDir.exists()) {
            itemDir.deleteRecursively()
        }
        itemDir.mkdirs()
        return itemDir to resume
    }

    private fun loadWip(folder: File): DownloadWip? =
        runCatching { AbsJson.decoder.decodeFromString(DownloadWip.serializer(), File(folder, DownloadWip.FILENAME).readText()) }.getOrNull()

    private fun saveWip(wip: DownloadWip, folder: File) {
        runCatching {
            val tmp = File(folder, DownloadWip.FILENAME + ".tmp")
            tmp.writeText(AbsJson.encoder.encodeToString(DownloadWip.serializer(), wip))
            tmp.renameTo(File(folder, DownloadWip.FILENAME))
        }
    }

    /**
     * Player lädt gerade dieselbe Folge: dessen Session mitbenutzen (ein zweites `POST …/play` beendet die
     * Wiedergabe). Beim ersten Lauf steht sie im Eintrag, bei einer Wiederholung neu ermitteln.
     */
    private suspend fun withCurrentPlaySession(record: QueuedDownloadRecord): QueuedDownloadRecord {
        if (record.reusePlaySessionId != null) return record
        return withContext(Dispatchers.Main) {
            val player = PlaybackController.sharedOrNull() ?: return@withContext record
            val reuse = player.playSessionIdForReuseWhenDownloadingSameItem(record.book.id, record.episodeId) ?: return@withContext record
            record.copy(reusePlaySessionId = reuse, reusePlaySessionTracks = player.audioTracksForActiveSessionReuse()?.ifEmpty { null })
        }
    }

    /** iOS: `runDownload` — ein Lauf; Fehler → [DownloadFailurePolicy], Abbruch → [CancellationException]. */
    private suspend fun runDownload(queued: QueuedDownloadRecord, onFailure: (Throwable) -> Unit): Outcome {
        val id = queued.storageItemId
        // Ohne Login kein Fehler: der Eintrag wartet auf die Anmeldung.
        val client = host?.apiClient ?: return Outcome.NeedsSignIn
        activeClient = client
        var ownsPlaySession = false
        var streamSessionId = ""
        try {
            val (folder, resumeCompletedInitial) = withContext(Dispatchers.IO) { prepareFolder(id, queued.episodeId) }
            val resumeCompleted = resumeCompletedInitial.toMutableSet()
            val record = withCurrentPlaySession(queued)
            val resolved = resolveDownloadTracks(client, record)
            val downloadBook = resolved.book
            val sorted = resolved.tracks
            streamSessionId = resolved.streamSessionId
            ownsPlaySession = resolved.ownsPlaySession

            val weights = DownloadProgressWeights.weights(sorted)
            val sumW = DownloadProgressWeights.sum(weights)
            var doneW = sorted.indices.filter { sorted[it].index in resumeCompleted }.sumOf { weights[it] }
            var savedAudioExtension: String? = null
            var wip = DownloadWip(id, downloadBook.id, record.episodeId, resumeCompleted.sorted())
            DownloadStorage.neededBytes(sorted, resumeCompleted, downloadBook.media.size)?.let { needed ->
                val free = withContext(Dispatchers.IO) { folder.usableSpace }
                if (!DownloadStorage.fits(needed, free)) throw DownloadStorageException(needed, free)
            }

            for ((i, tr) in sorted.withIndex()) {
                currentCoroutineContext().ensureActive()
                if (tr.index in resumeCompleted) {
                    _progress.value = minOf(1.0, doneW / sumW)
                    continue
                }
                _progress.value = doneW / sumW
                val suggested = File(folder, PlaybackController.trackFilename(tr.index))
                val trackWeight = weights[i]
                val baseDoneW = doneW
                var lastEmit = 0L
                val sink: (Double) -> Unit = { fraction ->
                    val now = System.currentTimeMillis()
                    if (now - lastEmit >= INTRA_TRACK_EMIT_INTERVAL_MS) {
                        lastEmit = now
                        _progress.value = DownloadProgressWeights.fraction(baseDoneW, trackWeight, fraction, sumW)
                    }
                }
                val ino = tr.ino
                val url = if (!ino.isNullOrEmpty()) {
                    client.itemFileDownloadURL(downloadBook.id, ino)
                } else {
                    if (streamSessionId.isEmpty()) throw PlaybackNoTracksException()
                    client.publicStreamURL(streamSessionId, tr.index)
                }
                val finalFile = client.downloadAuthenticatedFile(url, suggested, TRACK_DOWNLOAD_MAX_ATTEMPTS, sink)
                if (savedAudioExtension == null) savedAudioExtension = finalFile.extension.lowercase()
                doneW += weights[i]
                _progress.value = minOf(1.0, doneW / sumW)
                resumeCompleted.add(tr.index)
                wip = wip.copy(completedTrackIndexes = resumeCompleted.sorted())
                withContext(Dispatchers.IO) { saveWip(wip, folder) }
            }

            if (savedAudioExtension == null) {
                sorted.firstOrNull()?.let { first ->
                    PlaybackController.resolvedLocalTrackFile(folder, first.index, null)?.extension?.lowercase()
                        ?.takeIf { it.isNotEmpty() }?.let { savedAudioExtension = it }
                }
            }
            val serverSession = resolved.serverSession
            val totalDur = serverSession?.duration?.takeIf { it > 0 } ?: downloadBook.media.duration?.takeIf { it > 0 }
            val chapterSource: List<AbsChapter>? = downloadBook.media.chapters?.takeIf { it.isNotEmpty() }
                ?: serverSession?.chapters?.takeIf { it.isNotEmpty() }
                ?: serverSession?.libraryItem?.media?.chapters?.takeIf { it.isNotEmpty() }
            // Untertitel neben den Audiodateien gleich mitnehmen, damit das Mitlesen auch offline geht.
            SubtitleLibrary.fetch(client, downloadBook.id, record.episodeId, folder, downloadBook.media.metadata.language)
            val manifest = AbsDownloadManifest(
                format = 1,
                libraryItemId = downloadBook.id,
                episodeId = record.episodeId,
                libraryId = downloadBook.libraryId,
                displayTitle = downloadBook.displayTitle,
                displayAuthor = downloadBook.displayAuthors,
                playSessionId = streamSessionId,
                savedAtEpoch = System.currentTimeMillis() / 1000.0,
                audioFileExtension = savedAudioExtension,
                totalDuration = totalDur,
                tracks = sorted.map { AbsDownloadManifest.Track(it.index, it.startOffset, it.duration, it.title) },
                chapters = chapterSource?.map { AbsDownloadManifest.Chapter.from(it) },
            )
            withContext(Dispatchers.IO) {
                try {
                    manifest.write(folder)
                } catch (e: Exception) {
                    throw DownloadManifestWriteException(e)
                }
                File(folder, DownloadWip.FILENAME).delete()
            }
            if (ownsPlaySession) runCatching { client.closePlaySession(streamSessionId) }
            return Outcome.Success
        } catch (e: CancellationException) {
            if (ownsPlaySession && streamSessionId.isNotEmpty()) closeQuietly(client, streamSessionId)
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "download $id failed: ${e.message}")
            if (ownsPlaySession && streamSessionId.isNotEmpty()) closeQuietly(client, streamSessionId)
            // OkHttp-Abbruch (`cancelInFlightDownloads`) ≙ `URLError.cancelled` → unterbrochen, nicht fehlgeschlagen.
            if (e is java.io.IOException && e.message == "Canceled") return Outcome.Interrupted
            val error = if (DownloadStorage.isStorageFull(e)) storageFull(queued, e) else e
            onFailure(error)
            return DownloadFailurePolicy.outcome(error)
        }
    }

    /** Speicher lief während des Ladens voll: mit derselben Meldung enden wie die Prüfung vorab. */
    private fun storageFull(record: QueuedDownloadRecord, error: Throwable): Throwable {
        if (error is DownloadStorageException) return error
        val needed = DownloadStorage.neededBytes(record.book.media.tracks.orEmpty(), emptySet(), record.book.media.size) ?: return error
        return DownloadStorageException(needed, downloadsRoot().usableSpace)
    }

    /** Session-Close nach Abbruch/Fehler darf den beendeten Lauf überleben (iOS: `try? await …close`). */
    private val closeScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private fun closeQuietly(client: AbsApiClient, sessionId: String) {
        closeScope.launch { runCatching { client.closePlaySession(sessionId) } }
    }

    // MARK: - Persistenz / Zustand

    private fun publishState() {
        // Einträge anderer Konten warten unsichtbar, bis ihr Konto wieder aktiv ist.
        val account = host?.activeAccountKey
        _queuedItemIds.value = synchronized(lock) {
            queue.snapshot().filter { it.storageItemId != queue.activeId && it.belongsTo(account) }.map { it.storageItemId }
        }
    }

    private val recordsSerializer = ListSerializer(QueuedDownloadRecord.serializer())

    private fun queueFile(): File = File(ctx().filesDir, QUEUE_FILE)

    private fun persistQueue() {
        if (!::appContext.isInitialized) return
        val snapshot = synchronized(lock) { queue.snapshot() }
        runCatching {
            val f = queueFile()
            if (snapshot.isEmpty()) {
                f.delete()
            } else {
                val tmp = File(f.parentFile, "$QUEUE_FILE.tmp")
                tmp.writeText(AbsJson.encoder.encodeToString(recordsSerializer, snapshot))
                if (!tmp.renameTo(f)) {
                    tmp.copyTo(f, overwrite = true)
                    tmp.delete()
                }
            }
        }.onFailure { Log.w(TAG, "persist queue failed: ${it.message}") }
    }

    private fun loadPersistedQueue(): List<QueuedDownloadRecord> =
        runCatching { AbsJson.decoder.decodeFromString(recordsSerializer, queueFile().readText()) }.getOrDefault(emptyList())
}

/** `download.json` ließ sich nicht schreiben. */
internal class DownloadManifestWriteException(cause: Throwable) : java.io.IOException("Download manifest write failed: ${cause.message}", cause)

/** Zu wenig freier Speicher (Prüfung vorab oder während des Ladens). */
internal class DownloadStorageException(val neededBytes: Long, val freeBytes: Long) :
    java.io.IOException("Not enough storage: needs $neededBytes, free $freeBytes")

/** Speicherprüfung vor dem Laden (iOS: gleiche Regel und Meldung in `DownloadManager`). */
object DownloadStorage {
    /** Luft für Manifest, Datenbank und System — ganz voll soll ein Download das Gerät nie machen. */
    private const val RESERVE_BYTES = 50L * 1024 * 1024

    /**
     * Noch zu ladende Bytes: Summe der offenen Tracks; ohne Größe je Track die Gesamtgröße, anteilig nach
     * Spieldauer der offenen Tracks. `null`, wenn der Server keine Größe nennt.
     */
    fun neededBytes(tracks: List<AbsAudioTrack>, completedIndexes: Set<Int>, totalSize: Long?): Long? {
        val open = tracks.filter { it.index !in completedIndexes }
        if (tracks.isNotEmpty() && open.isEmpty()) return 0
        if (open.isNotEmpty() && open.all { (it.sizeBytes ?: 0) > 0 }) return open.sumOf { it.sizeBytes ?: 0 }
        val total = totalSize?.takeIf { it > 0 } ?: return null
        val all = tracks.sumOf { it.duration.coerceAtLeast(0.0) }
        if (completedIndexes.isEmpty() || all <= 0) return total
        return (total * (open.sumOf { it.duration.coerceAtLeast(0.0) } / all)).toLong()
    }

    fun fits(neededBytes: Long, freeBytes: Long): Boolean = neededBytes == 0L || neededBytes + RESERVE_BYTES <= freeBytes

    fun message(needed: String, free: String): String = tr("Not enough storage. This download needs %1\$s, %2\$s is free.", needed, free)

    /** „No space left on device“ — Linux meldet das als `ENOSPC` in einer beliebig verpackten IOException. */
    fun isStorageFull(error: Throwable): Boolean = error is DownloadStorageException ||
        generateSequence(error) { it.cause }.take(5).any { it.message?.contains("ENOSPC") == true || it.message?.contains("No space left") == true }
}

/**
 * Was ein fehlgeschlagener Download hinterlässt (iOS: gleiche Regel in `DownloadManager`): Netz- und
 * Serverfehler (IO, 5xx, 408, 429) laufen später von selbst weiter, 401 nach der Anmeldung. Nur endgültige
 * Fehler (403, 404, 410, kein Track) löschen den Teilstand; alles andere meldet einen Fehler und behält ihn.
 */
object DownloadFailurePolicy {
    internal fun outcome(error: Throwable): DownloadManager.Outcome = when (error) {
        is PlaybackNoTracksException -> DownloadManager.Outcome.Discard
        is AbsApiError.Unauthorized -> DownloadManager.Outcome.NeedsSignIn
        is AbsApiError.HttpStatus -> when {
            error.code == 401 -> DownloadManager.Outcome.NeedsSignIn
            error.code == 403 || error.code == 404 || error.code == 410 -> DownloadManager.Outcome.Discard
            error.code >= 500 || error.code == 408 || error.code == 429 -> DownloadManager.Outcome.RetryLater
            else -> DownloadManager.Outcome.KeepPartial
        }
        is DownloadStorageException, is DownloadManifestWriteException -> DownloadManager.Outcome.KeepPartial
        is java.io.IOException -> if (DownloadStorage.isStorageFull(error)) DownloadManager.Outcome.KeepPartial else DownloadManager.Outcome.RetryLater
        else -> DownloadManager.Outcome.KeepPartial
    }

    /** Bleiben fertige Tracks und `download-wip.json` liegen? */
    fun keepsPartialDownload(error: Throwable): Boolean = outcome(error) != DownloadManager.Outcome.Discard
}
