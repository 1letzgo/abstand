package de.letzgo.abstand.l10n

import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Jeder Text aus `tr`, `trKey` und `trCount` braucht eine deutsche Fassung mit denselben Platzhaltern. */
class GermanTextsTest {
    private val literal = Regex("\"((?:[^\"\\\\]|\\\\.)*)\"")
    private val placeholder = Regex("%\\d\\\$s|%d|%%")

    @After
    fun reset() { L10n.overrideLanguage = null }

    @Test
    fun everyTextHasAGermanVersion() {
        val used = usedKeys()
        assertTrue("Quelltext nicht gefunden", used.size > 700)
        val missing = used.filterKeys { it !in GermanTexts.table }
        assertTrue("Ohne deutsche Fassung:\n" + missing.entries.joinToString("\n") { "${it.value}: ${it.key}" }, missing.isEmpty())
        val unused = GermanTexts.table.keys - used.keys
        assertTrue("Nicht mehr benutzt:\n" + unused.joinToString("\n"), unused.isEmpty())
    }

    @Test
    fun placeholdersMatch() {
        GermanTexts.table.forEach { (english, german) ->
            assertEquals(english, placeholders(english), placeholders(german))
        }
    }

    @Test
    fun languageAndPlurals() {
        L10n.overrideLanguage = "de"
        assertEquals("1 Folge", trCount(1, "%d episode", "%d episodes"))
        assertEquals("3 Folgen", trCount(3, "%d episode", "%d episodes"))
        assertEquals("Kapitel 4", tr("Chapter %1\$s", 4))
        L10n.overrideLanguage = "fr"
        assertEquals("Chapter 4", tr("Chapter %1\$s", 4))
    }

    /** `%%` zählt nur in Texten mit Argumenten; dort muss es auf beiden Seiten stehen. */
    private fun placeholders(text: String): Set<String> = placeholder.findAll(text).map { it.value }.toSet()

    private fun usedKeys(): Map<String, String> {
        val root = listOf("src/main/java/de/letzgo/abstand", "app/src/main/java/de/letzgo/abstand").map(::File).first { it.isDirectory }
        val keys = sortedMapOf<String, String>()
        root.walk().filter { it.extension == "kt" && it.parentFile.name != "l10n" }.forEach { file ->
            val source = file.readText()
            Regex("\\btr(?:Key)?\\(\\s*").findAll(source).forEach { call -> firstArgument(source, call.range.last + 1).forEach { keys[it] = file.name } }
            Regex("\\btrCount\\(").findAll(source).forEach { call ->
                literal.findAll(source, call.range.last + 1).take(2).forEach { keys[unescape(it.groupValues[1])] = file.name }
            }
        }
        return keys
    }

    /** Alle Texte im ersten Argument (auch `if (a) "x" else "y"`). */
    private fun firstArgument(source: String, start: Int): List<String> {
        val found = mutableListOf<String>()
        var index = start
        var depth = 0
        while (index < source.length) {
            when (source[index]) {
                '"' -> {
                    val match = literal.matchAt(source, index) ?: return found
                    found += unescape(match.groupValues[1])
                    index = match.range.last
                }
                '(', '{' -> depth++
                ')', '}' -> if (depth-- == 0) return found
                ',' -> if (depth == 0) return found
            }
            index++
        }
        return found
    }

    private fun unescape(text: String): String = text.replace("\\$", "$").replace("\\\"", "\"").replace("\\n", "\n")
}
