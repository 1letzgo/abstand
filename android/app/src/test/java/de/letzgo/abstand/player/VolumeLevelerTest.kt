package de.letzgo.abstand.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.log10
import kotlin.math.sin
import kotlin.math.sqrt

class VolumeLevelerTest {
    private val rate = 16_000

    /** Lautstärke (dBFS) der letzten Sekunde und höchste Spitze nach [seconds] Ton. */
    private fun run(leveler: VolumeLeveler, amplitude: Double, seconds: Int = 12): Pair<Double, Double> {
        val frame = DoubleArray(1)
        var sum = 0.0
        var peak = 0.0
        val total = rate * seconds
        for (i in 0 until total) {
            frame[0] = amplitude * sin(2 * PI * 220 * i / rate)
            leveler.process(frame)
            peak = maxOf(peak, abs(frame[0]))
            if (i >= total - rate) sum += frame[0] * frame[0]
        }
        return 20 * log10(sqrt(sum / rate)) to peak
    }

    private fun leveler() = VolumeLeveler(rate, 1).apply { enabled = true }

    @Test
    fun quietAndLoudEndUpClose() {
        val quiet = run(leveler(), 0.06).first
        val loud = run(leveler(), 0.45).first
        assertTrue("$quiet vs $loud", abs(quiet - loud) < 1.5)
        assertEquals(VolumeLeveler.TARGET_DB, quiet, 1.0)
    }

    @Test
    fun boostIsLimitedAndSilenceStaysSilent() {
        val veryQuiet = run(leveler(), 0.01)
        assertEquals(-43.0 + VolumeLeveler.MAX_BOOST_DB, veryQuiet.first, 0.5)
        val noise = run(leveler(), 0.001)
        assertEquals("unter der Schwelle nichts anheben", -63.0, noise.first, 0.5)
    }

    @Test
    fun suddenLoudPassageNeverClips() {
        val l = leveler()
        run(l, 0.03)
        val (_, peak) = run(l, 0.95, seconds = 1)
        assertTrue("$peak", peak <= VolumeLeveler.CEILING + 1e-9)
    }

    @Test
    fun switchingOffGlidesBackToUntouched() {
        val l = leveler()
        run(l, 0.05)
        l.enabled = false
        run(l, 0.05, seconds = 4)
        assertTrue(l.isIdle)
    }
}
