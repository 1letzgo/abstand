package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.l10n.tr

/**
 * iOS: Bereich „Library“ in `CarPlayCoordinator` — Ordner, Seiten und Media-IDs (reine Logik).
 * Die Inhalte holt `AutoLibrarySource`, die Media3-Items baut [AbstandPlaybackService].
 */
data class AutoFolder(
    val kind: Kind,
    val libraryId: String,
    /** Serie, Autor, Sammlung, Playlist oder Sendung hinter dem Ordner. */
    val entityId: String = "",
    val name: String = "",
    val page: Int = 0,
) {
    enum class Kind(private val label: (() -> String)? = null) {
        RECENT({ tr("Recently added") }),
        BOOKS({ tr("All audiobooks") }),
        SERIES_LIST({ tr("Series") }),
        AUTHORS({ tr("Authors") }),
        COLLECTIONS({ tr("Collections") }),
        PLAYLISTS({ tr("Playlists") }),
        NEW_EPISODES({ tr("New episodes") }),
        SHOWS({ tr("Shows") }),
        SERIES, AUTHOR, COLLECTION, PLAYLIST, SHOW;

        val title: String get() = label?.invoke().orEmpty()
    }

    val title: String get() = name.ifEmpty { kind.title }

    /** Der Name steht am Ende: er darf das Trennzeichen enthalten. */
    val id: String get() = "$PREFIX${kind.name}|$page|$libraryId|$entityId|$name"

    companion object {
        private const val PREFIX = "abstand_library|"

        val bookKinds = listOf(Kind.RECENT, Kind.BOOKS, Kind.SERIES_LIST, Kind.AUTHORS, Kind.COLLECTIONS, Kind.PLAYLISTS)
        val podcastKinds = listOf(Kind.NEW_EPISODES, Kind.SHOWS, Kind.PLAYLISTS)

        fun parse(id: String): AutoFolder? {
            if (!id.startsWith(PREFIX)) return null
            val parts = id.removePrefix(PREFIX).split("|", limit = 5)
            if (parts.size != 5) return null
            val kind = Kind.entries.firstOrNull { it.name == parts[0] } ?: return null
            val page = parts[1].toIntOrNull()?.takeIf { it >= 0 } ?: return null
            return AutoFolder(kind, parts[2], parts[3], parts[4], page)
        }
    }
}

/** Eine Zeile im Bibliotheksbereich. */
sealed class AutoEntry {
    data class Title(val row: AbsStartShelfMergedRow, val playlist: AutoPlaylistRef? = null) : AutoEntry()
    data class Folder(val folder: AutoFolder, val coverUrl: String? = null, val subtitle: String? = null, val group: String? = null) : AutoEntry()
}

/** Playlist, aus der ein Titel gestartet wird: sie läuft danach weiter. */
data class AutoPlaylistRef(val libraryId: String, val playlistId: String) {
    fun mediaId(rowMediaId: String): String = "$PREFIX$libraryId|$playlistId|$rowMediaId"

    companion object {
        private const val PREFIX = "abstand_playlist|"

        /** Media-ID des Titels und, falls er aus einer Playlist stammt, diese dazu. */
        fun unwrap(mediaId: String): Pair<AutoPlaylistRef?, String> {
            if (!mediaId.startsWith(PREFIX)) return null to mediaId
            val parts = mediaId.removePrefix(PREFIX).split("|", limit = 3)
            return if (parts.size == 3) AutoPlaylistRef(parts[0], parts[1]) to parts[2] else null to mediaId
        }
    }
}

/** Inhalt eines Ordners: eine Seite Zeilen, oder warum es keine gibt. */
data class AutoFolderPage(val entries: List<AutoEntry> = emptyList(), val hasMore: Boolean = false, val message: String? = null) {
    companion object {
        /** Eine Zeile bleibt für „Show more“. */
        const val SIZE = AutoBrowseTree.MAX_ITEMS - 1

        /** Seite aus einer vollständig bekannten Liste. */
        fun <T> of(all: List<T>, page: Int, entry: (T) -> AutoEntry): AutoFolderPage =
            AutoFolderPage(AutoBrowseTree.page(all, page, SIZE).map(entry), hasMore(page, all.size))

        fun hasMore(page: Int, total: Int): Boolean = (page + 1L) * SIZE < total
    }
}
