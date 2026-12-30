package de.letzgo.abstand.wear

import de.letzgo.abstand.watchlink.PhoneUpdate
import de.letzgo.abstand.watchlink.WatchTitle
import de.letzgo.abstand.watchlink.WatchTrack
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class WatchLibraryTest {
    @get:Rule val folder = TemporaryFolder()

    private val tracks = listOf(WatchTrack(1, 0.0, 60.0, 4, "mp3"), WatchTrack(2, 60.0, 60.0, 6, "mp3"))
    private fun contents(position: Double = 10.0, updatedAt: Long = 100, tracks: List<WatchTrack> = this.tracks) =
        PhoneUpdate.Contents("a", WatchTitle("book", title = "Buch", duration = 120.0, position = position, updatedAt = updatedAt), tracks)

    private fun library() = WatchLibrary(folder.root)

    private fun WatchLibrary.copy(stored: StoredTitle, index: Int, bytes: Int): Boolean {
        partFile(stored, tracks[index]).writeBytes(ByteArray(bytes))
        return finishTrack(stored, tracks[index])
    }

    @Test
    fun titleIsCompleteOnlyWithAllFiles() {
        val library = library()
        val stored = library.save(contents())
        assertFalse(library.copy(stored, 0, 3))
        assertEquals(3, library.loadedBytes(stored))
        assertTrue(library.copy(stored, 0, 4))
        assertFalse(library.title("book")!!.isComplete)
        assertTrue(library.copy(stored, 1, 6))
        assertTrue(library.title("book")!!.isComplete)
        assertTrue(library().title("book")!!.isComplete)
        library.remove("book")
        assertNull(library().title("book"))
    }

    @Test
    fun changedFilesStartOver() {
        val library = library()
        library.copy(library.save(contents()), 0, 4)
        assertEquals(1, library.missingTracks(library.save(contents())).size)
        assertEquals(2, library.missingTracks(library.save(contents(tracks = tracks.map { it.copy(size = it.size + 1) }))).size)
    }

    @Test
    fun openReportGrowsUntilItIsSent() {
        val library = library().apply { save(contents()) }
        library.record("book", 15.0, 5, isFinished = false, now = 1_000)
        library.record("book", 20.0, 5, isFinished = false, now = 2_000)
        val first = library.reportsToSend("a").single()
        assertEquals(10, first.listenedSeconds)
        library.record("book", 25.0, 5, isFinished = false, now = 3_000)
        assertEquals(listOf(10, 5), library.reportsToSend("a").map { it.listenedSeconds })
        library.confirmReports(listOf(first.id))
        // Ein Neustart verliert nichts.
        assertEquals(listOf(25.0), library().reportsToSend(null).map { it.position })
        assertTrue(library.reportsToSend("b").isEmpty())
    }

    @Test
    fun withoutPhoneOneReportIsEnough() {
        val library = library().apply { save(contents()) }
        repeat(50) {
            library.record("book", it.toDouble(), 5, isFinished = false, now = 1_000L + it)
            library.reportsToSend("a")
            library.notSent()
        }
        assertEquals(250, library.reportsToSend("a").single().listenedSeconds)
    }

    @Test
    fun phonePositionWinsOnlyWhenNewerAndNothingIsOpen() {
        val library = library().apply { save(contents()) }
        val phone = contents(position = 50.0, updatedAt = 200).title
        library.adoptPhonePosition(phone, isPlayingHere = true)
        assertEquals(10.0, library.title("book")!!.position, 0.0)
        library.adoptPhonePosition(phone, isPlayingHere = false)
        assertEquals(50.0, library.title("book")!!.position, 0.0)
        library.record("book", 55.0, 5, isFinished = false, now = 300)
        library.adoptPhonePosition(phone.copy(position = 1.0, updatedAt = 400), isPlayingHere = false)
        assertEquals(55.0, library.title("book")!!.position, 0.0)
        library.moveTo("book", 70.0, 500)
        assertEquals(70.0, library.title("book")!!.position, 0.0)
    }

    @Test
    fun finishedTitleStartsOver() {
        val library = library().apply { save(contents()) }
        library.record("book", 120.0, 5, isFinished = true, now = 1_000)
        assertEquals(0.0, library.title("book")!!.position, 0.0)
        assertTrue(library.reportsToSend("a").single().isFinished)
    }

    @Test
    fun wrongClockNeverGoesBackwards() {
        val library = library().apply { save(contents(updatedAt = 5_000)) }
        library.record("book", 12.0, 5, isFinished = false, now = 1_000)
        assertEquals(5_001, library.reportsToSend("a").single().updatedAt)
    }
}
