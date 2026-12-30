package de.letzgo.abstand.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SleepAutomationTest {
    private val night = SleepNightWindow(22 * 60, 6 * 60)

    @Test
    fun windowAcrossMidnight() {
        assertTrue(night.contains(22 * 60))
        assertTrue(night.contains(0))
        assertTrue(night.contains(5 * 60 + 59))
        assertFalse(night.contains(6 * 60))
        assertFalse(night.contains(12 * 60))
        assertEquals(7 * 60, night.minutesUntilEnd(23 * 60))
        assertEquals("06:00", SleepNightWindow.clockLabel(night.untilMinutes))
        assertTrue(SleepNightWindow(13 * 60, 15 * 60).contains(14 * 60))
        assertFalse(SleepNightWindow(13 * 60, 15 * 60).contains(15 * 60))
    }

    @Test
    fun turningOffHoldsUntilTheWindowEnds() {
        var now = 23 * 60 * 60_000L
        val automation = SleepNightAutomation({ now }, { ((it / 60_000) % (24 * 60)).toInt() })
        assertEquals(30, automation.durationToStart(true, night, 30))
        assertNull(automation.durationToStart(false, night, 30))
        automation.userTurnedOff(night)
        now += 2 * 60 * 60_000L
        assertNull(automation.durationToStart(true, night, 30))
        now += 22 * 60 * 60_000L // nächster Abend, 23 Uhr
        assertEquals(30, automation.durationToStart(true, night, 30))
        automation.userTurnedOff(night)
        automation.userStartedTimer()
        assertEquals(30, automation.durationToStart(true, night, 30))
    }

    @Test
    fun shakeNeedsSeveralJolts() {
        val detector = ShakeDetector()
        assertFalse(detector.onSample(0f, 0f, 9.81f, 0))
        // Ein Stoß beim Ablegen, viele Messwerte hintereinander.
        for (t in 0L..80L step 20) assertFalse(detector.onSample(25f, 0f, 9.81f, t))
        assertFalse(detector.onSample(25f, 0f, 0f, 5_000))
        assertFalse(detector.onSample(-25f, 0f, 0f, 5_200))
        assertTrue(detector.onSample(25f, 0f, 0f, 5_400))
        assertFalse(detector.onSample(-25f, 0f, 0f, 5_600))
    }

    @Test
    fun shakeWindowOfTheTimer() {
        var now = 0L
        val timer = SleepTimer { now }
        timer.setMode(SleepTimerMode.Minutes(10))
        timer.applyRemaining(600.0, isPlaying = true)
        assertFalse(timer.acceptsShake())
        now = 545_000
        assertTrue(timer.acceptsShake())
        now = 600_000
        timer.markExpired()
        now = 650_000
        assertTrue(timer.acceptsShake())
        now = 661_000
        assertFalse(timer.acceptsShake())
    }
}
