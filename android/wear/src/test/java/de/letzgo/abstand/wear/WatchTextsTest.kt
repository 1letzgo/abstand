package de.letzgo.abstand.wear

import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File
import java.util.Locale

/** Wie `GermanTextsTest` der Handy-App: jeder Text hat eine deutsche Fassung, keine liegt ungenutzt herum. */
class WatchTextsTest {
    private val placeholder = Regex("%\\d\\$[sd]|%%")

    @Test
    fun everyTextHasAGermanVersion() {
        val root = listOf("src/main/java", "wear/src/main/java").map(::File).first { it.isDirectory }
        val used = root.walk().filter { it.extension == "kt" && it.name != "WatchTexts.kt" }
            .flatMap { Regex("\\btr\\(\"((?:[^\"\\\\]|\\\\.)*)\"").findAll(it.readText()) }
            .map { it.groupValues[1].replace("\\$", "$") }.toSortedSet()
        assertEquals(used, WatchTexts.german.keys.toSortedSet())
        WatchTexts.german.forEach { (english, german) ->
            assertEquals(english, placeholder.findAll(english).map { it.value }.toSet(), placeholder.findAll(german).map { it.value }.toSet())
        }
    }

    @Test
    fun followsTheLanguageOfTheWatch() {
        val before = Locale.getDefault()
        try {
            Locale.setDefault(Locale.GERMANY)
            assertEquals("noch 5 Min.", tr("%1\$s left", tr("%1\$d min", 5)))
            Locale.setDefault(Locale.FRANCE)
            assertEquals("Copying: 7 %", tr("Copying: %1\$d %%", 7))
        } finally {
            Locale.setDefault(before)
        }
    }
}
