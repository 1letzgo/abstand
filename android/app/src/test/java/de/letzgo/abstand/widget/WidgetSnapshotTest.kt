package de.letzgo.abstand.widget

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WidgetSnapshotTest {
    private val shown = WidgetSnapshot("b1", "Title", "Author", position = 100.0, duration = 1000.0, isPlaying = true)

    @Test
    fun progressStaysWithinBounds() {
        assertEquals(100, shown.permille)
        assertEquals(1000, shown.copy(position = 2000.0).permille)
        assertEquals(0, shown.copy(duration = 0.0).permille)
        assertEquals(0.0, shown.copy(position = 2000.0).remaining, 0.0)
    }

    @Test
    fun redrawsOnVisibleChangesAndOncePerMinute() {
        assertTrue(shown.needsRedraw(null))
        assertFalse(shown.copy(position = 130.0).needsRedraw(shown))
        assertTrue(shown.copy(position = 160.0).needsRedraw(shown))
        assertTrue(shown.copy(position = 20.0).needsRedraw(shown))
        assertTrue(shown.copy(isPlaying = false).needsRedraw(shown))
        assertTrue(shown.copy(title = "Other").needsRedraw(shown))
    }
}
