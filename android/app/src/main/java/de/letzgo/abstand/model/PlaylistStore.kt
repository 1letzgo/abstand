package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.AbsLibraryResultsPageEnvelope
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.AbsPlaylistSerializer
import de.letzgo.abstand.data.TitleListEditTarget
import de.letzgo.abstand.data.TitleListTarget
import de.letzgo.abstand.downloads.DownloadManager
import de.letzgo.abstand.l10n.tr
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import java.io.File

/** iOS: `PlaylistStoreError.offline`. */
class PlaylistOfflineException : Exception(tr("Connect to the network to change playlists and collections."))

/**
 * iOS: `PlaylistStore` — Playlists des aktiven Accounts, Änderungen an Playlists und Sammlungen sowie das
 * Durchspielen. Alle Methoden laufen auf dem Main-Dispatcher.
 */
class PlaylistStore(private val model: AppModel) : SessionParticipant {
    private val session: SessionStore get() = model.session

    private val _playlistsByLibraryId = MutableStateFlow<Map<String, List<AbsPlaylist>>>(emptyMap())
    val playlistsByLibraryId: StateFlow<Map<String, List<AbsPlaylist>>> = _playlistsByLibraryId.asStateFlow()

    private val _loadingLibraryIds = MutableStateFlow<Set<String>>(emptySet())
    val loadingLibraryIds: StateFlow<Set<String>> = _loadingLibraryIds.asStateFlow()

    /** Laufende Abrufe je Bibliothek — ein erzwungener darf neben einem normalen laufen. */
    private val loadsInFlight = HashMap<String, Int>()
    private var loadSequence = 0L
    private val appliedLoad = HashMap<String, Long>()

    /** Playlist, die gerade offen ist: Start eines ihrer Titel macht sie zur Warteschlange. */
    private var visiblePlaylist: AbsPlaylist? = null
    private var queue: PlaylistQueue? = null

    fun playlist(id: String, libraryId: String): AbsPlaylist? =
        _playlistsByLibraryId.value[libraryId]?.firstOrNull { it.id == id }

    fun reset() {
        _playlistsByLibraryId.value = emptyMap()
        _loadingLibraryIds.value = emptySet()
        loadsInFlight.clear()
        appliedLoad.clear()
        visiblePlaylist = null
        queue = null
    }

    override fun onSessionCleared(clearCredentials: Boolean) = reset()

    // MARK: - Laden

    suspend fun load(libraryId: String, force: Boolean = false) {
        val epoch = session.accountSessionEpoch.value
        val cacheFile = cacheFile(libraryId)
        if (_playlistsByLibraryId.value[libraryId] == null && cacheFile != null) {
            val cached = withContext(Dispatchers.IO) { readCache(cacheFile) }
            if (epoch != session.accountSessionEpoch.value) return
            if (cached != null) _playlistsByLibraryId.update { if (libraryId in it) it else it + (libraryId to cached) }
        }
        val client = session.client ?: return
        if (session.offlineHomeUIActive || !session.isNetworkReachable.value) return
        if (!force && (loadsInFlight[libraryId] ?: 0) > 0) return
        val sequence = ++loadSequence
        loadsInFlight[libraryId] = (loadsInFlight[libraryId] ?: 0) + 1
        _loadingLibraryIds.update { it + libraryId }
        try {
            val (results, raw) = client.libraryPlaylists(libraryId)
            if (epoch != session.accountSessionEpoch.value || session.client !== client) return
            // Überholte Antwort: Eine später gestartete Abfrage hat schon den neueren Stand geliefert.
            if (sequence < (appliedLoad[libraryId] ?: 0)) return
            appliedLoad[libraryId] = sequence
            _playlistsByLibraryId.update { it + (libraryId to results) }
            // Laufende Warteschlange auf den neuen Stand bringen.
            queue?.let { q -> results.firstOrNull { it.id == q.playlist.id }?.let { queue = q.copy(playlist = it) } }
            if (cacheFile != null) withContext(Dispatchers.IO) { writeCache(cacheFile, raw) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (epoch == session.accountSessionEpoch.value) session.publishErrorUnlessBenignCancellation(e)
        } finally {
            if (epoch == session.accountSessionEpoch.value) {
                val left = (loadsInFlight[libraryId] ?: 1) - 1
                if (left > 0) loadsInFlight[libraryId] = left else {
                    loadsInFlight.remove(libraryId)
                    _loadingLibraryIds.update { it - libraryId }
                }
            }
        }
    }

    /** Zuletzt geladene Liste, damit Playlists mit Downloads auch offline spielbar sind. */
    private fun cacheFile(libraryId: String): File? {
        val safe = libraryId.filter { it.isLetterOrDigit() || it == '-' || it == '_' }
        if (safe.isEmpty()) return null
        return session.cacheAccountDir()?.let { File(it, "playlists-$safe.json") }
    }

    private fun readCache(file: File): List<AbsPlaylist>? = runCatching {
        AbsJson.decoder.decodeFromString(AbsLibraryResultsPageEnvelope.serializer(AbsPlaylistSerializer), file.readText()).results
    }.getOrNull()

    private fun writeCache(file: File, raw: String) {
        runCatching {
            file.parentFile?.mkdirs()
            val tmp = File.createTempFile(file.name, ".tmp", file.parentFile)
            tmp.writeText(raw)
            if (!tmp.renameTo(file)) tmp.delete()
        }
    }

    // MARK: - Playlists ändern

    private fun requireClient(): AbsApiClient =
        session.client?.takeIf { session.isNetworkReachable.value && !session.offlineHomeUIActive } ?: throw PlaylistOfflineException()

    suspend fun createPlaylist(name: String, target: TitleListTarget) {
        requireClient().createPlaylist(name, target)
        load(target.libraryId, force = true)
    }

    suspend fun setMembership(target: TitleListTarget, playlist: AbsPlaylist, member: Boolean) {
        val client = requireClient()
        if (member) client.addPlaylistItem(playlist.id, target)
        // Der Server löscht eine Playlist mit dem letzten Titel selbst.
        else client.removePlaylistItem(playlist.id, target.libraryItemId, target.episodeId)
        load(target.libraryId, force = true)
    }

    suspend fun deletePlaylist(playlist: AbsPlaylist) {
        requireClient().deletePlaylist(playlist.id)
        if (queue?.playlist?.id == playlist.id) queue = null
        load(playlist.libraryId, force = true)
    }

    // MARK: - Sammlungen ändern

    suspend fun createCollection(name: String, target: TitleListTarget) {
        requireClient().createCollection(name, target.libraryId, listOf(target.libraryItemId))
        model.catalog.loadBrowseCollections(force = true)
    }

    suspend fun setCollectionMembership(target: TitleListTarget, collectionId: String, member: Boolean) {
        val client = requireClient()
        if (member) client.addCollectionBook(collectionId, target.libraryItemId)
        else client.removeCollectionBook(collectionId, target.libraryItemId)
        model.catalog.loadBrowseCollections(force = true)
    }

    /** Frisch vom Server: Die Liste im Detail kann aus dem lokalen Speicher stammen. */
    suspend fun collectionEditTarget(id: String, fallbackLibraryId: String): TitleListEditTarget {
        val detail = requireClient().collectionDetail(id)
        val books = detail.books.orEmpty()
        return TitleListEditTarget.ofCollection(id, books.firstOrNull()?.libraryId ?: fallbackLibraryId, detail.name, books)
    }

    suspend fun deleteCollection(id: String) {
        requireClient().deleteCollection(id)
        model.catalog.loadBrowseCollections(force = true)
    }

    // MARK: - Bearbeiten-Sheet

    /**
     * Der Server sortiert nur um und verlangt bei Playlists die vollständige Liste — darum erst entfernen,
     * dann Namen und Reihenfolge schreiben.
     */
    suspend fun applyEdit(target: TitleListEditTarget, name: String, rows: List<TitleListEditTarget.Row>) {
        val client = requireClient()
        val kept = rows.mapTo(HashSet()) { it.id }
        val removed = target.rows.filter { it.id !in kept }
        try {
            when (target.kind) {
                TitleListEditTarget.Kind.playlist -> {
                    removed.forEach { client.removePlaylistItem(target.id, it.libraryItemId, it.episodeId) }
                    if (rows.isNotEmpty()) client.updatePlaylist(target.id, name, rows)
                }
                TitleListEditTarget.Kind.collection -> {
                    removed.forEach { client.removeCollectionBook(target.id, it.libraryItemId) }
                    client.updateCollection(target.id, name, rows.map { it.libraryItemId })
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // Ein Teil kann schon geschrieben sein: echten Stand zeigen.
            reloadAfterEdit(target)
            throw e
        }
        reloadAfterEdit(target)
    }

    private suspend fun reloadAfterEdit(target: TitleListEditTarget) = when (target.kind) {
        TitleListEditTarget.Kind.playlist -> load(target.libraryId, force = true)
        TitleListEditTarget.Kind.collection -> model.catalog.loadBrowseCollections(force = true)
    }

    // MARK: - Durchspielen

    fun setVisible(playlist: AbsPlaylist?) {
        visiblePlaylist = playlist
    }

    fun clearVisible(id: String) {
        if (visiblePlaylist?.id == id) visiblePlaylist = null
    }

    /** Bei jedem bewussten Start eines Titels: gehört er zur offenen Playlist, läuft sie danach weiter. */
    fun noteStarted(key: String) {
        queue = PlaylistQueue.afterStart(queue, visiblePlaylist, key)
    }

    fun isPlayable(item: AbsPlaylist.Item): Boolean {
        val storageId = when (item) {
            is AbsPlaylist.Item.Book -> if (item.book.isPlayableAudiobook) item.book.id else return false
            is AbsPlaylist.Item.Episode -> DownloadManager.podcastEpisodeOfflineStorageId(item.episode)
        }
        return !session.offlineHomeUIActive ||
            DownloadManager.localDownloadRoot(storageId, model.player.downloads.downloadedIds.value) != null
    }

    private fun isFinished(item: AbsPlaylist.Item): Boolean = model.progress.isLocallyMarkedFinished(item.id)

    /** „Play“ über der Liste: erster nicht beendeter Titel, sonst von vorn. */
    suspend fun play(playlist: AbsPlaylist) {
        val item = PlaylistQueue.firstItem(playlist, ::isPlayable, ::isFinished)
        if (item == null) {
            session.setErrorMessage(
                if (session.offlineHomeUIActive) tr("Download a title from this playlist to play it offline.")
                else tr("Nothing to play in this playlist."),
            )
            return
        }
        start(item, playlist)
    }

    /** Titel [key] der Playlist starten (Auto); läuft er schon, geht danach die Playlist weiter. */
    suspend fun play(playlist: AbsPlaylist, key: String): Boolean {
        val item = playlist.items.firstOrNull { it.id == key && isPlayable(it) } ?: return false
        if (model.player.nowPlaying.value.progressKey == key) queue = PlaylistQueue(playlist, key) else start(item, playlist)
        return true
    }

    /** Läuft nach dem Titel [key] noch etwas aus der Playlist? */
    fun hasNext(key: String): Boolean = queue?.next(key, ::isPlayable, ::isFinished) != null

    /** Kommende Titel der laufenden Playlist (Vorschau, Vorabladen). */
    fun upcoming(key: String): List<AbsPlaylist.Item> = queue?.upcoming(key, ::isPlayable, ::isFinished).orEmpty()

    /** iOS: `noteDetour(_:)` — ein Titel aus der Warteschlange unterbricht die Playlist, danach läuft sie weiter. */
    fun noteDetour(key: String) {
        queue = queue?.copy(detourKey = key)
    }

    /** Nächster Titel nach dem beendeten; `false`, wenn keine Playlist läuft oder sie zu Ende ist. */
    suspend fun playNext(key: String): Boolean {
        val q = queue?.takeIf { it.isAt(key) } ?: return false
        val next = q.next(key, ::isPlayable, ::isFinished)
        if (next == null) {
            queue = null
            return false
        }
        start(next, q.playlist)
        return true
    }

    private suspend fun start(item: AbsPlaylist.Item, playlist: AbsPlaylist) {
        queue = PlaylistQueue(playlist, item.id)
        when (item) {
            is AbsPlaylist.Item.Book -> model.player.playBook(item.book)
            is AbsPlaylist.Item.Episode -> model.player.playPodcastEpisode(item.episode)
        }
    }
}

/** Laufende Playlist und der Titel, der gerade spielt. */
data class PlaylistQueue(val playlist: AbsPlaylist, val currentKey: String, val detourKey: String? = null) {
    /** Läuft [key] gerade als Titel der Playlist oder als Einschub aus der Warteschlange? */
    fun isAt(key: String): Boolean = key == currentKey || key == detourKey

    /** Nächster spielbarer, nicht beendeter Titel hinter [key]; nur wenn [key] der laufende ist. */
    fun next(key: String, isPlayable: (AbsPlaylist.Item) -> Boolean, isFinished: (AbsPlaylist.Item) -> Boolean): AbsPlaylist.Item? =
        upcoming(key, isPlayable, isFinished).firstOrNull()

    fun upcoming(key: String, isPlayable: (AbsPlaylist.Item) -> Boolean, isFinished: (AbsPlaylist.Item) -> Boolean): List<AbsPlaylist.Item> {
        if (!isAt(key)) return emptyList()
        val index = playlist.items.indexOfFirst { it.id == currentKey }
        if (index < 0) return emptyList()
        return playlist.items.drop(index + 1).filter { it.id != key && isPlayable(it) && !isFinished(it) }
    }

    companion object {
        fun afterStart(queue: PlaylistQueue?, visible: AbsPlaylist?, key: String): PlaylistQueue? = when {
            queue?.isAt(key) == true -> queue
            visible != null && visible.items.any { it.id == key } -> PlaylistQueue(visible, key)
            else -> null
        }

        fun firstItem(
            playlist: AbsPlaylist,
            isPlayable: (AbsPlaylist.Item) -> Boolean,
            isFinished: (AbsPlaylist.Item) -> Boolean,
        ): AbsPlaylist.Item? {
            val playable = playlist.items.filter(isPlayable)
            return playable.firstOrNull { !isFinished(it) } ?: playable.firstOrNull()
        }
    }
}
