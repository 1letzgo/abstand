package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.l10n.trCount
import de.letzgo.abstand.logic.BooksEntityDetailNav
import de.letzgo.abstand.logic.CatalogLogic
import de.letzgo.abstand.player.AutoBrowseTree
import de.letzgo.abstand.player.AutoEntry
import de.letzgo.abstand.player.AutoFolder
import de.letzgo.abstand.player.AutoFolder.Kind
import de.letzgo.abstand.player.AutoFolderPage
import de.letzgo.abstand.player.AutoPlaylistRef
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/** iOS: Bibliothek in `CarPlayCoordinator` — holt die Ordnerinhalte für Android Auto vom Server. */
class AutoLibrarySource(private val model: AppModel, private val coverUrl: (String) -> String?) {
    private val session get() = model.session

    /** Oberste Ebene: je Bibliothek ein Block; mit nur einer Bibliothek ohne Überschrift. */
    suspend fun root(): AutoFolderPage {
        awaitLibraries()
        if (isOffline) return OFFLINE
        val books = session.activeBookLibraries.ifEmpty { listOfNotNull(session.booksCatalogLibrary) }
        val podcasts = if (!session.showPodcastsTab.value) emptyList() else
            session.activePodcastLibraries.ifEmpty { listOfNotNull(session.podcastCatalogLibrary) }
        val blocks = books.map { it to AutoFolder.bookKinds } + podcasts.map { it to AutoFolder.podcastKinds }
        val entries = blocks.flatMap { (library, kinds) ->
            kinds.map { AutoEntry.Folder(AutoFolder(it, library.id), group = library.name.takeIf { blocks.size > 1 }) }
        }
        return AutoFolderPage(AutoBrowseTree.clamped(entries), message = AutoBrowseTree.MESSAGE_EMPTY.takeIf { entries.isEmpty() })
    }

    suspend fun page(folder: AutoFolder): AutoFolderPage {
        awaitLibraries()
        // Kaltstart: Bibliotheken kommen aus dem Cache oft vor der Verbindung.
        if (!isOffline) session.restoreServerClientIfNeeded()
        val client = session.client
        if (isOffline || client == null) return OFFLINE
        return try {
            withTimeoutOrNull(PAGE_TIMEOUT_MS) { load(client, folder) } ?: FAILED
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            FAILED
        }
    }

    /** Kaltstart durch das Auto: Verbindung und Bibliotheken kommen gleich nach der Anmeldung. */
    private suspend fun awaitLibraries() {
        if (session.client != null && session.libraries.value.isNotEmpty() && !isOffline) return
        withTimeoutOrNull(if (session.libraries.value.isEmpty()) LIBRARIES_TIMEOUT_MS else RECONNECT_TIMEOUT_MS) {
            isOnline.first { it }
            session.libraries.first { it.isNotEmpty() }
        }
    }

    val isOnline: Flow<Boolean> = combine(session.offlineHomeMode, session.offlineHomeModeAuto, session.isNetworkReachable) { manual, auto, reachable ->
        !manual && !auto && reachable
    }.distinctUntilChanged()

    private val isOffline: Boolean get() = !session.mayUseServerNetwork || !session.isNetworkReachable.value

    private suspend fun load(c: AbsApiClient, f: AutoFolder): AutoFolderPage = when (f.kind) {
        Kind.RECENT -> items(c, f, "addedAt", ascending = false, map = ::titles)
        Kind.BOOKS -> items(c, f, TITLE_SORT, map = ::titles)
        Kind.SHOWS -> items(c, f, TITLE_SORT) { shows ->
            shows.map { folder(f, Kind.SHOW, it.id, it.displayTitle, coverUrl(it.id), it.displayAuthors) }
        }
        Kind.SERIES -> items(c, f, "sequence", filter = BooksEntityDetailNav(BooksEntityDetailNav.Kind.SERIES, f.entityId, f.name, null).libraryFilter) {
            titles(CatalogLogic.sortBooksBySeriesOrder(it, f.entityId, f.name))
        }
        Kind.SERIES_LIST -> {
            val (rows, total, _) = c.librarySeriesPage(f.libraryId, f.page, AutoFolderPage.SIZE, "name", descending = false)
            AutoFolderPage(
                rows.map { s -> folder(f, Kind.SERIES, s.id, s.name, s.books?.firstOrNull()?.let { coverUrl(it.id) }, s.cardAuthorsLine) },
                AutoFolderPage.hasMore(f.page, total),
            )
        }
        Kind.AUTHORS -> {
            val (rows, total, _) = c.libraryAuthorsPage(f.libraryId, f.page, AutoFolderPage.SIZE, "name", descending = false)
            fun entry(id: String, name: String, count: Int?, hasImage: Boolean) =
                folder(f, Kind.AUTHOR, id, name, if (hasImage) model.catalog.authorImageURL(id) else null, count?.let(::booksLabel))
            // Alte Server liefern alles auf einmal.
            if (rows.size > AutoFolderPage.SIZE) AutoFolderPage.of(rows, f.page) { entry(it.id, it.name, it.numBooks, it.hasAuthorImage) }
            else AutoFolderPage(rows.map { entry(it.id, it.name, it.numBooks, it.hasAuthorImage) }, AutoFolderPage.hasMore(f.page, total))
        }
        Kind.AUTHOR -> {
            val detail = c.authorDetail(f.entityId, f.libraryId, includeItems = true, includeSeries = true)
            books(CatalogLogic.authorDetailLayout(detail).all, f)
        }
        Kind.COLLECTIONS -> AutoFolderPage.of(c.libraryCollectionsAll(f.libraryId).first, f.page) { item ->
            folder(f, Kind.COLLECTION, item.id, item.name, item.books?.firstOrNull()?.let { coverUrl(it.id) }, item.books?.size?.let(::booksLabel))
        }
        Kind.COLLECTION -> books(c.collectionDetail(f.entityId).books.orEmpty(), f)
        Kind.PLAYLISTS -> {
            model.playlists.load(f.libraryId, force = f.page == 0)
            AutoFolderPage.of(model.playlists.playlistsByLibraryId.value[f.libraryId].orEmpty(), f.page) { p ->
                val cover = p.items.firstOrNull()?.let { AutoBrowseTree.coverItemId(row(it)) }
                folder(f, Kind.PLAYLIST, p.id, p.name, cover?.let(coverUrl), p.countLabel)
            }
        }
        Kind.PLAYLIST -> {
            val playlist = playlist(AutoPlaylistRef(f.libraryId, f.entityId))
            AutoFolderPage.of(playlist?.items.orEmpty().filter(model.playlists::isPlayable), f.page) {
                AutoEntry.Title(row(it), AutoPlaylistRef(f.libraryId, f.entityId))
            }
        }
        Kind.NEW_EPISODES -> {
            val (res, _) = c.recentPodcastEpisodes(f.libraryId, f.page, AutoFolderPage.SIZE)
            AutoFolderPage(
                res.episodes.mapNotNull { AbsPodcastEpisodeListItem.fromDTO(it, libraryId = f.libraryId) }.map(::title),
                // Manche Server melden hier keine Gesamtzahl.
                AutoFolderPage.hasMore(f.page, res.total) || (res.total <= 0 && res.episodes.size >= AutoFolderPage.SIZE),
            )
        }
        Kind.SHOW -> {
            val show = c.item(f.entityId, expanded = true)
            AutoFolderPage.of(PodcastLogic.episodesFromShowDetail(show.media.podcastEpisodes.orEmpty(), show, f.libraryId), f.page, ::title)
        }
    }

    suspend fun playlist(ref: AutoPlaylistRef): AbsPlaylist? {
        model.playlists.playlist(ref.playlistId, ref.libraryId)?.let { return it }
        model.playlists.load(ref.libraryId)
        return model.playlists.playlist(ref.playlistId, ref.libraryId)
    }

    private suspend fun items(
        c: AbsApiClient, f: AutoFolder, sort: String, ascending: Boolean = true, filter: String? = null, map: (List<AbsBook>) -> List<AutoEntry>,
    ): AutoFolderPage {
        val page = c.libraryItems(f.libraryId, f.page, AutoFolderPage.SIZE, sort, ascending, minified = true, filter = filter).first
        return AutoFolderPage(map(page.results), AutoFolderPage.hasMore(f.page, page.total))
    }

    private fun titles(books: List<AbsBook>): List<AutoEntry> =
        books.filter { it.isPlayableAudiobook }.map { AutoEntry.Title(AbsStartShelfMergedRow.Book(it)) }

    private fun books(books: List<AbsBook>, f: AutoFolder): AutoFolderPage =
        AutoFolderPage.of(books.filter { it.isPlayableAudiobook }.distinctBy { it.id }, f.page) { AutoEntry.Title(AbsStartShelfMergedRow.Book(it)) }

    private fun title(episode: AbsPodcastEpisodeListItem): AutoEntry = AutoEntry.Title(AbsStartShelfMergedRow.PodcastEpisode(episode))

    private fun folder(parent: AutoFolder, kind: Kind, id: String, name: String, cover: String?, subtitle: String?): AutoEntry =
        AutoEntry.Folder(AutoFolder(kind, parent.libraryId, id, name), cover, subtitle?.ifBlank { null })

    private fun booksLabel(count: Int): String = trCount(count, "%d book", "%d books")

    companion object {
        private const val TITLE_SORT = "media.metadata.title"
        private const val LIBRARIES_TIMEOUT_MS = 5_000L
        private const val RECONNECT_TIMEOUT_MS = 1_500L
        private const val PAGE_TIMEOUT_MS = 12_000L
        private val OFFLINE get() = AutoFolderPage(message = tr("You’re offline. Your downloads are in the Downloads tab."))
        private val FAILED get() = AutoFolderPage(message = tr("Couldn’t load this list. Try again."))

        fun row(item: AbsPlaylist.Item): AbsStartShelfMergedRow = when (item) {
            is AbsPlaylist.Item.Book -> AbsStartShelfMergedRow.Book(item.book)
            is AbsPlaylist.Item.Episode -> AbsStartShelfMergedRow.PodcastEpisode(item.episode)
        }
    }
}
