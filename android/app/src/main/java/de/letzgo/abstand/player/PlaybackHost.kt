package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsAudioBookmark
import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.data.AbsUserMediaProgress
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow

/**
 * Was der Player-Teil vom App-Zustand braucht (iOS: die Stellen von `AppModel`, die
 * `PlaybackController`-Callbacks bedienen). Implementiert vom Session-/Store-Teil (Integrator) und
 * in [PlaybackHostBridge] mit dem [PlaybackController] verdrahtet.
 */
interface PlaybackHost {
    /** iOS: `AppModel.client` — Client der aktiven Session; `null` ohne Login. */
    val apiClient: AbsApiClient?

    /** iOS: `mayUseServerNetwork` — `false` im Offline-Home-Modus (`Keys.offlineHomeMode`). */
    val mayUseServerNetwork: Boolean

    /** iOS: `isNetworkReachable`. */
    val isNetworkReachable: Boolean

    /** iOS: `networkUsesUnmeteredLAN` (WLAN/Ethernet) — Bedingung für Smart-Download. */
    val isNetworkUnmetered: Boolean

    /** iOS: `progressByItemId[key]`. */
    fun progress(progressKey: String): AbsUserMediaProgress?

    /**
     * iOS: Kern von `recordActivePlaybackProgressLocally` — Zeile in `progressByItemId` + Room
     * (`LocalLibraryStore.upsertProgress`, nie `replaceAllProgress`) schreiben, Continue-Regal angleichen;
     * `markPendingServerSync` → Key in `Keys.pendingLocalProgressSyncKeys` aufnehmen.
     */
    fun upsertProgress(progress: AbsUserMediaProgress, markPendingServerSync: Boolean)

    /** iOS: `pendingLocalProgressSyncKeys.remove(key)` nach erfolgreichem PATCH. */
    fun clearPendingLocalProgressSync(progressKey: String)

    /**
     * Folge der aktuellen Wiedergabe (iOS: `podcastEpisodeForSmartDownloadFromActivePlayback`) —
     * aus Listen/Manifest oder `null`; der Bridge baut sonst eine synthetische Zeile.
     */
    fun podcastEpisode(libraryItemId: String, episodeId: String): AbsPodcastEpisodeListItem?

    /**
     * iOS: `handleAudiobookPlaybackCompleted` → `markFinished(bookId:)` bzw.
     * `handlePodcastEpisodePlaybackCompleted` → `markPodcastEpisodeFinished(_:)` — inkl. lokalem
     * „Fertig“ (`Keys.localFinishedProgressKeys`), Player schließen und
     * [de.letzgo.abstand.downloads.DownloadManager.removeLocalDownloadIfFinishedSetting].
     */
    suspend fun handlePlaybackCompleted(libraryItemId: String, episodeId: String?)

    /** Smart-Download hat für den laufenden Titel einen Download gestartet (Speicher-ID). */
    fun onSmartDownloadStarted(storageItemId: String) {}

    /** iOS: `offlineListeningStorageKey()` — Hörzeit ohne Server, je Server + Benutzer. */
    val offlineListeningStorageKey: String get() = de.letzgo.abstand.data.Keys.offlineListeningLog

    /** Hörzeit aus der früheren Ablage (nur Sekunden je Titel) einmalig übernehmen. */
    suspend fun migrateLegacyOfflineListening() {}

    /** iOS: `verifyServerReachable()` — nach einer Anfrage ohne Antwort nachsehen, ob der Server noch da ist. */
    fun verifyServerReachable() {}

    /** iOS: `resolvedStartPosition` — [local] und [session] sagen Verschiedenes: der neuere Stand. */
    suspend fun resolvedStartPosition(libraryItemId: String, episodeId: String?, local: Double, session: Double): Double =
        if (session > 0) session else local

    /** iOS: `newerServerPosition` — neuere Stelle von einem anderen Gerät, sonst `null`. */
    suspend fun newerServerPosition(libraryItemId: String, episodeId: String?, position: Double, since: Long, lastSent: Double?): Double? = null

    /** iOS: `accountSessionEpoch`. */
    val accountSessionEpoch: Long get() = 0

    /** iOS: `isClearingSessionState` — lokale Sync-Callbacks aus dem Player-Abriss ignorieren. */
    val isClearingSessionState: Boolean get() = false
}

/**
 * Daten für Android Auto (iOS: was `CarPlayCoordinator` aus `AppModel` liest). Implementiert vom
 * Integrator; [AbstandPlaybackService] baut daraus den Browse-Baum.
 */
interface BrowseSource {
    /** iOS: `model.isLoggedIn`. */
    val isLoggedIn: Boolean

    /**
     * iOS: Regal `recentlyListened`/`itemsInProgressFallback` gemischt per
     * `ABSStartShelfMergedRow.merged` — lädt bei Bedarf das Dashboard (`loadStartDashboard`).
     */
    suspend fun continueListeningRows(): List<AbsStartShelfMergedRow>

    /** iOS: `downloadedRowsForCarPlay()` (Default: [de.letzgo.abstand.downloads.DownloadManager.downloadedRows]). */
    suspend fun downloadedRows(): List<AbsStartShelfMergedRow>

    /** Server erreichbar und nicht im Offline-Modus: Hinweise im Bibliotheksbereich werden dann neu geladen. */
    val canLoadLibrary: Flow<Boolean> get() = emptyFlow()

    /** Oberste Ebene des Bibliotheksbereichs. */
    suspend fun libraryRoot(): AutoFolderPage = AutoFolderPage()

    /** Eine Seite eines Bibliotheksordners. */
    suspend fun libraryFolder(folder: AutoFolder): AutoFolderPage = AutoFolderPage()

    /** Zeile zu einer Media-ID, die in keiner bekannten Liste steht (Kaltstart, Titel aus der Bibliothek). */
    suspend fun row(ref: AutoBrowseTree.MediaRef): AbsStartShelfMergedRow? = null

    /** Titel aus einer Playlist starten: sie läuft danach weiter. `false`, wenn sie ihn nicht (mehr) enthält. */
    suspend fun playInPlaylist(playlist: AutoPlaylistRef, row: AbsStartShelfMergedRow): Boolean = false

    /** Bekannte Hörbücher der aktiven Bibliothek (Suche, Zuordnung). */
    suspend fun libraryBookRows(): List<AbsStartShelfMergedRow>? = null

    /** Bekannte neue Podcast-Folgen (Suche, Zuordnung). */
    suspend fun podcastEpisodeRows(): List<AbsStartShelfMergedRow>? = null

    /** Serversuche für Sprachwünsche und Auto-Suche; leer ohne Verbindung. */
    suspend fun searchRows(query: String): List<AbsStartShelfMergedRow> = emptyList()

    /** iOS: `progressByItemId[key]` für den Fortschrittsbalken der Zeile. */
    fun progress(progressKey: String): AbsUserMediaProgress?

    /** Cover-URL (iOS: `model.coverURL(for:)`), `null` ohne Server. */
    fun coverUrl(libraryItemId: String): String?

    /**
     * Wiedergabe starten (iOS: `model.play(book:)` / `model.playPodcastEpisode(_:)`); kehrt zurück,
     * wenn der Titel geladen ist (oder der Start fehlschlug).
     */
    suspend fun play(row: AbsStartShelfMergedRow)

    /**
     * Medien-Wiederaufnahme (Auto/Systemkarte „Fortsetzen“): letzten Titel ohne Auto-Play laden
     * (iOS: Launch-Restore `play(book:autoPlay: false)`). `false`, wenn nichts wiederherstellbar ist.
     */
    suspend fun restoreLastPlayback(): Boolean = false

    /** iOS: `model.bookmarks` (alle Bücher; gefiltert wird in [AutoBrowseTree.bookmarks]). */
    fun allBookmarks(): List<AbsAudioBookmark> = emptyList()

    /** iOS: `defaultBookmarkTitle(atSeconds:)` — Zeitangabe einer Lesezeichen-Zeile. */
    fun bookmarkTimeLabel(time: Int): String = time.toString()

    /**
     * iOS: `addBookmarkFromCarPlay` — Lesezeichen an der aktuellen Position des laufenden Hörbuchs,
     * ohne Namen (Titel = Zeit, keine Tastatur im Auto). `false` = nicht gespeichert.
     */
    suspend fun addBookmarkFromCar(): Boolean = false

    /** iOS: `jumpToBookmark(_:autoPlay: true)` — kehrt zurück, wenn gesprungen (bzw. das Buch geladen) ist. */
    suspend fun jumpToBookmark(bookmark: AbsAudioBookmark) {}
}
