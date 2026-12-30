package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.Keys
import de.letzgo.abstand.data.Prefs
import de.letzgo.abstand.downloads.DownloadManager
import de.letzgo.abstand.logic.BooksEntityDetailNav
import de.letzgo.abstand.logic.CatalogLogic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json

/** iOS: `UpNextItem` — Titel in der Warteschlange; Name und Zeile darunter auch ohne Netz lesbar. */
@Serializable
data class UpNextItem(val itemId: String, val episodeId: String? = null, val title: String, val author: String = "") {
    val key: String get() = NowPlayingState.progressKeyOf(itemId, episodeId)

    companion object {
        fun of(book: AbsBook) = UpNextItem(book.id, null, book.displayTitle, book.displayAuthors)
        fun of(episode: AbsPodcastEpisodeListItem) =
            UpNextItem(episode.libraryItemId, episode.episodeId, episode.episodeTitle, episode.showTitle)

        fun of(item: AbsPlaylist.Item) = when (item) {
            is AbsPlaylist.Item.Book -> of(item.book)
            is AbsPlaylist.Item.Episode -> of(item.episode)
        }
    }
}

/** Reine Regeln der Warteschlange und der Automatik (ohne Netz und Speicher testbar). */
object UpNextLogic {
    const val MAX_ITEMS = 200

    /** „Play next“: nach vorn; steht der Titel schon in der Liste, rückt er auf. */
    fun playNext(list: List<UpNextItem>, item: UpNextItem): List<UpNextItem> =
        (listOf(item) + list.filter { it.key != item.key }).take(MAX_ITEMS)

    /** „Add to queue“: ans Ende; ein schon wartender Titel behält seinen Platz. */
    fun append(list: List<UpNextItem>, item: UpNextItem): List<UpNextItem> =
        if (list.size >= MAX_ITEMS || list.any { it.key == item.key }) list else list + item

    /** Ganze Liste nach vorn, in ihrer Reihenfolge; schon wartende Titel wandern mit. */
    fun playNext(list: List<UpNextItem>, items: List<UpNextItem>, playingKey: String?): List<UpNextItem> {
        val new = incoming(items, playingKey)
        return (new + without(list, new)).take(MAX_ITEMS)
    }

    /** Ganze Liste ans Ende, in ihrer Reihenfolge; schon wartende Titel wandern mit. */
    fun append(list: List<UpNextItem>, items: List<UpNextItem>, playingKey: String?): List<UpNextItem> {
        val new = incoming(items, playingKey)
        return (without(list, new) + new).take(MAX_ITEMS)
    }

    private fun incoming(items: List<UpNextItem>, playingKey: String?) = items.filter { it.key != playingKey }.distinctBy { it.key }

    private fun without(list: List<UpNextItem>, new: List<UpNextItem>): List<UpNextItem> {
        val keys = new.mapTo(HashSet()) { it.key }
        return list.filter { it.key !in keys }
    }

    fun move(list: List<UpNextItem>, key: String, by: Int): List<UpNextItem> {
        val from = list.indexOfFirst { it.key == key }
        val to = from + by
        if (from < 0 || to !in list.indices) return list
        return list.toMutableList().apply { add(to, removeAt(from)) }
    }

    /** Bände nach [currentId] in Lesereihenfolge; ohne ihn in der Liste gibt es keinen sicheren Nachfolger. */
    fun booksAfter(currentId: String, sorted: List<AbsBook>, isFinished: (String) -> Boolean): List<AbsBook> {
        val index = sorted.indexOfFirst { it.id == currentId }
        if (index < 0) return emptyList()
        return sorted.drop(index + 1).filter { it.isPlayableAudiobook && !isFinished(it.id) }
    }

    /** Folgen, die nach [current] erschienen sind, die älteste davon zuerst. */
    fun episodesAfter(
        current: AbsPodcastEpisodeListItem,
        newestFirst: List<AbsPodcastEpisodeListItem>,
        isFinished: (String) -> Boolean,
    ): List<AbsPodcastEpisodeListItem> {
        val index = newestFirst.indexOfFirst { it.progressLookupKey == current.progressLookupKey }
        if (index <= 0) return emptyList()
        return newestFirst.take(index).asReversed().filter { !isFinished(it.progressLookupKey) }
    }
}

/**
 * iOS: `UpNextStore` — was nach dem laufenden Titel kommt: Warteschlange, dann Playlist, dann der nächste
 * Band bzw. die nächste Folge. Dazu das Vorabladen der kommenden Titel. Läuft auf dem Main-Dispatcher.
 */
class UpNextStore(private val model: AppModel) : SessionParticipant {
    private val session: SessionStore get() = model.session

    private val _queue = MutableStateFlow<List<UpNextItem>>(emptyList())
    /** Warteschlange des aktiven Accounts. */
    val queue: StateFlow<List<UpNextItem>> = _queue.asStateFlow()

    private val _automatic = MutableStateFlow<List<UpNextItem>>(emptyList())
    /** Was ohne Warteschlange als Nächstes käme (Playlist, Serie, Sendung). */
    val automatic: StateFlow<List<UpNextItem>> = _automatic.asStateFlow()
    private var automaticForKey: String? = null

    private var loadedAccount: String? = null
    private var refreshJob: Job? = null

    /** Nach `PlayerWiring.attach()`: laufenden Titel, Einstellungen und Netz beobachten. */
    fun attach() {
        loadForActiveAccount()
        model.scope.launch { session.activeAccountKey.collect { loadForActiveAccount() } }
        model.scope.launch {
            model.player.nowPlaying.collect { if (it.progressKey != automaticForKey) scheduleRefresh() }
        }
        val settings = combine(
            AppSettings.continueNextInSeries.flow, AppSettings.continueNextEpisode.flow, AppSettings.preloadUpcomingCount.flow,
            session.isNetworkReachable,
        ) { a, b, c, d -> listOf(a, b, c, d) }
        model.scope.launch { settings.distinctUntilChanged().drop(1).collect { scheduleRefresh() } }
    }

    // MARK: - Warteschlange

    fun playNext(item: UpNextItem) = update(UpNextLogic.playNext(_queue.value, item))

    fun append(item: UpNextItem) = update(UpNextLogic.append(_queue.value, item))

    /** Ganze Liste nach vorn; liefert, wie viele Titel davon jetzt warten. */
    fun playNext(items: List<UpNextItem>): Int = addAll(items) { UpNextLogic.playNext(_queue.value, items, playingKey) }

    /** Ganze Liste ans Ende; liefert, wie viele Titel davon jetzt warten. */
    fun append(items: List<UpNextItem>): Int = addAll(items) { UpNextLogic.append(_queue.value, items, playingKey) }

    private val playingKey: String? get() = model.player.nowPlaying.value.progressKey

    private fun addAll(items: List<UpNextItem>, change: () -> List<UpNextItem>): Int {
        update(change())
        val keys = items.mapTo(HashSet()) { it.key }
        return _queue.value.count { it.key in keys }
    }

    fun move(key: String, by: Int) = update(UpNextLogic.move(_queue.value, key, by))

    fun remove(key: String) = update(_queue.value.filter { it.key != key })

    fun clear() = update(emptyList())

    fun isQueued(key: String): Boolean = _queue.value.any { it.key == key }

    /** Titel bewusst gestartet: er wartet nicht mehr. */
    fun noteStarted(key: String) {
        if (isQueued(key)) remove(key)
    }

    /** Aus dem Panel heraus sofort spielen; die übrigen warten weiter. */
    suspend fun playNow(item: UpNextItem) {
        model.playlists.noteDetour(item.key)
        model.player.playItem(item.itemId, item.episodeId)
    }

    private fun update(list: List<UpNextItem>) {
        if (list == _queue.value) return
        _queue.value = list
        persist()
        preloadUpcoming()
    }

    // MARK: - Speichern

    private fun loadForActiveAccount() {
        val key = session.activeAccountKey.value
        if (key == loadedAccount) return
        loadedAccount = key
        _queue.value = key?.let { readAll()[it] }.orEmpty()
        _automatic.value = emptyList()
        automaticForKey = null
    }

    private fun readAll(): Map<String, List<UpNextItem>> =
        Prefs.string(Keys.upNext)?.let { raw -> runCatching { json.decodeFromString(serializer, raw) }.getOrNull() }.orEmpty()

    private fun persist() {
        val key = loadedAccount ?: return
        val all = readAll().toMutableMap()
        if (_queue.value.isEmpty()) all.remove(key) else all[key] = _queue.value
        Prefs.setString(Keys.upNext, if (all.isEmpty()) null else json.encodeToString(serializer, all))
    }

    override fun onAccountRemoved(accountKey: String) {
        val all = readAll()
        if (accountKey in all) Prefs.setString(Keys.upNext, json.encodeToString(serializer, all - accountKey))
        if (loadedAccount == accountKey) _queue.value = emptyList()
    }

    // MARK: - Titelende

    /** Kann nach [key] etwas folgen? Grob und ohne Netz — entscheidet nur, ob das Gerät wach bleibt. */
    fun mayContinueAfter(key: String, isEpisode: Boolean): Boolean =
        _queue.value.isNotEmpty() || model.playlists.hasNext(key) || automaticEnabled(isEpisode)

    /** Nächsten Titel starten; `false`, wenn nichts folgt. */
    suspend fun continueAfter(key: String): Boolean {
        val waiting = _queue.value.firstOrNull { it.key != key && isPlayableNow(it) }
        if (waiting != null) {
            remove(waiting.key)
            playNow(waiting)
            return true
        }
        if (model.playlists.playNext(key)) return true
        val ended = finishedTitle ?: return false
        val known = rememberedAutomatic.filter { !isFinished(it.key) && automaticEnabled(ended.episode != null) }
        val next = automaticFor(ended).ifEmpty { known }.firstOrNull { isPlayableNow(it) } ?: return false
        // Während des Nachschlagens etwas anderes gestartet: nicht dazwischenfunken.
        if (model.player.player.activeBook.value != null) return false
        model.player.playItem(next.itemId, next.episodeId)
        return true
    }

    /** Vor dem Abschließen merken: danach kennt der Player den Titel nicht mehr. */
    fun rememberEndingTitle(key: String) {
        finishedTitle = currentTitle()?.takeIf { it.item.key == key }
        rememberedAutomatic = if (automaticForKey == key) _automatic.value else emptyList()
    }

    private class CurrentTitle(val item: UpNextItem, val episode: AbsPodcastEpisodeListItem?)

    private var finishedTitle: CurrentTitle? = null
    /** Vorschau vom laufenden Titel: hilft, wenn das Netz genau am Ende fehlt. */
    private var rememberedAutomatic: List<UpNextItem> = emptyList()

    private fun currentTitle(): CurrentTitle? {
        val player = model.player.player
        val book = player.activeBook.value ?: return null
        val episodeId = player.activePlaybackEpisodeId.value
        val episode = if (episodeId != null) {
            model.player.podcastEpisode(book.id, episodeId) ?: AbsPodcastEpisodeListItem(
                libraryItemId = book.id, libraryId = book.libraryId, episodeId = episodeId,
                episodeTitle = book.displayTitle, showTitle = "", authorLine = "", duration = 0.0,
            )
        } else {
            null
        }
        return CurrentTitle(UpNextItem(book.id, episodeId, book.displayTitle, book.displayAuthors), episode)
    }

    private fun automaticEnabled(isEpisode: Boolean): Boolean =
        if (isEpisode) AppSettings.continueNextEpisode.value else AppSettings.continueNextInSeries.value

    private fun isPlayableNow(item: UpNextItem): Boolean = !session.offlineHomeUIActive && session.isNetworkReachable.value || isDownloaded(item)

    private fun storageId(item: UpNextItem): String =
        if (item.episodeId == null) model.catalog.downloadStorageIdForLibraryItem(item.itemId) ?: item.itemId else item.key.replace("/", "_")

    private fun isDownloaded(item: UpNextItem): Boolean =
        DownloadManager.localDownloadRoot(storageId(item), model.player.downloads.downloadedIds.value) != null

    private fun isFinished(key: String): Boolean = model.progress.isLocallyMarkedFinished(key)

    // MARK: - Automatik (nächster Band, nächste Folge)

    private suspend fun automaticFor(title: CurrentTitle): List<UpNextItem> {
        if (!automaticEnabled(isEpisode = title.episode != null)) return emptyList()
        return try {
            if (title.episode != null) followingEpisodes(title.episode) else followingBooks(title.item.itemId)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // Kein Netz oder Titel entfernt: dann endet die Wiedergabe wie bisher, ohne Fehlermeldung.
            emptyList()
        }
    }

    private val mayAskServer: Boolean get() = session.mayUseServerNetwork && session.isNetworkReachable.value

    private suspend fun itemDetail(id: String): AbsBook? {
        if (mayAskServer) {
            try {
                session.client?.item(id, expanded = true)?.let { return it }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Gespeicherter Stand reicht.
            }
        }
        return model.catalog.cachedBookDetail(id)
    }

    private suspend fun followingBooks(bookId: String): List<UpNextItem> {
        val book = itemDetail(bookId) ?: return emptyList()
        val libraryId = book.libraryId ?: session.booksCatalogLibrary?.id
        for (series in book.media.metadata.series.orEmpty()) {
            val client = session.client
            val rows = if (mayAskServer && client != null && libraryId != null) {
                val filter = BooksEntityDetailNav(BooksEntityDetailNav.Kind.SERIES, series.id, series.name, null).libraryFilter
                runCatching { client.libraryItems(libraryId, 0, SERIES_PAGE, "sequence", true, true, filter).first.results }
                    .onFailure { if (it is CancellationException) throw it }.getOrNull()
            } else {
                null
            }
            val members = rows ?: (model.player.downloads.downloadedBooks() + book).distinctBy { it.id }
                .filter { candidate -> candidate.media.metadata.series.orEmpty().any { it.id == series.id } }
            val sorted = CatalogLogic.sortBooksBySeriesOrder(members, series.id, series.name)
            val next = UpNextLogic.booksAfter(bookId, sorted, ::isFinished)
            if (next.isNotEmpty()) return next.map(UpNextItem::of)
        }
        return emptyList()
    }

    private suspend fun followingEpisodes(episode: AbsPodcastEpisodeListItem): List<UpNextItem> {
        val show = itemDetail(episode.libraryItemId)
        val rows = show?.media?.podcastEpisodes?.takeIf { it.isNotEmpty() }
            ?.let { PodcastLogic.episodesFromShowDetail(it, show, show.libraryId ?: episode.libraryId) }
            ?: PodcastLogic.sortEpisodesNewestFirst(
                AbsPodcastEpisodeListItem.dedupeRows(
                    model.podcasts.actions.downloadedEpisodes(episode.libraryItemId, episode.libraryId) + episode,
                ),
            )
        return UpNextLogic.episodesAfter(episode, rows, ::isFinished).map(UpNextItem::of)
    }

    // MARK: - Vorschau und Vorabladen

    private fun scheduleRefresh() {
        refreshJob?.cancel()
        refreshJob = model.scope.launch {
            val title = currentTitle()
            if (title == null) {
                automaticForKey = null
                _automatic.value = emptyList()
                return@launch
            }
            // Der Start des Titels hat Vorrang vor der Vorschau.
            delay(REFRESH_DELAY_MS)
            val following = model.playlists.upcoming(title.item.key).map(UpNextItem::of).ifEmpty { automaticFor(title) }
            automaticForKey = title.item.key
            _automatic.value = following.take(PREVIEW_ITEMS)
            preloadUpcoming()
        }
    }

    /** Kommende Titel im WLAN laden, in der Reihenfolge, in der sie gespielt werden. */
    private fun preloadUpcoming() {
        val count = AppSettings.preloadUpcomingCount.value
        if (count <= 0 || !mayAskServer || !model.player.isNetworkUnmetered || model.player.player.activeBook.value == null) return
        val current = model.player.nowPlaying.value.progressKey
        (_queue.value + _automatic.value).distinctBy { it.key }.filter { it.key != current }.take(count).forEach { item ->
            if (isDownloaded(item) || DownloadManager.isActiveOrQueued(storageId(item))) return@forEach
            model.scope.launch { startPreload(item) }
        }
    }

    private suspend fun startPreload(item: UpNextItem) {
        if (item.episodeId != null) {
            val episode = model.player.resolveEpisode(item.itemId, item.episodeId)
            DownloadManager.startDownloadPodcastEpisode(episode, episode.libraryId)
        } else {
            model.player.resolveBook(item.itemId)?.let { DownloadManager.startDownload(it) }
        }
    }

    private companion object {
        const val SERIES_PAGE = 200
        const val PREVIEW_ITEMS = 3
        const val REFRESH_DELAY_MS = 1_500L
        val json = Json { ignoreUnknownKeys = true }
        val serializer = MapSerializer(String.serializer(), ListSerializer(UpNextItem.serializer()))
    }
}
