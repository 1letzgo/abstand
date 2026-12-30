package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsAudioBookmark
import de.letzgo.abstand.data.AbsStartShelfMergedRow
import de.letzgo.abstand.data.AbsUserMediaProgress
import de.letzgo.abstand.l10n.tr
import java.text.Normalizer

/**
 * iOS: Template-Aufbau in `CarPlayCoordinator` (Tabs „Continue“, „Library“ und „Downloads“, Meldungszeilen,
 * Fahrzeuggrenzen). Reine Logik (IDs, Texte, Fortschritt) — die Media3-Items baut
 * [AbstandPlaybackService].
 */
object AutoBrowseTree {
    const val ROOT_ID = "abstand_root"
    const val CONTINUE_ID = "abstand_continue"
    const val DOWNLOADS_ID = "abstand_downloads"
    /** Ordner der Bibliotheken ([AutoFolder]). */
    const val LIBRARY_ID = "abstand_library"
    /**
     * iOS: „Up Next“-Knopf im `CPNowPlayingTemplate` als Lesezeichen-Liste. Android Auto hat dafür
     * keinen Platz im Player, daher ein Ordner — nur solange ein Hörbuch (keine Folge) geladen ist.
     */
    const val BOOKMARKS_ID = "abstand_bookmarks"
    private const val MESSAGE_PREFIX = "abstand_message|"

    /** iOS: `defaultMaximumItemCount` — Fahrzeuge lehnen zu lange Listen ab. */
    const val MAX_ITEMS = 48

    val CONTINUE_TAB_TITLE: String get() = tr("Continue")
    val DOWNLOADS_TAB_TITLE: String get() = tr("Downloads")
    val LIBRARY_TAB_TITLE: String get() = tr("Library")
    val BOOKMARKS_TAB_TITLE: String get() = tr("Bookmarks")
    val CONTINUE_SECTION_TITLE: String get() = tr("Continue listening")
    val DOWNLOADS_SECTION_TITLE: String get() = tr("Downloaded")

    val MESSAGE_SIGN_IN: String get() = tr("Sign in on your phone to use abstand in the car.")
    val MESSAGE_NOTHING_IN_PROGRESS: String get() = tr("Nothing in progress. Start listening on your phone.")
    val MESSAGE_NO_DOWNLOADS: String get() = tr("No downloads yet. Download on your phone to listen offline.")
    val MESSAGE_EMPTY: String get() = tr("Nothing here yet.")
    /** iOS: `showBookmarks` ohne Einträge. */
    val MESSAGE_NO_BOOKMARKS: String get() = tr("No bookmarks yet. Tap the bookmark button to add one.")

    /** Abspielbare Referenz hinter einer Media-ID. */
    sealed class MediaRef {
        data class Book(val libraryItemId: String) : MediaRef()
        data class Episode(val libraryItemId: String, val episodeId: String) : MediaRef()
        /** Lesezeichen eines Hörbuchs: springen und abspielen (iOS: `jumpToBookmark(_:autoPlay: true)`). */
        data class Bookmark(val libraryItemId: String, val time: Int) : MediaRef()
    }

    /** Stabile Media-ID (Trennzeichen `|`, weil IDs `-` enthalten). Gleiches Schema wie [BookTimelinePlayer]. */
    fun mediaId(row: AbsStartShelfMergedRow): String = when (row) {
        is AbsStartShelfMergedRow.Book -> "book|${row.book.id}"
        is AbsStartShelfMergedRow.PodcastEpisode -> "episode|${row.episode.libraryItemId}|${row.episode.episodeId}"
    }

    fun parse(mediaId: String): MediaRef? {
        val parts = mediaId.split("|")
        return when {
            parts.size == 2 && parts[0] == "book" && parts[1].isNotEmpty() -> MediaRef.Book(parts[1])
            parts.size == 3 && parts[0] == "episode" && parts[1].isNotEmpty() && parts[2].isNotEmpty() ->
                MediaRef.Episode(parts[1], parts[2])
            parts.size == 3 && parts[0] == "bookmark" && parts[1].isNotEmpty() ->
                parts[2].toIntOrNull()?.takeIf { it >= 0 }?.let { MediaRef.Bookmark(parts[1], it) }
            else -> null
        }
    }

    fun bookmarkMediaId(bookmark: AbsAudioBookmark): String = "bookmark|${bookmark.libraryItemId}|${bookmark.time}"

    /** iOS: `model.bookmarks(for:)` — nur dieses Buch, nach Zeit sortiert. */
    fun bookmarks(all: List<AbsAudioBookmark>, libraryItemId: String): List<AbsAudioBookmark> =
        all.filter { it.libraryItemId == libraryItemId }.sortedBy { it.time }

    /** iOS: Zeile in `showBookmarks` — Titel, sonst die Zeit; die Zeit als Detail nur neben einem Titel. */
    fun bookmarkTitle(bookmark: AbsAudioBookmark, timeLabel: String): String =
        bookmark.title.trim().ifEmpty { timeLabel }

    fun bookmarkSubtitle(bookmark: AbsAudioBookmark, timeLabel: String): String? =
        timeLabel.takeIf { bookmark.title.trim().isNotEmpty() }

    fun messageId(text: String): String = MESSAGE_PREFIX + text

    fun isMessageId(mediaId: String): Boolean = mediaId.startsWith(MESSAGE_PREFIX)

    /** Fortschritts-Key wie `ABSUserMediaProgress.progressLookupKey` (Markierung „spielt gerade“, Balken). */
    fun progressKey(row: AbsStartShelfMergedRow): String = when (row) {
        is AbsStartShelfMergedRow.Book -> row.book.id
        is AbsStartShelfMergedRow.PodcastEpisode -> row.episode.progressLookupKey
    }

    /** Cover-ID: bei Folgen die Sendung. */
    fun coverItemId(row: AbsStartShelfMergedRow): String = when (row) {
        is AbsStartShelfMergedRow.Book -> row.book.id
        is AbsStartShelfMergedRow.PodcastEpisode -> row.episode.libraryItemId
    }

    fun title(row: AbsStartShelfMergedRow): String = when (row) {
        is AbsStartShelfMergedRow.Book -> row.book.displayTitle
        is AbsStartShelfMergedRow.PodcastEpisode -> row.episode.episodeTitle
    }

    /** iOS: `detail` — Autor bzw. Sendung (Fallback Autorzeile). */
    fun subtitle(row: AbsStartShelfMergedRow): String = when (row) {
        is AbsStartShelfMergedRow.Book -> row.book.displayAuthors
        is AbsStartShelfMergedRow.PodcastEpisode -> row.episode.showTitle.ifEmpty { row.episode.authorLine }
    }

    /** iOS: `item.playbackProgress` — nur mit bekannter Dauer; `null` = kein Balken. */
    fun completionFraction(progress: AbsUserMediaProgress?): Double? {
        if (progress == null || progress.duration <= 0) return null
        return progress.progress.coerceIn(0.0, 1.0)
    }

    /** Media3-`EXTRAS_VALUE_COMPLETION_STATUS_*`: 0 = neu, 1 = angefangen, 2 = fertig. */
    fun completionStatus(progress: AbsUserMediaProgress?): Int = when {
        progress == null -> 0
        progress.isFinished -> 2
        progress.currentTime > 0 || progress.progress > 0 -> 1
        else -> 0
    }

    /**
     * Wurzel-Tabs in iOS-Reihenfolge; „Bookmarks“ nur bei laufendem Hörbuch. Android Auto zeigt höchstens
     * vier Tabs.
     */
    fun rootChildIds(hasActiveAudiobook: Boolean = false): List<String> =
        listOfNotNull(CONTINUE_ID, if (hasActiveAudiobook) BOOKMARKS_ID else null, LIBRARY_ID, DOWNLOADS_ID)

    fun tabTitle(id: String): String = when (id) {
        CONTINUE_ID -> CONTINUE_TAB_TITLE
        DOWNLOADS_ID -> DOWNLOADS_TAB_TITLE
        LIBRARY_ID -> LIBRARY_TAB_TITLE
        BOOKMARKS_ID -> BOOKMARKS_TAB_TITLE
        else -> ""
    }

    /** Zeile zu einer Media-ID — nach einem Kaltstart sind die gelieferten Zeilen nicht mehr im Speicher. */
    fun findRow(mediaId: String, rows: List<AbsStartShelfMergedRow>): AbsStartShelfMergedRow? =
        rows.firstOrNull { mediaId(it) == mediaId }

    /** Doppelte Zeilen (gleiche Media-ID) entfernen, erste gewinnt. */
    fun deduped(rows: List<AbsStartShelfMergedRow>): List<AbsStartShelfMergedRow> = rows.distinctBy { mediaId(it) }

    /**
     * Suche/Sprachwunsch über schon bekannte Zeilen, beste Treffer zuerst: Titel gleich, beginnt mit,
     * enthält; dann Autor/Sendung; dann alle Wörter irgendwo („harry potter rowling“).
     */
    fun search(query: String, rows: List<AbsStartShelfMergedRow>): List<AbsStartShelfMergedRow> {
        val q = folded(query)
        if (q.isEmpty()) return emptyList()
        val words = q.split(" ")
        return deduped(rows).mapNotNull { row ->
            val title = folded(title(row))
            val subtitle = folded(subtitle(row))
            val rank = when {
                title == q -> 0
                title.startsWith(q) -> 1
                title.contains(q) -> 2
                subtitle.contains(q) -> 3
                words.all { title.contains(it) || subtitle.contains(it) } -> 4
                else -> return@mapNotNull null
            }
            rank to row
        }.sortedBy { it.first }.map { it.second }
    }

    private val diacritics = Regex("\\p{Mn}+")
    private val nonWord = Regex("[^\\p{L}\\p{N}]+")

    /** Klein, ohne Akzente und Satzzeichen — Spracheingaben liefern beides nicht zuverlässig. */
    private fun folded(text: String): String =
        Normalizer.normalize(text, Normalizer.Form.NFD).replace(diacritics, "").lowercase().replace(nonWord, " ").trim()

    /** Ausschnitt [page] (0-basiert) für seitenweise abgefragte Suchergebnisse. */
    fun <T> page(rows: List<T>, page: Int, pageSize: Int): List<T> {
        if (page < 0 || pageSize <= 0) return emptyList()
        val start = page.toLong() * pageSize
        return if (start >= rows.size) emptyList() else rows.drop(start.toInt()).take(pageSize)
    }

    /** iOS: `clamped(_:)` — höchstens [MAX_ITEMS] Zeilen. */
    fun <T> clamped(rows: List<T>, max: Int = MAX_ITEMS): List<T> = rows.take(maxOf(1, max))
}
