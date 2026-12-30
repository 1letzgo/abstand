package de.letzgo.abstand.logic

/**
 * eBook-Text für den Teleprompter: aus dem Abgleich eines Tracks nur die Sätze, die sicher so gesprochen
 * wurden. Überall sonst (Ansagen, freie Stellen, Lücken im Abgleich) bleibt der erkannte Text stehen.
 */
object EbookTextPassages {
    /** Mindestanteil direkt erkannter Wörter eines Satzes. */
    const val MINIMUM_RECOGNIZED_SHARE = 0.5
    /** Reicht, wenn beide Nachbarsätze sicher sind. */
    const val MINIMUM_SHARE_BETWEEN_RELIABLE = 0.25
    const val SHORT_SENTENCE_WORDS = 4
    /** Größte Lücke zwischen zwei sicheren Sätzen, in der kein erkannter Text eingeschoben wird. */
    const val MAX_JOIN_GAP_SECONDS = 1.5
    /** Zwischen im Buch direkt aufeinanderfolgenden Sätzen sind so wenige Wörter Erkennungsreste. */
    const val MAX_STRAY_WORDS = 2
    /** Zusammengesetzte Wörter („don't", „S-Bahn") bleiben bis zu dieser Länge ein Anzeigewort. */
    private const val MAX_JOINED_WORD_LENGTH = 24
    private const val OPENING_MARKS = "„“‚‘»«›‹\"'([{¿¡"

    private class Candidate(val first: Int, val last: Int, val share: Double)

    /** [recognized]: Erkennungswörter in lokalen Track-Sekunden, nach Startzeit sortiert. */
    fun displayWords(
        alignment: EbookTrackAlignment,
        index: EbookReadAlongIndex,
        recognized: List<AlignmentInputWord>,
        globalOffset: Double,
    ): EbookDisplayWords {
        if (alignment.isEmpty || alignment.ebookWordCount != index.words.size) return EbookDisplayWords(emptyList(), emptyList())
        val reliable = reliableSentences(candidates(alignment, index, recognized))
        val words = ArrayList<PlayerTranscriptWord>()
        val spans = ArrayList<EbookDisplayWords.Span>()
        var previousNumber = -2
        for (sentence in reliable) {
            val number = index.words[alignment.words[sentence.first]].sentence
            val start = globalOffset + alignment.starts[sentence.first].toDouble()
            val end = globalOffset + alignment.ends[sentence.last].toDouble()
            words.addAll(sentenceWords(alignment, index, sentence, globalOffset))
            val previous = spans.lastOrNull()
            val joins = previous != null && (
                start - previous.end <= MAX_JOIN_GAP_SECONDS ||
                    number == previousNumber + 1 &&
                    spokenCount(recognized, previous.end - globalOffset, start - globalOffset) <= MAX_STRAY_WORDS
                )
            previousNumber = number
            if (previous != null && joins) {
                spans[spans.size - 1] = previous.copy(end = end)
            } else {
                spans.add(EbookDisplayWords.Span(start, end))
            }
        }
        return EbookDisplayWords(words, spans)
    }

    /** Je vollständig ausgerichtetem Satz (Nummer → Bereich im Abgleich) der Anteil erkannter Wörter. */
    private fun candidates(
        alignment: EbookTrackAlignment,
        index: EbookReadAlongIndex,
        recognized: List<AlignmentInputWord>,
    ): Map<Int, Candidate> {
        val out = LinkedHashMap<Int, Candidate>()
        val positions = alignment.words
        var i = 0
        while (i < positions.size) {
            val sentence = index.words[positions[i]].sentence
            var last = i
            while (last + 1 < positions.size && index.words[positions[last + 1]].sentence == sentence) last += 1
            val range = index.wordRange(sentence)
            val size = range.last - range.first + 1
            // Streng aufsteigend: gleiche Anzahl heißt jedes Wort des Satzes ist da.
            if (last - i + 1 == size) {
                val spoken = spokenCount(recognized, alignment.starts[i].toDouble(), alignment.ends[last].toDouble())
                if (spoken <= size * 1.6 + 3) {
                    val matched = (i..last).count { alignment.flags[it].toInt() == 1 }
                    out[sentence] = Candidate(i, last, matched.toDouble() / size)
                }
            }
            i = last + 1
        }
        return out
    }

    private fun reliableSentences(candidates: Map<Int, Candidate>): List<Candidate> {
        fun isReliable(sentence: Int) = (candidates[sentence]?.share ?: 0.0) >= MINIMUM_RECOGNIZED_SHARE
        return candidates.entries.filter { (sentence, c) ->
            isReliable(sentence) || (
                (c.last - c.first + 1 <= SHORT_SENTENCE_WORDS || c.share >= MINIMUM_SHARE_BETWEEN_RELIABLE) &&
                    isReliable(sentence - 1) && isReliable(sentence + 1)
                )
        }.map { it.value }
    }

    /** Erkannte Wörter, deren Mitte in `start…end` liegt. */
    private fun spokenCount(recognized: List<AlignmentInputWord>, start: Double, end: Double): Int {
        fun firstAtOrAfter(time: Double): Int {
            var low = 0
            var high = recognized.size
            while (low < high) {
                val mid = (low + high) / 2
                if ((recognized[mid].start + recognized[mid].end) / 2 < time) low = mid + 1 else high = mid
            }
            return low
        }
        return firstAtOrAfter(end) - firstAtOrAfter(start)
    }

    private fun sentenceWords(
        alignment: EbookTrackAlignment,
        index: EbookReadAlongIndex,
        sentence: Candidate,
        globalOffset: Double,
    ): List<PlayerTranscriptWord> {
        val out = ArrayList<PlayerTranscriptWord>(sentence.last - sentence.first + 1)
        var opening = ""
        for (i in sentence.first..sentence.last) {
            val position = alignment.words[i]
            var text = opening + collapsedWhitespace(index.words[position].display)
            // Öffnende Zeichen gehören zum nächsten Wort, sonst stünden sie allein am Zeilenende.
            val split = if (i < sentence.last) openingMarksStart(text) else text.length
            opening = text.substring(split)
            text = text.substring(0, split)
            val start = globalOffset + alignment.starts[i].toDouble()
            val end = maxOf(start, globalOffset + alignment.ends[i].toDouble())
            val previous = out.lastOrNull()
            if (previous != null && !previous.text.endsWith(' ') && previous.text.length + text.length <= MAX_JOINED_WORD_LENGTH) {
                out[out.size - 1] = previous.copy(text = previous.text + text, globalEnd = end)
            } else {
                out.add(PlayerTranscriptWord("e-$position", text, start, end))
            }
        }
        return out
    }

    /** Beginn der öffnenden Zeichen hinter dem letzten Leerzeichen; Länge des Texts, wenn dort keine stehen. */
    private fun openingMarksStart(text: String): Int {
        val space = text.lastIndexOf(' ')
        if (space < 0 || space == text.length - 1) return text.length
        return if (text.substring(space + 1).all { it in OPENING_MARKS }) space + 1 else text.length
    }

    private fun collapsedWhitespace(text: String): String {
        val out = StringBuilder(text.length)
        for (c in text) {
            if (c.isWhitespace()) {
                if (out.isEmpty() || out.last() != ' ') out.append(' ')
            } else {
                out.append(c)
            }
        }
        return out.toString()
    }
}
