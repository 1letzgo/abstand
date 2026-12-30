package de.letzgo.abstand.watchlink

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WatchProtocolTest {
    private val title = WatchTitle("li_1", null, "Titel „Ä“", "Autorin", 3600.0, 120.0, 5, onPhone = true)
    private val tracks = listOf(WatchTrack(1, 0.0, 100.0, 10, "mp3"), WatchTrack(2, 100.0, 50.0, 10, "mp3"))

    @Test
    fun everyMessageSurvivesTheTrip() {
        val report = WatchReport("r1", "acc", "li_1", "ep_1", 12.5, 100.0, false, 99, 30)
        listOf(
            WatchRequest.Hello, WatchRequest.Control(WatchControl.NextRate), WatchRequest.Play("a", "b"), WatchRequest.Contents("a"),
            WatchRequest.File("a", null, 3, 500, "t1"), WatchRequest.Cover("a"), WatchRequest.Reports(listOf(report)),
        ).forEach { assertEquals(it, WatchCodec.request(WatchCodec.encode(it))) }
        listOf(
            PhoneUpdate.State(), PhoneUpdate.State("acc", WatchNowPlaying(title, "Kapitel", true, 1.5f), listOf(title), listOf(title), 10, 45),
            PhoneUpdate.Contents("acc", title, tracks, listOf(WatchChapter(0.0, "Eins"))), PhoneUpdate.ContentsMissing("k", true),
            PhoneUpdate.FileMissing("t1"), PhoneUpdate.Cover("a", "AAAA"), PhoneUpdate.PlayFailed("k"), PhoneUpdate.ReportsDone(listOf("r1")),
        ).forEach { assertEquals(it, WatchCodec.update(WatchCodec.encode(it))) }
    }

    @Test
    fun garbageAndNewerMessagesAreIgnored() {
        assertNull(WatchCodec.request(byteArrayOf(1, 2, 3)))
        assertNull(WatchCodec.request(WatchCodec.encode(PhoneUpdate.PlayFailed("k"))))
    }

    @Test
    fun aLongBookFitsIntoOneMessage() {
        val chapters = List(900) { WatchChapter(it * 61.7, "Kapitel $it: Ein ziemlich langer Name für ein Kapitel") }
        val files = List(400) { WatchTrack(it + 1, it * 100.5, 100.5, 5_000_000L + it, "mp3") }
        assertTrue(WatchCodec.encode(PhoneUpdate.Contents("acc", title, files, chapters)).size < WatchCodec.MAX_BYTES)
    }

    @Test
    fun keyMatchesThePhoneApp() {
        assertEquals("li_1", title.key)
        assertEquals("li_1", title.copy(episodeId = " ").key)
        assertEquals("li_1-ep_2", title.copy(episodeId = "ep_2").key)
        assertEquals("abc", WatchPaths.transferId(WatchPaths.FILE + "abc"))
        assertNull(WatchPaths.transferId(WatchPaths.UPDATE))
    }

    @Test
    fun positionRunsOnWithoutMessages() {
        val now = WatchNowPlaying(title, isPlaying = true, rate = 1.5f)
        assertEquals(135.0, now.positionAfter(10_000), 0.001)
        assertEquals(120.0, now.copy(isPlaying = false).positionAfter(10_000), 0.001)
        assertEquals(3600.0, now.positionAfter(99_999_999), 0.001)
    }

    @Test
    fun positionsAcrossFiles() {
        assertEquals(0 to 99.0, WatchTracks.locate(tracks, 99.0))
        assertEquals(1 to 0.0, WatchTracks.locate(tracks, 100.0))
        assertEquals(1 to 50.0, WatchTracks.locate(tracks, 999.0))
        assertEquals(0 to 0.0, WatchTracks.locate(tracks, -5.0))
        assertEquals(125.0, WatchTracks.position(tracks, 1, 25.0), 0.001)
        assertEquals("B", WatchTracks.chapter(listOf(WatchChapter(0.0, "A"), WatchChapter(60.0, "B")), 61.0))
    }

    @Test
    fun newerProgressWins() {
        val report = WatchReport("r", "acc", "li_1", null, 10.0, 100.0, updatedAt = 50)
        assertTrue(WatchProgressRules.accepts(report, null, false))
        assertTrue(WatchProgressRules.accepts(report, 49, false))
        assertFalse(WatchProgressRules.accepts(report, 50, false))
        assertFalse(WatchProgressRules.accepts(report, 1, isPlayingOnPhone = true))
        assertTrue(WatchProgressRules.adoptsPhonePosition(51, 50, false))
        assertFalse(WatchProgressRules.adoptsPhonePosition(51, 50, true))
        assertFalse(WatchProgressRules.adoptsPhonePosition(0, 0, false))
    }
}
