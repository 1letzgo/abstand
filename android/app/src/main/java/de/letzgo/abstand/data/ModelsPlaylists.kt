package de.letzgo.abstand.data

import de.letzgo.abstand.l10n.tr
import de.letzgo.abstand.l10n.trCount
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** iOS: `ABSPlaylist` — persönliche Liste aus Büchern bzw. Podcast-Folgen einer Bibliothek. */
data class AbsPlaylist(val id: String, val name: String, val libraryId: String, val items: List<Item>) {
    sealed interface Item {
        val libraryItemId: String
        val episodeId: String?
        /** Schlüssel wie im Fortschritt (`<itemId>` bzw. `<itemId>-<episodeId>`). */
        val id: String
        val title: String
        val subtitle: String

        data class Book(val book: AbsBook) : Item {
            override val libraryItemId: String get() = book.id
            override val episodeId: String? get() = null
            override val id: String get() = book.id
            override val title: String get() = book.displayTitle
            override val subtitle: String get() = book.displayAuthors
        }

        data class Episode(val episode: AbsPodcastEpisodeListItem) : Item {
            override val libraryItemId: String get() = episode.libraryItemId
            override val episodeId: String get() = episode.episodeId
            override val id: String get() = episode.progressLookupKey
            override val title: String get() = episode.episodeTitle
            override val subtitle: String get() = episode.showTitle
        }
    }

    val containsEpisodes: Boolean get() = items.firstOrNull()?.episodeId != null

    /** iOS: `countLabel` — „3 books“ bzw. „1 episode“. */
    val countLabel: String
        get() {
            return if (containsEpisodes) trCount(items.size, "%d episode", "%d episodes") else trCount(items.size, "%d book", "%d books")
        }
}

object AbsPlaylistSerializer : SwiftObjectSerializer<AbsPlaylist>("ABSPlaylist") {
    override fun decode(c: JObj) = AbsPlaylist(
        id = c.string("id"),
        name = c.tryString("name") ?: tr("Playlist"),
        libraryId = c.string("libraryId"),
        // Elementweise tolerant: gelöschte Titel dürfen nicht die ganze Playlist leeren.
        items = c.lossyList("items", itemDecoder)?.distinctBy { it.id } ?: emptyList(),
    )

    private val itemDecoder = ElementDecoder { e ->
        val c = JObj(e as? JsonObject ?: throw SerializationException("expected playlist item"))
        val item = c.tryObj("libraryItem", AbsBookSerializer)
        val episodeId = c.tryString("episodeId")?.swiftTrim().orEmpty()
        if (episodeId.isEmpty()) {
            AbsPlaylist.Item.Book(item ?: throw SerializationException("missing libraryItem"))
        } else {
            val dto = c.obj("episode", AbsRecentPodcastEpisodeDTOSerializer)
            val row = AbsPodcastEpisodeListItem.fromDTO(
                dto, fallbackShow = item, libraryId = item?.libraryId, forceLibraryItemId = c.string("libraryItemId"),
            ) ?: throw SerializationException("invalid episode")
            AbsPlaylist.Item.Episode(row)
        }
    }
}

/** iOS: `TitleListTarget` — ein Titel, der in Playlists bzw. Sammlungen gelegt werden kann. */
data class TitleListTarget(val libraryId: String, val libraryItemId: String, val episodeId: String?, val title: String) {
    val id: String get() = episodeId?.let { "$libraryItemId-$it" } ?: libraryItemId
}

/** iOS: `TitleListEditTarget` — Umbenennen, Umsortieren, Entfernen; Playlists und Sammlungen teilen ein Sheet. */
data class TitleListEditTarget(val kind: Kind, val id: String, val libraryId: String, val name: String, val rows: List<Row>) {
    enum class Kind { playlist, collection }

    data class Row(val id: String, val libraryItemId: String, val episodeId: String?, val title: String, val subtitle: String)

    companion object {
        fun of(playlist: AbsPlaylist) = TitleListEditTarget(
            Kind.playlist, playlist.id, playlist.libraryId, playlist.name,
            playlist.items.map { Row(it.id, it.libraryItemId, it.episodeId, it.title, it.subtitle) },
        )

        fun ofCollection(id: String, libraryId: String, name: String, books: List<AbsBook>) = TitleListEditTarget(
            Kind.collection, id, libraryId, name,
            books.map { Row(it.id, it.id, null, it.displayTitle, it.displayAuthors) },
        )
    }
}

/** Anfrage-Inhalte für Playlists und Sammlungen (`null`-Folgen-IDs werden weggelassen). */
internal object TitleListRequests {
    fun item(libraryItemId: String, episodeId: String?): JsonObject = jsonObjectOf {
        put("libraryItemId", JsonPrimitive(libraryItemId))
        if (episodeId != null) put("episodeId", JsonPrimitive(episodeId))
    }

    fun createPlaylist(name: String, target: TitleListTarget): JsonObject = jsonObjectOf {
        put("name", JsonPrimitive(name))
        put("libraryId", JsonPrimitive(target.libraryId))
        put("items", JsonArray(listOf(item(target.libraryItemId, target.episodeId))))
    }

    fun updatePlaylist(name: String, rows: List<TitleListEditTarget.Row>): JsonObject = jsonObjectOf {
        put("name", JsonPrimitive(name))
        put("items", JsonArray(rows.map { item(it.libraryItemId, it.episodeId) }))
    }

    fun createCollection(name: String, libraryId: String, books: List<String>): JsonObject = jsonObjectOf {
        put("name", JsonPrimitive(name))
        put("libraryId", JsonPrimitive(libraryId))
        put("books", JsonArray(books.map(::JsonPrimitive)))
    }

    fun updateCollection(name: String, books: List<String>): JsonObject = jsonObjectOf {
        put("name", JsonPrimitive(name))
        put("books", JsonArray(books.map(::JsonPrimitive)))
    }
}
