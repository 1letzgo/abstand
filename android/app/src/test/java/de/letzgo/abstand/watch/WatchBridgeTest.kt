package de.letzgo.abstand.watch

import de.letzgo.abstand.data.AbsDownloadManifest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class WatchBridgeTest {
    @get:Rule val folder = TemporaryFolder()

    private val manifest = AbsDownloadManifest(
        format = 1, libraryItemId = "b", libraryId = null, displayTitle = "Buch", displayAuthor = null, playSessionId = null, savedAtEpoch = 0.0,
        audioFileExtension = "mp3", totalDuration = 30.0,
        tracks = listOf(AbsDownloadManifest.Track(2, 10.0, 20.0, null), AbsDownloadManifest.Track(1, 0.0, 10.0, null)),
    )

    @Test
    fun watchGetsOnlyCompleteTitles() {
        File(folder.root, "track_1.mp3").writeBytes(ByteArray(3))
        assertTrue(WatchBridge.tracks(folder.root, manifest).isEmpty())
        File(folder.root, "track_2.mp3").writeBytes(ByteArray(5))
        assertEquals(listOf(1 to 3L, 2 to 5L), WatchBridge.tracks(folder.root, manifest).map { it.index to it.size })
    }

    @Test
    fun accountFingerprintHidesServerAndName() {
        val fingerprint = WatchBridge.fingerprint("https://abs.example.org|daniel")
        assertEquals(fingerprint, WatchBridge.fingerprint("https://abs.example.org|daniel"))
        assertNotEquals(fingerprint, WatchBridge.fingerprint("https://abs.example.org|clara"))
        assertFalse(fingerprint.contains("example") || fingerprint.contains("daniel"))
    }
}
