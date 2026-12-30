package de.letzgo.abstand.transcript

import de.letzgo.abstand.logic.speech.SpeechTranscriptionLocaleResolver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** Mitlesen erkennt nie in einer falschen Sprache, wenn die Buchsprache bekannt ist. */
class ReadAlongLanguageTest {
    private val german = listOf(Locale.GERMANY)

    @Test
    fun knownLanguageReadsCodesAndNames() {
        assertEquals("bg", TranscriptionModelSelection.knownLanguage("bg"))
        assertEquals("bg", TranscriptionModelSelection.knownLanguage("Bulgarian"))
        assertEquals("ca", TranscriptionModelSelection.knownLanguage("Catalan"))
        assertNull(TranscriptionModelSelection.knownLanguage(null))
        assertNull(TranscriptionModelSelection.knownLanguage(""))
        assertNull(TranscriptionModelSelection.knownLanguage("unabridged"))
    }

    @Test
    fun knownLanguageWithoutModelIsRefused() {
        for (tag in listOf("he", "Bulgarian")) {
            assertThrows(tag, SpeechTranscriptionLocaleResolver.LocaleNotSupportedException::class.java) {
                TranscriptionModelSelection.selectForReadAlong(tag, german)
            }
        }
    }

    @Test
    fun namedLanguageWithModelIsUsed() {
        val s = TranscriptionModelSelection.selectForReadAlong("Catalan", german)
        assertEquals("ca", s.localeIdentifier)
        assertFalse(s.usedFallback)
    }

    @Test
    fun unreadableLanguageFallsBackToDevice() {
        val s = TranscriptionModelSelection.selectForReadAlong("unabridged", german)
        assertEquals("de", s.localeIdentifier)
        assertTrue(s.usedFallback)
    }
}
