package de.letzgo.abstand.logic

/** Reine Entscheidungen des Mitlesens: wann Text gezeigt, wann neu erkannt und wo geblättert wird. */
object TranscriptReadinessPolicy {
    /** Ein bereits mitlaufender Text bleibt stehen, bis die Hörstelle so weit vor dem Stand liegt. */
    const val HOLD_SECONDS = 8.0

    /**
     * Liegt für die Hörstelle Text vor? [covered]: im Transkript abgedeckt. Sonst zählt der laufende Lauf
     * ([runStart] … [runThrough]), wenn er die Stelle erreicht hat. [wasReady] gilt nur für denselben Lauf.
     */
    fun isReady(playback: Double, covered: Boolean, isProducing: Boolean, runStart: Double, runThrough: Double, wasReady: Boolean): Boolean {
        if (covered) return true
        if (!isProducing || playback < runStart - 1) return false
        return playback <= runThrough + if (wasReady) HOLD_SECONDS else 1.0
    }
}

/** Wartezeiten nach gescheiterter Erkennung, sonst setzte jeder Player-Tick sie sofort neu an. */
class TranscriptRetryGate {
    private var failures = 0
    private var blockedUntil = 0.0

    fun mayStart(now: Double): Boolean = now >= blockedUntil

    fun recordFailure(now: Double) {
        blockedUntil = now + WAIT_SECONDS[minOf(failures, WAIT_SECONDS.size - 1)]
        failures += 1
    }

    fun recordProgress() {
        failures = 0
        blockedUntil = 0.0
    }

    /** Selbst gewählte neue Stelle: sofort ein Versuch, die Reihe der Fehler zählt aber weiter. */
    fun allowOneAttempt() {
        blockedUntil = 0.0
    }

    companion object {
        val WAIT_SECONDS = listOf(5.0, 30.0, 120.0, 600.0)
        /** So viel verarbeiteter Ton gilt als Erfolg. */
        const val PROGRESS_SECONDS = 30.0
        const val JUMP_SECONDS = 15.0
    }
}

/** Beim Blättern gewählte Zeile; wird beim Neuumbruch über die Zeit wiedergefunden. */
class TeleprompterBrowse(private val lines: List<PlayerTranscriptLine>, private val position: Double) {
    /** Zeilenposition in [current]; `null`, wenn die Stelle dort nicht vorkommt (anderer Track). */
    fun position(current: List<PlayerTranscriptLine>): Double? {
        if (current === lines) return position
        val whole = position.toInt()
        val anchor = lines.getOrNull(whole) ?: return null
        if (current.isEmpty() || anchor.globalStart < current.first().globalStart - TOLERANCE_SECONDS ||
            anchor.globalStart > current.last().globalEnd + TOLERANCE_SECONDS
        ) return null
        return minOf(current.size - 1.0, PlayerTranscriptTimeline.activeLineIndex(current, anchor.globalStart + 0.001) + (position - whole))
    }

    companion object {
        private const val TOLERANCE_SECONDS = 5.0

        fun moved(lines: List<PlayerTranscriptLine>, from: Double, byLines: Double): TeleprompterBrowse? =
            if (lines.isEmpty()) null else TeleprompterBrowse(lines, (from + byLines).coerceIn(0.0, lines.size - 1.0))
    }
}
