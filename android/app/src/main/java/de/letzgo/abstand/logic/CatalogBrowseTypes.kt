package de.letzgo.abstand.logic

import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.l10n.trKey
import java.util.Base64

// iOS: CatalogBrowseTypes.swift — Sortierfelder, Bereiche und Filter des Katalogs. Raw-Values sind
// identisch zu iOS, weil sie unter `abstand_*`-Keys gespeichert werden.

/** Gemeinsame Sicht der Sortier-Menüs (iOS: `AbstandSortMenuField`). */
interface SortMenuField {
    val rawValue: String
    val menuTitle: String
    /** „Zufällig" blendet die Auf-/Absteigend-Auswahl aus. */
    val suppressesSortOrderPicker: Boolean get() = false
}

private inline fun <reified T> rawLookup(raw: String?): T? where T : Enum<T>, T : SortMenuField =
    enumValues<T>().firstOrNull { it.rawValue == raw }

private fun base64(value: String): String = Base64.getEncoder().encodeToString(value.toByteArray(Charsets.UTF_8))

/** Sortierfeld für `GET /api/libraries/:id/items` (`sort`) bei Bücher-Bibliotheken. */
enum class CatalogSortField(override val rawValue: String, private val menuTitleKey: String, val apiSortParameter: String) : SortMenuField {
    TITLE("title", trKey("Title"), "media.metadata.title"),
    AUTHOR_NAME("authorName", trKey("Author (first name first)"), "media.metadata.authorName"),
    AUTHOR_NAME_LF("authorNameLF", trKey("Author (last name first)"), "media.metadata.authorNameLF"),
    ADDED_AT("addedAt", trKey("Date added"), "addedAt"),
    PUBLISHED_YEAR("publishedYear", trKey("Published year"), "media.metadata.publishedYear"),
    DURATION("duration", trKey("Duration"), "media.duration"),
    SIZE("size", trKey("File size"), "size"),
    BIRTHTIME_MS("birthtimeMs", trKey("File created"), "birthtimeMs"),
    MTIME_MS("mtimeMs", trKey("File modified"), "mtimeMs"),
    PROGRESS("progress", trKey("Last progress update"), "progress"),
    PROGRESS_CREATED_AT("progressCreatedAt", trKey("Progress started"), "progress.createdAt"),
    PROGRESS_FINISHED_AT("progressFinishedAt", trKey("Finished"), "progress.finishedAt"),
    RANDOM("random", trKey("Random"), "random");

    override val menuTitle: String get() = tr(menuTitleKey)

    val id: String get() = rawValue
    override val suppressesSortOrderPicker: Boolean get() = this == RANDOM

    companion object { fun fromRaw(raw: String?): CatalogSortField? = rawLookup(raw) }
}

/** Sortierung Podcast-Shows (Server `libraryItemsPodcastFilters.getOrder`). */
enum class PodcastCatalogSortField(override val rawValue: String, private val menuTitleKey: String, val apiSortParameter: String) : SortMenuField {
    TITLE("title", trKey("Title"), "media.metadata.title"),
    AUTHOR("author", trKey("Author"), "media.metadata.author"),
    NUM_EPISODES("numEpisodes", trKey("Number of episodes"), "media.numTracks"),
    ADDED_AT("addedAt", trKey("Date added"), "addedAt"),
    UPDATED_AT("updatedAt", trKey("Last updated"), "mtimeMs"),
    SIZE("size", trKey("Total size"), "size"),
    RANDOM("random", trKey("Random"), "random");

    override val menuTitle: String get() = tr(menuTitleKey)

    override val suppressesSortOrderPicker: Boolean get() = this == RANDOM

    companion object { fun fromRaw(raw: String?): PodcastCatalogSortField? = rawLookup(raw) }
}

/** Folgen-Sortierung einer Sendung (lokal). */
enum class PodcastEpisodeSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    PUBLISHED_AT("publishedAt", trKey("Release date")),
    TITLE("title", trKey("Title")),
    DURATION("duration", trKey("Duration"));

    override val menuTitle: String get() = tr(menuTitleKey)

    companion object { fun fromRaw(raw: String?): PodcastEpisodeSortField? = rawLookup(raw) }
}

/** Unterbereiche im Audiobooks-Tab; `rawValue` ist Identität/Auswahl-ID, [title] die Anzeige. */
enum class BooksBrowseSection(val rawValue: String, val systemImage: String) {
    BOOKS(trKey("Books"), "books.vertical"),
    SEARCH(trKey("Search"), "magnifyingglass"),
    SERIES(trKey("Series"), "rectangle.stack"),
    COLLECTIONS(trKey("Collections"), "folder"),
    PLAYLISTS(trKey("Playlists"), "music.note.list"),
    GENRES(trKey("Genres"), "sparkles"),
    TAGS(trKey("Tags"), "tag"),
    AUTHOR(trKey("Authors"), "person.text.rectangle"),
    NARRATORS(trKey("Narrators"), "waveform"),
    EBOOKS(trKey("eBooks"), "book.closed"),
    EBOOKS_SUPPLEMENTARY(trKey("Supplementary"), "books.vertical.fill");

    val id: String get() = rawValue
    val title: String get() = if (this == BOOKS) tr("Audiobooks") else tr(rawValue)

    companion object {
        /** Reihenfolge der Leiste im Audiobook-Bereich. */
        val audiobookStripOrder = listOf(BOOKS, EBOOKS, SERIES, AUTHOR, COLLECTIONS, PLAYLISTS, GENRES, NARRATORS, TAGS)

        fun fromRaw(raw: String?): BooksBrowseSection? = entries.firstOrNull { it.rawValue == raw }
    }
}

/** Podcast-Tab-Streifen: Search / New / Show-`libraryItemId`. */
object PodcastCatalogStripSection {
    const val SEARCH = "__search__"
    const val NEW_EPISODES = "__new__"
}

/** Schnellfilter im Bücher-Katalog. */
enum class LibraryCatalogQuickFilter(val rawValue: String, private val menuTitleKey: String, val menuSystemImage: String) {
    IN_PROGRESS("inProgress", trKey("In progress"), "play.circle"),
    FINISHED("finished", trKey("Finished"), "checkmark.circle"),
    NOT_STARTED("notStarted", trKey("Not started"), "circle"),
    DOWNLOADED("downloaded", trKey("Downloaded"), "arrow.down.circle"),
    EBOOKS("ebooks", trKey("eBooks"), "book.closed"),
    EBOOKS_SUPPLEMENTARY("ebooksSupplementary", trKey("Supplementary eBooks"), "books.vertical.fill");

    val menuTitle: String get() = tr(menuTitleKey)

    val id: String get() = rawValue
    val isLocalDownloadedOnly: Boolean get() = this == DOWNLOADED

    /** Server-Filter `<gruppe>.<base64(wert)>`; `null` = rein lokal (Downloads). */
    val serverFilterKey: String?
        get() = when (this) {
            DOWNLOADED -> null
            IN_PROGRESS -> "progress.${base64("in-progress")}"
            FINISHED -> "progress.${base64("finished")}"
            NOT_STARTED -> "progress.${base64("not-started")}"
            EBOOKS -> "ebooks.${base64("ebook")}"
            EBOOKS_SUPPLEMENTARY -> "ebooks.${base64("supplementary")}"
        }

    val summaryPrefix: String
        get() = when (this) {
            IN_PROGRESS, FINISHED, NOT_STARTED -> tr("Progress")
            DOWNLOADED -> tr("Downloaded")
            EBOOKS -> tr("eBooks")
            EBOOKS_SUPPLEMENTARY -> tr("Supplementary")
        }

    val summaryDetail: String?
        get() = when (this) {
            IN_PROGRESS -> tr("In progress")
            FINISHED -> tr("Finished")
            NOT_STARTED -> tr("Not started")
            else -> null
        }

    companion object { fun fromRaw(raw: String?): LibraryCatalogQuickFilter? = entries.firstOrNull { it.rawValue == raw } }
}

/** Navigation zu Autor-, Serien-, Sprecher-, Sammlungs-, Genre- oder Tag-Detail. */
data class BooksEntityDetailNav(
    val kind: Kind,
    val entityId: String,
    val title: String,
    val numBooks: Int?,
    /** Bibliothek des Quell-Titels (eBooks vs. Hörbücher). */
    val libraryId: String? = null,
) {
    enum class Kind(val rawValue: String) { AUTHOR("author"), SERIES("series"), NARRATOR("narrator"), COLLECTION("collection"), GENRE("genre"), TAG("tag") }

    val id: String
        get() {
            val lib = libraryId?.let(FoundationText::trimmingWhitespacesAndNewlines)
            if (!lib.isNullOrEmpty()) return "${kind.rawValue}:$lib:$entityId"
            return "${kind.rawValue}:$entityId"
        }

    val libraryFilter: String
        get() {
            val b64 = base64(entityId)
            return when (kind) {
                Kind.AUTHOR -> "authors.$b64"
                Kind.SERIES -> "series.$b64"
                Kind.NARRATOR -> "narrators.$b64"
                Kind.COLLECTION -> "collections.$b64"
                Kind.GENRE -> "genres.$b64"
                Kind.TAG -> "tags.$b64"
            }
        }

    val filterSummaryPrefix: String
        get() = when (kind) {
            Kind.AUTHOR -> tr("Author")
            Kind.SERIES -> tr("Series")
            Kind.NARRATOR -> tr("Narrator")
            Kind.COLLECTION -> tr("Collection")
            Kind.GENRE -> tr("Genre")
            Kind.TAG -> "Tag"
        }
}

/** Sortierung Autorenliste (`GET …/authors`, `sort` = rawValue). */
enum class BooksBrowseAuthorsSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    NAME("name", trKey("Name (first name first)")),
    LAST_FIRST("lastFirst", trKey("Name (last name first)")),
    NUM_BOOKS("numBooks", trKey("Number of books")),
    ADDED_AT("addedAt", trKey("Date added")),
    UPDATED_AT("updatedAt", trKey("Date updated"));

    override val menuTitle: String get() = tr(menuTitleKey)

    val apiSortParameter: String get() = rawValue

    companion object { fun fromRaw(raw: String?): BooksBrowseAuthorsSortField? = rawLookup(raw) }
}

/** Sortierung Sprecherliste (lokal). */
enum class BooksBrowseNarratorsSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    NAME("name", trKey("Name")),
    NUM_BOOKS("numBooks", trKey("Number of books"));

    override val menuTitle: String get() = tr(menuTitleKey)

    companion object { fun fromRaw(raw: String?): BooksBrowseNarratorsSortField? = rawLookup(raw) }
}

/** Sortierung Serienliste (`GET …/series`, `sort` = rawValue). */
enum class BooksBrowseSeriesSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    NAME("name", trKey("Series name")),
    NUM_BOOKS("numBooks", trKey("Number of books")),
    TOTAL_DURATION("totalDuration", trKey("Total duration")),
    ADDED_AT("addedAt", trKey("Date added")),
    LAST_BOOK_ADDED("lastBookAdded", trKey("Last book added")),
    LAST_BOOK_UPDATED("lastBookUpdated", trKey("Last book updated")),
    RANDOM("random", trKey("Random"));

    override val menuTitle: String get() = tr(menuTitleKey)

    val apiSortParameter: String get() = rawValue
    override val suppressesSortOrderPicker: Boolean get() = this == RANDOM

    companion object { fun fromRaw(raw: String?): BooksBrowseSeriesSortField? = rawLookup(raw) }
}

/** Sortierung Genres/Tags (lokal). */
enum class BooksBrowseFacetSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    NAME("name", trKey("Name")),
    BOOK_COUNT("bookCount", trKey("Number of books"));

    override val menuTitle: String get() = tr(menuTitleKey)

    companion object { fun fromRaw(raw: String?): BooksBrowseFacetSortField? = rawLookup(raw) }
}

/** Sortierung Sammlungen (lokal). */
enum class BooksBrowseCollectionsSortField(override val rawValue: String, private val menuTitleKey: String) : SortMenuField {
    NAME("name", trKey("Name")),
    CREATED_AT("createdAt", trKey("Date created")),
    LAST_UPDATE("lastUpdate", trKey("Last update")),
    BOOK_COUNT("bookCount", trKey("Number of books"));

    override val menuTitle: String get() = tr(menuTitleKey)

    companion object { fun fromRaw(raw: String?): BooksBrowseCollectionsSortField? = rawLookup(raw) }
}

/** iOS: `BooksLibraryToolbarSnapshot` — Wertzustand der Bücher-Toolbar (Equatable → `data class`). */
data class BooksLibraryToolbarSnapshot(
    val booksBrowseSection: BooksBrowseSection,
    val catalogSortField: CatalogSortField,
    val catalogSortDescending: Boolean,
    val libraryCatalogQuickFilter: LibraryCatalogQuickFilter?,
    val ebookCatalogQuickFilter: LibraryCatalogQuickFilter?,
    val isLibraryCatalogFiltered: Boolean,
    val isAllFilterActive: Boolean,
    val browseAuthorsSortField: BooksBrowseAuthorsSortField,
    val browseAuthorsSortDescending: Boolean,
    val browseNarratorsSortField: BooksBrowseNarratorsSortField,
    val browseNarratorsSortDescending: Boolean,
    val browseSeriesSortField: BooksBrowseSeriesSortField,
    val browseSeriesSortDescending: Boolean,
    val browseCollectionsSortField: BooksBrowseCollectionsSortField,
    val browseCollectionsSortDescending: Boolean,
    val browseGenresSortField: BooksBrowseFacetSortField,
    val browseGenresSortDescending: Boolean,
    val browseTagsSortField: BooksBrowseFacetSortField,
    val browseTagsSortDescending: Boolean,
)
