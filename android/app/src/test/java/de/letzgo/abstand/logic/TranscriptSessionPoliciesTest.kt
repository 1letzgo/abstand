package de.letzgo.abstand.logic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TranscriptSessionPoliciesTest {
    private fun ready(playback: Double, covered: Boolean = false, producing: Boolean = true, was: Boolean = false) =
        TranscriptReadinessPolicy.isReady(playback, covered, producing, runStart = 100.0, runThrough = 130.0, wasReady = was)

    @Test
    fun readyOnlyWhereTextExists() {
        assertTrue(ready(5.0, covered = true, producing = false))
        assertTrue(ready(120.0))
        assertTrue(ready(131.0))
        assertFalse(ready(120.0, producing = false))
        // Vor dem Lauf und weit dahinter fehlt Text, auch wenn anderswo Zeilen stehen.
        assertFalse(ready(50.0, was = true))
        assertFalse(ready(135.0))
        assertTrue(ready(135.0, was = true))
        assertFalse(ready(139.0, was = true))
    }

    @Test
    fun retryWaitsGrowAndResetOnProgress() {
        val gate = TranscriptRetryGate()
        var now = 0.0
        assertTrue(gate.mayStart(now))
        for (wait in listOf(5.0, 30.0, 120.0, 600.0, 600.0)) {
            gate.recordFailure(now)
            assertFalse(gate.mayStart(now + wait - 0.1))
            assertTrue(gate.mayStart(now + wait))
            now += wait
        }
        gate.allowOneAttempt()
        assertTrue(gate.mayStart(now))
        gate.recordFailure(now)
        assertFalse(gate.mayStart(now + 599))
        gate.recordProgress()
        gate.recordFailure(now)
        assertTrue(gate.mayStart(now + 5))
    }

    private fun lines(count: Int, start: Double = 0.0, seconds: Double = 2.0) = List(count) {
        val s = start + it * seconds
        PlayerTranscriptLine("l$it", listOf(PlayerTranscriptWord("w$it", "x ", s, s + seconds)), s, s + seconds)
    }

    @Test
    fun browseStaysWithinLines() {
        val l = lines(10)
        assertEquals(5.5, TeleprompterBrowse.moved(l, 3.0, 2.5)!!.position(l)!!, 1e-9)
        assertEquals(0.0, TeleprompterBrowse.moved(l, 3.0, -20.0)!!.position(l)!!, 1e-9)
        assertEquals(9.0, TeleprompterBrowse.moved(l, 3.0, 20.0)!!.position(l)!!, 1e-9)
        assertNull(TeleprompterBrowse.moved(emptyList(), 0.0, 1.0))
    }

    @Test
    fun browseFollowsItsTimeAfterRewrapAndEndsOnOtherTrack() {
        val browse = TeleprompterBrowse.moved(lines(10), 0.0, 4.0)!!
        // Zeile 4 beginnt bei 8 s; mit halb so langen Zeilen ist das Zeile 8.
        assertEquals(8.0, browse.position(lines(20, seconds = 1.0))!!, 1e-9)
        assertNull(browse.position(lines(10, start = 500.0)))
        assertNull(browse.position(emptyList()))
    }
}
