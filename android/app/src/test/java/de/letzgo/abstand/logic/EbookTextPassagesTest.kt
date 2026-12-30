package de.letzgo.abstand.logic

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Welche eBook-Sätze der Teleprompter zeigt und wie sie sich mit dem erkannten Text mischen. */
class EbookTextPassagesTest {
    private fun index(vararg sentences: String) = EbookReadAlongIndex.Builder().apply {
        sentences.forEach { addSegment(it) }
    }.build()

    /** Jedes eBook-Wort dauert 0,5 s; [flags] je Wort: 1 = erkannt. */
    private fun alignment(index: EbookReadAlongIndex, flags: String, positions: List<Int> = flags.indices.toList()): EbookTrackAlignment =
        EbookTrackAlignment(
            ebookWordCount = index.words.size,
            spokenWordCount = positions.size,
            spokenEnd = positions.size * 0.5,
            words = positions.toIntArray(),
            starts = FloatArray(positions.size) { positions[it] * 0.5f },
            ends = FloatArray(positions.size) { positions[it] * 0.5f + 0.5f },
            flags = ByteArray(positions.size) { flags[it].digitToInt().toByte() },
        )

    private fun spoken(count: Int) = List(count) { AlignmentInputWord("w", it * 0.5, it * 0.5 + 0.5) }

    private fun text(d: EbookDisplayWords) = d.words.joinToString("") { it.text }

    @Test
    fun reliableSentenceUsesEbookTextWithGlobalTimes() {
        val index = index("Als Gregor eines Morgens erwachte.")
        val d = EbookTextPassages.displayWords(alignment(index, "11011"), index, spoken(5), 100.0)
        assertEquals("Als Gregor eines Morgens erwachte. ", text(d))
        assertEquals(listOf("e-0", "e-1", "e-2", "e-3", "e-4"), d.words.map { it.id })
        assertEquals(listOf(EbookDisplayWords.Span(100.0, 102.5)), d.spans)
    }

    @Test
    fun poorlyRecognisedOrIncompleteSentenceStaysTranscript() {
        val index = index("Als Gregor eines Morgens erwachte.")
        assertTrue(EbookTextPassages.displayWords(alignment(index, "10001"), index, spoken(5), 0.0).words.isEmpty())
        assertTrue(EbookTextPassages.displayWords(alignment(index, "1111", listOf(0, 1, 2, 4)), index, spoken(5), 0.0).words.isEmpty())
    }

    @Test
    fun insertedSpeechKeepsTranscript() {
        // 5 Buchwörter, aber 25 gesprochene in derselben Zeit: der Sprecher weicht ab.
        val index = index("Als Gregor eines Morgens erwachte.")
        val many = List(25) { AlignmentInputWord("w", it * 0.1, it * 0.1 + 0.1) }
        assertTrue(EbookTextPassages.displayWords(alignment(index, "11111"), index, many, 0.0).words.isEmpty())
    }

    @Test
    fun shortSentenceNeedsReliableNeighbours() {
        val index = index("Er sah sich um.", "Ach Gott.", "Was für ein Beruf.")
        val between = EbookTextPassages.displayWords(alignment(index, "1111001111"), index, spoken(10), 0.0)
        assertEquals("Er sah sich um. Ach Gott. Was für ein Beruf. ", text(between))
        assertEquals(1, between.spans.size)
        val atEdge = EbookTextPassages.displayWords(alignment(index, "1111000001"), index, spoken(10), 0.0)
        assertEquals("Er sah sich um. ", text(atEdge))
    }

    @Test
    fun hyphenAndOpeningQuotesStayWithTheirWord() {
        val index = index("Die S-Bahn hielt und er rief „Halt” laut.")
        val d = EbookTextPassages.displayWords(alignment(index, "1".repeat(index.words.size)), index, spoken(index.words.size), 0.0)
        assertTrue(d.words.any { it.text == "S-Bahn " })
        assertTrue(d.words.any { it.text == "„Halt” " })
        assertTrue(d.words.none { it.text.trimEnd().endsWith("„") })
    }

    @Test
    fun strayWordsBetweenConsecutiveSentencesAreDropped() {
        val index = index("Er sah sich um.", "Was für ein Beruf.")
        // Zweiter Satz erst ab 6 s; dazwischen erkannte Wörter.
        val starts = floatArrayOf(0f, 0.5f, 1f, 1.5f, 6f, 6.5f, 7f, 7.5f)
        val alignment = EbookTrackAlignment(8, 8, 8.0, IntArray(8) { it }, starts, FloatArray(8) { starts[it] + 0.5f }, ByteArray(8) { 1 })
        fun spans(gapWords: Int): Int {
            val spoken = (starts.map { AlignmentInputWord("w", it.toDouble(), it + 0.5) } +
                List(gapWords) { AlignmentInputWord("g", 3.0 + it * 0.5, 3.4 + it * 0.5) }).sortedBy { it.start }
            return EbookTextPassages.displayWords(alignment, index, spoken, 100.0).spans.size
        }
        assertEquals(1, spans(1))
        assertEquals(2, spans(4))
    }

    @Test
    fun foreignAlignmentIsIgnored() {
        val index = index("Als Gregor erwachte.")
        val other = index("Ganz anderer Text mit mehr Wörtern.")
        assertTrue(EbookTextPassages.displayWords(alignment(other, "111111"), index, spoken(6), 0.0).words.isEmpty())
    }

    @Test
    fun mergedKeepsRecognisedWordsOutsideEbookSpans() {
        val recognized = List(4) { PlayerTranscriptWord("c-$it", "r$it ", it.toDouble(), it + 1.0) }
        val display = EbookDisplayWords(
            listOf(PlayerTranscriptWord("e-0", "A ", 1.0, 2.0), PlayerTranscriptWord("e-1", "b. ", 2.0, 3.0)),
            listOf(EbookDisplayWords.Span(1.0, 3.0)),
        )
        assertEquals(listOf("c-0", "e-0", "e-1", "c-3"), PlayerTranscriptTimeline.merged(display, recognized).map { it.id })
    }
}
