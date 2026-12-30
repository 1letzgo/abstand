package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsBook
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.AbsPodcastEpisodeListItem
import org.junit.Assert.assertEquals
import org.junit.Test

class UpNextLogicTest {
    private fun item(id: String) = UpNextItem(id, null, id)
    private fun keys(list: List<UpNextItem>) = list.joinToString("") { it.key }
    private val abc = listOf(item("a"), item("b"), item("c"))

    @Test
    fun playNextMovesToFrontWithoutDuplicates() {
        assertEquals("cab", keys(UpNextLogic.playNext(abc, item("c"))))
        assertEquals("dabc", keys(UpNextLogic.playNext(abc, item("d"))))
    }

    @Test
    fun appendKeepsPlaceOfWaitingTitle() {
        assertEquals("abc", keys(UpNextLogic.append(abc, item("a"))))
        assertEquals("abcd", keys(UpNextLogic.append(abc, item("d"))))
    }

    @Test
    fun moveStaysInBounds() {
        assertEquals("bac", keys(UpNextLogic.move(abc, "b", -1)))
        assertEquals("abc", keys(UpNextLogic.move(abc, "a", -1)))
        assertEquals("abc", keys(UpNextLogic.move(abc, "c", 1)))
        assertEquals("abc", keys(UpNextLogic.move(abc, "x", 1)))
    }

    private fun book(id: String, duration: Int = 100): AbsBook = AbsJson.decoder.decodeFromString(
        de.letzgo.abstand.data.AbsBookSerializer,
        """{"id":"$id","media":{"duration":$duration,"metadata":{"title":"$id"}}}""",
    )

    @Test
    fun nextVolumesSkipFinishedAndEbooks() {
        val books = listOf(book("1"), book("2"), book("3"), book("4", duration = 0), book("5"))
        assertEquals(listOf("5"), UpNextLogic.booksAfter("2", books) { it == "3" }.map { it.id })
        assertEquals(emptyList<String>(), UpNextLogic.booksAfter("5", books) { false }.map { it.id })
        assertEquals(emptyList<String>(), UpNextLogic.booksAfter("x", books) { false }.map { it.id })
    }

    private fun episode(id: String) = AbsPodcastEpisodeListItem("show", null, id, id, "Show", "", 10.0)

    @Test
    fun nextEpisodesRunFromOldToNew() {
        val newestFirst = listOf(episode("4"), episode("3"), episode("2"), episode("1"))
        assertEquals(listOf("3", "4"), UpNextLogic.episodesAfter(episode("2"), newestFirst) { false }.map { it.episodeId })
        assertEquals(listOf("4"), UpNextLogic.episodesAfter(episode("2"), newestFirst) { it == "show-3" }.map { it.episodeId })
        assertEquals(emptyList<String>(), UpNextLogic.episodesAfter(episode("4"), newestFirst) { false }.map { it.episodeId })
    }

    @Test
    fun wholeListGoesToTheFrontInOrder() {
        val list = listOf(item("a"), item("b"), item("c"))
        val new = listOf(item("x"), item("b"), item("y"), item("x"), item("p"))
        assertEquals("xbyac", keys(UpNextLogic.playNext(list, new, "p")))
    }

    @Test
    fun wholeListGoesToTheEndInOrder() {
        val list = listOf(item("a"), item("b"), item("c"))
        assertEquals("bcxa", keys(UpNextLogic.append(list, listOf(item("x"), item("a")), null)))
        val full = (1..UpNextLogic.MAX_ITEMS).map { item("t$it") }
        assertEquals(UpNextLogic.MAX_ITEMS, UpNextLogic.append(full, listOf(item("x")), null).size)
        assertEquals("x", UpNextLogic.playNext(full, listOf(item("x")), null).first().key)
    }

    @Test
    fun wholeListSkipsFinishedUnlessAllAre() {
        val titles = listOf(book("a", 10), book("ebook", 0), book("b", 10), book("a", 10)).map { AbsPlaylist.Item.Book(it) }
        fun ids(list: List<AbsPlaylist.Item>) = list.map { it.id }
        assertEquals(listOf("b"), ids(TitleListLogic.wanted(titles) { it == "a" }))
        assertEquals(listOf("a", "b"), ids(TitleListLogic.wanted(titles) { true }))
        assertEquals(listOf("b"), ids(TitleListLogic.toDownload(titles, { false }, { it.id == "a" }, { false })))
        assertEquals(emptyList<String>(), ids(TitleListLogic.toDownload(titles, { false }, { it.id == "a" }, { it.id == "b" })))
    }
}
