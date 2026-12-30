package de.letzgo.abstand.player

import de.letzgo.abstand.data.AbsAudioTrack
import de.letzgo.abstand.data.AbsDownloadManifest
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DownloadHandoverTest {
    @get:Rule
    val folder = TemporaryFolder()

    private fun file(name: String, size: Int): File = folder.newFile(name).apply { writeBytes(ByteArray(size)) }

    @Test
    fun streamsUntilFilesAreHandedOver() {
        val handover = DownloadHandover()
        assertFalse(handover.isActive("u1"))
        assertNull(handover.localFile("u1"))
        val f = file("1.m4a", 10)
        assertTrue(handover.use(mapOf("u1" to f)))
        assertEquals(f, handover.localFile("u1"))
        assertNull(handover.localFile("u2"))
    }

    @Test
    fun differentLengthKeepsWholeBookOnStream() {
        val handover = DownloadHandover()
        handover.noteStreamLength("u2", 21)
        assertFalse(handover.use(mapOf("u1" to file("1.m4a", 10), "u2" to file("2.m4a", 20))))
        assertFalse(handover.isActive("u1"))
        assertFalse(handover.isActive("u2"))
    }

    @Test
    fun emptyOrDeletedFileFallsBackToStream() {
        val handover = DownloadHandover()
        assertFalse(handover.use(mapOf("u1" to file("empty.m4a", 0))))
        val f = file("1.m4a", 10)
        handover.noteStreamLength("u1", 10)
        assertTrue(handover.use(mapOf("u1" to f)))
        f.delete()
        assertNull(handover.localFile("u1"))
    }

    @Test
    fun clearForgetsFilesAndLengths() {
        val handover = DownloadHandover()
        handover.noteStreamLength("u1", 99)
        handover.clear()
        assertTrue(handover.use(mapOf("u1" to file("1.m4a", 10))))
        handover.clear()
        assertFalse(handover.isActive("u1"))
    }

    @Test
    fun tracksMustHaveSameNumbersAndStarts() {
        fun stream(vararg starts: Double) = starts.mapIndexed { i, s -> AbsAudioTrack(i + 1, s, 60.0, null) }
        fun download(vararg starts: Double) = starts.mapIndexed { i, s -> AbsDownloadManifest.Track(i + 1, s, 60.0, null) }
        assertTrue(DownloadHandover.tracksMatch(stream(0.0, 60.0), download(0.0, 60.4).reversed()))
        assertFalse(DownloadHandover.tracksMatch(stream(0.0, 60.0), download(0.0)))
        assertFalse(DownloadHandover.tracksMatch(stream(0.0, 60.0), download(0.0, 62.0)))
        assertFalse(DownloadHandover.tracksMatch(emptyList(), emptyList()))
    }
}
