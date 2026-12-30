package de.letzgo.abstand.player

import de.letzgo.abstand.data.Prefs
import kotlin.math.abs
import kotlin.math.max

/** iOS: gleiche Stufen in `PlaybackController` — nach einer Pause ein Stück zurück, um wieder hineinzufinden. */
object RewindAfterPause {
    /** Letzte Pause; überlebt den Prozess, denn lange Pausen sind meist App-Neustarts. */
    data class Pause(val mediaKey: String, val atMs: Long, val position: Double) {
        fun encoded(): String = "$atMs|$position|$mediaKey"

        companion object {
            fun decode(raw: String?): Pause? {
                val parts = raw?.split("|", limit = 3)?.takeIf { it.size == 3 } ?: return null
                return Pause(parts[2], parts[0].toLongOrNull() ?: return null, parts[1].toDoubleOrNull() ?: return null)
            }
        }
    }

    private const val PREFS_KEY = "abstand_last_pause_v1"
    /** Gespeicherter Fortschritt ist auf Sekunden gerundet; mehr Abstand heißt: inzwischen woanders gehört oder gesprungen. */
    private const val POSITION_TOLERANCE_SECONDS = 5.0

    fun rewindSeconds(pausedMs: Long): Double = when {
        pausedMs < 10_000 -> 0.0
        pausedMs < 60_000 -> 3.0
        pausedMs < 600_000 -> 10.0
        pausedMs < 3_600_000 -> 20.0
        else -> 30.0
    }

    /** Zielposition oder `null`, wenn nicht zurückgespult wird. Nie vor [chapterStart]. */
    fun target(pause: Pause?, mediaKey: String, nowMs: Long, position: Double, chapterStart: Double): Double? {
        if (pause == null || pause.mediaKey != mediaKey || abs(pause.position - position) > POSITION_TOLERANCE_SECONDS) return null
        val seconds = rewindSeconds(nowMs - pause.atMs)
        if (seconds <= 0) return null
        return max(max(0.0, chapterStart), position - seconds).takeIf { it < position }
    }

    fun save(pause: Pause?) = Prefs.setString(PREFS_KEY, pause?.encoded())

    fun load(): Pause? = Pause.decode(Prefs.string(PREFS_KEY))
}
