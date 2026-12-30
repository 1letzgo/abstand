package de.letzgo.abstand.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CastQueueTest {
    @Test
    fun windowStartsAtTheRequestedTrackAndStopsAtTheEnd() {
        assertEquals(0..2, CastQueue.window(3, 0))
        assertEquals(2..2, CastQueue.window(3, 2))
        assertEquals(10..49, CastQueue.window(300, 10))
        assertEquals(290..299, CastQueue.window(300, 290))
        assertEquals(2..2, CastQueue.window(3, 99))
        assertTrue(CastQueue.window(0, 0).isEmpty())
    }

    @Test
    fun nextTrackIsLoadedAfterAWindowButNotAfterTheLastTrack() {
        assertEquals(50, CastQueue.nextIndex(300, 49))
        assertNull(CastQueue.nextIndex(300, 299))
        assertNull(CastQueue.nextIndex(1, 0))
    }

    @Test
    fun speedStaysWithinWhatTheDeviceSupports() {
        assertEquals(2f, CastQueue.speed(3.5f))
        assertEquals(0.5f, CastQueue.speed(0.25f))
        assertEquals(1.25f, CastQueue.speed(1.25f))
    }
}
