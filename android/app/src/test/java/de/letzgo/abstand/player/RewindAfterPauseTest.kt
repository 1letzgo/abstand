package de.letzgo.abstand.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RewindAfterPauseTest {
    @Test
    fun stepsFollowPauseLength() {
        val expected = mapOf(
            0L to 0.0, 9_999L to 0.0, 10_000L to 3.0, 59_999L to 3.0, 60_000L to 10.0, 599_999L to 10.0,
            600_000L to 20.0, 3_599_999L to 20.0, 3_600_000L to 30.0, 90_000_000L to 30.0, -5L to 0.0,
        )
        expected.forEach { (ms, s) -> assertEquals("$ms", s, RewindAfterPause.rewindSeconds(ms), 0.0) }
    }

    @Test
    fun targetStaysInChapterAndMedia() {
        val pause = RewindAfterPause.Pause("b|", 0, 100.0)
        assertEquals(90.0, RewindAfterPause.target(pause, "b|", 60_000, 100.0, 0.0)!!, 1e-9)
        assertEquals(95.0, RewindAfterPause.target(pause, "b|", 60_000, 100.0, 95.0)!!, 1e-9)
        assertNull(RewindAfterPause.target(pause, "b|", 60_000, 100.0, 100.0))
        assertNull(RewindAfterPause.target(pause, "other|", 60_000, 100.0, 0.0))
        // Auf einem anderen Gerät weitergehört: Stelle nicht anfassen.
        assertNull(RewindAfterPause.target(pause, "b|", 60_000, 400.0, 0.0))
        assertNull(RewindAfterPause.target(pause, "b|", 5_000, 100.0, 0.0))
        assertNull(RewindAfterPause.target(null, "b|", 60_000, 100.0, 0.0))
    }

    @Test
    fun pauseSurvivesRestart() {
        val pause = RewindAfterPause.Pause("li_1|ep|2", 1_760_000_000_000, 12.5)
        assertEquals(pause, RewindAfterPause.Pause.decode(pause.encoded()))
        assertNull(RewindAfterPause.Pause.decode("kaputt"))
        assertNull(RewindAfterPause.Pause.decode(null))
    }
}
