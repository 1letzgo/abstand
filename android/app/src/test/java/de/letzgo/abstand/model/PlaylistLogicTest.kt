package de.letzgo.abstand.model

import de.letzgo.abstand.data.AbsApiClient
import de.letzgo.abstand.data.AbsJson
import de.letzgo.abstand.data.AbsPlaylist
import de.letzgo.abstand.data.AbsPlaylistSerializer
import de.letzgo.abstand.data.TitleListEditTarget
import de.letzgo.abstand.data.TitleListRequests
import de.letzgo.abstand.data.TitleListTarget
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaylistLogicTest {
    private fun book(id: String) =
        """{"libraryItemId":"$id","libraryItem":{"id":"$id","libraryId":"lib","mediaType":"book","media":{"metadata":{"title":"T-$id","authorName":"A"},"duration":10}}}"""

    private fun episode(show: String, id: String) =
        """{"libraryItemId":"$show","episodeId":"$id","episode":{"id":"$id","libraryItemId":"$show","title":"E-$id","duration":60},
           "libraryItem":{"id":"$show","libraryId":"pod","mediaType":"podcast","media":{"metadata":{"title":"Show"}}}}"""

    private fun playlist(vararg items: String, id: String = "p1"): AbsPlaylist = AbsJson.decoder.decodeFromString(
        AbsPlaylistSerializer, """{"id":"$id","libraryId":"lib","name":"Mix","items":[${items.joinToString(",")}]}""",
    )

    @Test
    fun decodesBooksAndEpisodesAndSkipsBrokenItems() {
        val books = playlist(book("a"), """{"libraryItemId":"weg"}""", "null", book("b"), book("a"))
        assertEquals(listOf("a", "b"), books.items.map { it.id })
        assertEquals("T-a", books.items[0].title)
        assertEquals("2 books", books.countLabel)
        val eps = playlist(episode("s", "e1"))
        assertEquals("s-e1", eps.items.single().id)
        assertEquals("Show", eps.items.single().subtitle)
        assertEquals("1 episode", eps.countLabel)
        assertTrue(eps.containsEpisodes)
    }

    @Test
    fun queueContinuesOnlyBehindCurrentTitle() {
        val p = playlist(book("a"), book("b"), book("c"), book("d"))
        val q = PlaylistQueue(p, "a")
        assertEquals("b", q.next("a", { true }, { false })?.id)
        assertEquals("fertige überspringen", "d", q.next("a", { it.id != "c" }, { it.id == "b" })?.id)
        assertNull("anderer Titel endet", q.next("c", { true }, { false }))
        assertNull(PlaylistQueue(p, "d").next("d", { true }, { false }))
    }

    @Test
    fun startingATitleSelectsOrEndsTheQueue() {
        val p = playlist(book("a"), book("b"))
        val running = PlaylistQueue(p, "a")
        assertSame("Pause und Weiter behalten die Liste", running, PlaylistQueue.afterStart(running, null, "a"))
        assertEquals(PlaylistQueue(p, "b"), PlaylistQueue.afterStart(null, p, "b"))
        assertNull("fremder Titel beendet sie", PlaylistQueue.afterStart(running, p, "x"))
    }

    @Test
    fun playStartsWithFirstUnfinishedOrFromTheTop() {
        val p = playlist(book("a"), book("b"))
        assertEquals("b", PlaylistQueue.firstItem(p, { true }, { it.id == "a" })?.id)
        assertEquals("a", PlaylistQueue.firstItem(p, { true }, { true })?.id)
        assertNull(PlaylistQueue.firstItem(p, { false }, { false }))
    }

    @Test
    fun requestBodiesOmitMissingEpisode() {
        val bookTarget = TitleListTarget("lib", "a", null, "T")
        assertEquals("""{"name":"N","libraryId":"lib","items":[{"libraryItemId":"a"}]}""", TitleListRequests.createPlaylist("N", bookTarget).toString())
        val rows = TitleListEditTarget.of(playlist(episode("s", "e1"))).rows
        assertEquals("""{"name":"N","items":[{"libraryItemId":"s","episodeId":"e1"}]}""", TitleListRequests.updatePlaylist("N", rows).toString())
        assertEquals("""{"name":"N","books":["a","b"]}""", TitleListRequests.updateCollection("N", listOf("a", "b")).toString())
    }

    @Test
    fun clientUsesTheServerRoutes() = runBlocking {
        val server = MockWebServer().also { it.start() }
        try {
            val c = AbsApiClient(server.url("/").toString().trimEnd('/'), "t", null, http = OkHttpClient())
            repeat(6) { server.enqueue(MockResponse.Builder().body("{}").build()) }
            c.addPlaylistItem("p", TitleListTarget("lib", "s", "e", "T"))
            c.removePlaylistItem("p", "s", "e")
            c.removePlaylistItem("p", "a", null)
            c.deletePlaylist("p")
            c.addCollectionBook("k", "a")
            c.removeCollectionBook("k", "a")
            val seen = List(6) { server.takeRequest().let { r -> "${r.method} ${r.url.encodedPath}" } }
            assertEquals(
                listOf(
                    "POST /api/playlists/p/item", "DELETE /api/playlists/p/item/s/e", "DELETE /api/playlists/p/item/a",
                    "DELETE /api/playlists/p", "POST /api/collections/k/book", "DELETE /api/collections/k/book/a",
                ),
                seen,
            )
        } finally {
            server.close()
        }
    }

    /** Ein Titel aus der Warteschlange unterbricht die Playlist nur. */
    @Test
    fun detourReturnsToThePlaylist() {
        val q = PlaylistQueue(playlist(book("a"), book("b"), book("c")), "a", detourKey = "x")
        assertEquals("b", q.next("x", { true }, { false })?.id)
        assertSame(q, PlaylistQueue.afterStart(q, null, "x"))
        assertEquals(listOf("c"), q.copy(currentKey = "b", detourKey = "c").upcoming("b", { true }, { false }).map { it.id })
        assertEquals(emptyList<String>(), q.copy(detourKey = "c", currentKey = "b").upcoming("c", { true }, { false }).map { it.id })
    }
}
