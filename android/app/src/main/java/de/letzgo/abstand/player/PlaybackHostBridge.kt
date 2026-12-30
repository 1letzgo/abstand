package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.AbsProgressPatch
import de.letzgo.abstand.data.AbsUserMediaProgress
import de.letzgo.abstand.data.swiftTrim
import de.letzgo.abstand.downloads.DownloadManager
import de.letzgo.abstand.l10n.tr
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * iOS: Player-Verdrahtung in `AppModel` (`player.onPlaybackTick`, `onLocalPlaybackWithoutSessionSync`,
 * `onAudiobookPlaybackCompleted`, `onPodcastEpisodePlaybackCompleted`) samt
 * `recordActivePlaybackProgressLocally`, `syncLocalDownloadedPlaybackToServer`,
 * `handleSmartDownloadPlaybackTick` und den Offline-Hörsekunden.
 *
 * Der Integrator erzeugt ihn einmal mit seinem [PlaybackHost]: `PlaybackHostBridge(controller, host).attach()`.
 */
class PlaybackHostBridge(
    private val player: PlaybackController,
    private val host: PlaybackHost,
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val periodicProgress = PeriodicProgressGate()
    private val smartDownload = SmartDownloadTracker(clockMillis)

    fun attach() {
        player.onPlaybackTick = {
            handleSmartDownloadPlaybackTick()
            maybeRecordActivePlaybackProgressPeriodically()
        }
        player.onLocalPlaybackWithoutSessionSync = { snapshot -> syncLocalDownloadedPlaybackToServer(snapshot) }
        player.listeningStorageKey = { host.offlineListeningStorageKey }
        player.onUndeliveredListening = { snapshot ->
            OfflineListeningStore.add(snapshot, snapshot.storageKey ?: host.offlineListeningStorageKey)
        }
        player.onServerRequestFailed = {
            // Die Stelle gehört ab jetzt zum Ungesendeten, auch wenn die App gleich beendet wird.
            if (!host.isClearingSessionState) recordActivePlaybackProgressLocally(markPendingServerSync = true)
            host.verifyServerReachable()
        }
        player.resolveStartPosition = host::resolvedStartPosition
        player.newerServerPosition = host::newerServerPosition
        player.onAudiobookPlaybackCompleted = {
            val bookId = player.activeBook.value?.id
            if (bookId != null && player.activePlaybackEpisodeId.value == null) {
                scope.launch { host.handlePlaybackCompleted(bookId, null) }
            }
        }
        player.onPodcastEpisodePlaybackCompleted = {
            val bookId = player.activeBook.value?.id
            val ep = player.activePlaybackEpisodeId.value
            if (bookId != null && ep != null) scope.launch { host.handlePlaybackCompleted(bookId, ep) }
        }
    }

    /** iOS: `activePlaybackProgressLookupKey()` — `libraryItemId` bzw. `libraryItemId-episodeId`. */
    fun activePlaybackProgressLookupKey(): String? {
        val book = player.activeBook.value ?: return null
        val ep = player.activePlaybackEpisodeId.value?.swiftTrim() ?: ""
        if (ep.isEmpty()) return book.id
        return podcastEpisodeForActivePlayback()?.progressLookupKey ?: "${book.id}-$ep"
    }

    /** iOS: `podcastEpisodeForSmartDownloadFromActivePlayback` — Listen-Zeile oder synthetische Zeile. */
    fun podcastEpisodeForActivePlayback(): AbsPodcastEpisodeListItem? {
        val book = player.activeBook.value ?: return null
        val ep = player.activePlaybackEpisodeId.value?.swiftTrim() ?: ""
        if (ep.isEmpty()) return null
        host.podcastEpisode(book.id, ep)?.let { return it }
        val epTitle = book.displayTitle.swiftTrim()
        val authors = book.displayAuthors.swiftTrim()
        return AbsPodcastEpisodeListItem(
            libraryItemId = book.id,
            libraryId = book.libraryId,
            episodeId = ep,
            episodeTitle = epTitle.ifEmpty { tr("Episode") },
            showTitle = tr("Podcast"),
            authorLine = authors.ifEmpty { tr("Podcast") },
            duration = book.media.duration ?: 0.0,
            publishedAt = null,
        )
    }

    /** iOS: `offlineStorageIdForActivePlayback` — Ordnername des laufenden Titels. */
    fun offlineStorageIdForActivePlayback(): String? {
        val book = player.activeBook.value ?: return null
        val ep = player.activePlaybackEpisodeId.value?.swiftTrim() ?: ""
        if (ep.isEmpty()) return book.id
        val episode = podcastEpisodeForActivePlayback() ?: return "${book.id}-$ep".replace("/", "_")
        return DownloadManager.podcastEpisodeOfflineStorageId(episode)
    }

    /**
     * iOS: `recordActivePlaybackProgressLocally(markPendingServerSync:)` — aktuelle Position als
     * Fortschrittszeile an den Host. `null` = nur markieren, wenn keine Play-Session synct.
     */
    fun recordActivePlaybackProgressLocally(markPendingServerSync: Boolean? = null) {
        val book = player.activeBook.value ?: return
        val dur = player.totalDuration.value
        if (dur <= 0 || !player.hasLoadedPosition) return
        val key = activePlaybackProgressLookupKey() ?: return
        val ep = player.activePlaybackEpisodeId.value?.swiftTrim()?.ifEmpty { null }
        val position = player.globalPosition.value
        val p = optimisticProgress(host.progress(key), book.id, ep, position, dur, clockMillis())
        host.upsertProgress(p, markPendingServerSync ?: !player.isRemotePlaySessionActive)
        periodicProgress.noteRecorded(gateKey(book.id), position)
    }

    /** Billiger Titel-Schlüssel fürs Gate (ohne Folgen-Lookup, läuft auch im Leerlauf-Tick). */
    private fun gateKey(bookId: String): String = "$bookId|${player.activePlaybackEpisodeId.value?.swiftTrim().orEmpty()}"

    /**
     * iOS: `maybeRecordActivePlaybackProgressPeriodically` — dort feuert der Zeitbeobachter nur, solange
     * die Zeit läuft. Der Android-Tick läuft auch pausiert weiter (`IDLE_TICK_INTERVAL_MS`), daher hier
     * nur schreiben, wenn gespielt wird oder sich die Position seit dem letzten Schreiben geändert hat —
     * sonst überschreibt die pausierte lokale Zeile alle 5 s mit `lastUpdate = jetzt` neuere Server-Stände.
     */
    private fun maybeRecordActivePlaybackProgressPeriodically() {
        val book = player.activeBook.value ?: return
        if (player.totalDuration.value <= 0) return
        val key = gateKey(book.id)
        if (!periodicProgress.shouldRecord(clockMillis(), player.isPlaying.value, key, player.globalPosition.value)) return
        recordActivePlaybackProgressLocally()
    }

    /**
     * iOS: `syncLocalDownloadedPlaybackToServer(_:)` — lokal sichern, dann Position und Hörzeit senden. Titel und
     * Werte kommen explizit aus dem [snapshot] — beim Abriss ist der Player schon geleert.
     */
    suspend fun syncLocalDownloadedPlaybackToServer(snapshot: PlaybackController.LocalPlaybackSyncSnapshot) {
        // Session wird gerade geleert: Rest-Hörzeit und Position hat `parkLocalPlaybackBeforeSessionClear`
        // vorher im alten Account-Scope abgelegt — hier nichts in den halb geleerten Zustand schreiben.
        if (host.isClearingSessionState) return
        val itemId = snapshot.libraryItemId.swiftTrim()
        if (itemId.isEmpty()) return
        val epRaw = snapshot.episodeId?.swiftTrim().orEmpty()
        val ep = epRaw.ifEmpty { null }
        // Gleicher Trenner wie `progressLookupKey`.
        val progressKey = if (ep == null) itemId else "$itemId-$ep"
        val isStillActive = player.activeBook.value?.id?.swiftTrim() == itemId &&
            player.activePlaybackEpisodeId.value?.swiftTrim().orEmpty() == epRaw
        if (isStillActive) recordActivePlaybackProgressLocally(markPendingServerSync = true)
        // Scope vor dem ersten Suspend festhalten — ein Account-Wechsel währenddessen darf die Sekunden nicht dem
        // neuen Account gutschreiben.
        val storageKey = snapshot.storageKey ?: host.offlineListeningStorageKey
        val epoch = host.accountSessionEpoch
        val dur = if (snapshot.duration > 0) snapshot.duration else if (isStillActive) player.totalDuration.value else 0.0
        val pos = maxOf(0.0, snapshot.position)
        // Erst merken, dann senden: Hörzeit geht auch dann nicht verloren, wenn der Server gleich ausfällt.
        OfflineListeningStore.add(snapshot.copy(position = pos, duration = dur), storageKey)
        val client = host.apiClient
        if (!host.mayUseServerNetwork || !host.isNetworkReachable || client == null || storageKey != host.offlineListeningStorageKey) return
        // Inzwischen läuft für denselben Titel eine Play-Session — die übernimmt die Position.
        if (!(isStillActive && player.isRemotePlaySessionActive) && dur > 0) {
            try {
                client.patchProgress(itemId, ep, AbsProgressPatch(currentTime = pos, duration = dur, progress = (pos / dur).coerceIn(0.0, 1.0)))
                if (isStillActive) player.noteSentPosition(itemId, ep, pos)
                // Pending-Keys sind je Account persistiert — nach einem Wechsel nicht im neuen Set löschen.
                if (epoch == host.accountSessionEpoch && storageKey == host.offlineListeningStorageKey) {
                    host.clearPendingLocalProgressSync(progressKey)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (PlaybackController.isTransientNetworkError(e)) host.verifyServerReachable()
                return
            }
        }
        // Während der Wiedergabe minutenweise, bei Pause oder Titelwechsel sofort.
        if (!isStillActive || !player.isPlaying.value || OfflineListeningStore.load(storageKey).unsentSeconds >= FLUSH_AFTER_SECONDS) {
            flushPendingOfflineListeningTime()
        }
    }

    /**
     * iOS: `parkLocalPlaybackBeforeSessionClear` — vor dem Leeren der Session (Logout, Account-Wechsel) Position und
     * Rest-Hörzeit einer lokalen Wiedergabe ohne Play-Session noch im Scope des alten Accounts sichern.
     */
    fun parkLocalPlaybackBeforeSessionClear() {
        if (player.activeBook.value == null || !player.isPlaybackFromOfflineDownload || player.isRemotePlaySessionActive) return
        recordActivePlaybackProgressLocally(markPendingServerSync = true)
        val snapshot = player.consumePendingListening() ?: return
        OfflineListeningStore.add(snapshot, snapshot.storageKey ?: host.offlineListeningStorageKey)
    }

    /** iOS: `flushPendingOfflineListeningTime` — gespeicherte Offline-Hörzeit nachsenden (Scope vorab festgehalten). */
    suspend fun flushPendingOfflineListeningTime() {
        val client = host.apiClient ?: return
        if (!host.isNetworkReachable || !host.mayUseServerNetwork) return
        val storageKey = host.offlineListeningStorageKey
        val epoch = host.accountSessionEpoch
        host.migrateLegacyOfflineListening()
        OfflineListeningStore.flush(client, storageKey) { host.accountSessionEpoch == epoch && host.apiClient === client }
    }

    /** iOS: `handleSmartDownloadPlaybackTick` — nach ≥ 3 min Wiedergabe im WLAN einmal herunterladen. */
    private fun handleSmartDownloadPlaybackTick() {
        if (host.apiClient == null) {
            smartDownload.reset()
            return
        }
        val book = player.activeBook.value
        val ep = player.activePlaybackEpisodeId.value?.swiftTrim() ?: ""
        val key = book?.let { if (ep.isEmpty()) "audiobook:${it.id}" else "podcast:${it.id}:$ep" }
        val eligible = player.isPlaying.value && host.isNetworkReachable && host.isNetworkUnmetered &&
            !player.isPlaybackFromOfflineDownload
        if (!smartDownload.tick(key, eligible, DownloadManager.smartDownloadOnWiFi)) return
        val storageId = offlineStorageIdForActivePlayback() ?: return
        if (DownloadManager.existingDownloadFolder(storageId)?.let { de.letzgo.abstand.data.AbsDownloadManifest.load(it) } != null) return
        if (DownloadManager.isActiveOrQueued(storageId)) return
        if (ep.isEmpty()) {
            DownloadManager.startDownload(book!!)
        } else {
            val episode = podcastEpisodeForActivePlayback() ?: return
            DownloadManager.startDownloadPodcastEpisode(episode, book?.libraryId)
        }
        host.onSmartDownloadStarted(storageId)
    }

    companion object {
        /** iOS: `periodicPlaybackProgressSaveInterval` (5 s). */
        const val PERIODIC_PROGRESS_SAVE_INTERVAL_MS = 5_000L
        private const val FLUSH_AFTER_SECONDS = 60

        /**
         * iOS: `progressForOptimisticAudiobook` / `…PodcastEpisode` — vorhandene Zeile fortschreiben
         * (Server-ID, eBook-Felder bleiben), `isFinished` zurück auf `false`.
         */
        fun optimisticProgress(
            existing: AbsUserMediaProgress?,
            libraryItemId: String,
            episodeId: String?,
            position: Double,
            duration: Double,
            nowMillis: Long,
        ): AbsUserMediaProgress {
            val dur = maxOf(duration, position, 1.0)
            val progress = (position / dur).coerceIn(0.0, 1.0)
            val lastUpdate = maxOf(nowMillis, (existing?.lastUpdate ?: 0L) + 1)
            return existing?.copy(
                libraryItemId = libraryItemId,
                episodeId = episodeId,
                duration = dur,
                progress = progress,
                currentTime = position,
                isFinished = false,
                lastUpdate = lastUpdate,
            ) ?: AbsUserMediaProgress(
                libraryItemId = libraryItemId,
                episodeId = episodeId,
                duration = dur,
                progress = progress,
                currentTime = position,
                isFinished = false,
                lastUpdate = lastUpdate,
            )
        }
    }
}

/**
 * Taktgeber für das periodische lokale Sichern (iOS: `lastPeriodicPlaybackProgressSaveAt` +
 * `periodicPlaybackProgressSaveInterval`). Zusätzlich zu iOS: pausiert nur bei geänderter Position
 * schreiben, weil der Android-Tick auch ohne Wiedergabe läuft.
 */
class PeriodicProgressGate(
    private val intervalMillis: Long = PlaybackHostBridge.PERIODIC_PROGRESS_SAVE_INTERVAL_MS,
) {
    private var lastSaveAt: Long? = null
    private var lastKey: String? = null
    private var lastPosition: Double? = null

    /** `true`, wenn jetzt periodisch gesichert werden soll (merkt sich den Zeitpunkt). */
    fun shouldRecord(nowMillis: Long, isPlaying: Boolean, key: String, position: Double): Boolean {
        val moved = key != lastKey || lastPosition == null || kotlin.math.abs(position - (lastPosition ?: 0.0)) > POSITION_EPSILON
        if (!isPlaying && !moved) return false
        val last = lastSaveAt
        if (last != null && nowMillis - last < intervalMillis) return false
        lastSaveAt = nowMillis
        return true
    }

    /** Jede lokale Sicherung (auch Pause/Seek) meldet ihre Position, damit pausiert nichts nachgeschrieben wird. */
    fun noteRecorded(key: String, position: Double) {
        lastKey = key
        lastPosition = position
    }

    private companion object {
        const val POSITION_EPSILON = 0.5
    }
}

/**
 * iOS: Zustand von `handleSmartDownloadPlaybackTick` (`smartDlPlaybackKey`, `smartDlAccumulatedSeconds`,
 * `smartDlLastTickAt`, `smartDlFiredForCurrentKey`) — feuert einmal je Titel nach 180 s Wiedergabe.
 */
class SmartDownloadTracker(private val clockMillis: () -> Long = System::currentTimeMillis) {
    private var key: String? = null
    private var accumulatedSeconds = 0.0
    private var lastTickAt: Long? = null
    private var firedForCurrentKey = false

    fun reset() {
        key = null
        lastTickAt = null
    }

    /**
     * @param key Titel-Schlüssel (`null` ohne aktives Medium).
     * @param eligible spielt, WLAN, nicht schon aus Download.
     * @param enabled Einstellung „Smart download on Wi-Fi“.
     * @return `true` genau einmal je Titel, wenn der Download jetzt starten soll.
     */
    fun tick(key: String?, eligible: Boolean, enabled: Boolean): Boolean {
        if (key == null) {
            reset()
            return false
        }
        if (this.key != key) {
            this.key = key
            accumulatedSeconds = 0.0
            lastTickAt = null
            firedForCurrentKey = false
        }
        if (!eligible) {
            lastTickAt = null
            return false
        }
        if (!enabled) return false
        val now = clockMillis()
        val dt = lastTickAt?.let { (now - it) / 1000.0 } ?: 0.0
        lastTickAt = now
        accumulatedSeconds += maxOf(0.0, dt)
        if (accumulatedSeconds < THRESHOLD_SECONDS) return false
        if (firedForCurrentKey) return false
        firedForCurrentKey = true
        return true
    }

    companion object {
        /** iOS: `smartDownloadWiFiListenThresholdSeconds`. */
        const val THRESHOLD_SECONDS = 180.0
    }
}
