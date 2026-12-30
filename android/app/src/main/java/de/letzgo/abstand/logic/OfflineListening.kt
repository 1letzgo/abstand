package de.letzgo.abstand.logic

import kotlinx.serialization.Serializable
import java.time.DayOfWeek
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.TextStyle
import java.util.Locale
import java.util.UUID
import kotlin.math.abs

// iOS: `OfflineListening.swift` — Hörzeit ohne Serverkontakt und die Regeln, welche Hörposition gilt.
// Bewusst ohne UI, Netzwerk und Android, geprüft in `OfflineListeningTest`.

// MARK: - Hörposition

object ListeningPositionRule {
    /** Unterschiede darunter sind Rundung bzw. der eigene, eben gesendete Stand. */
    const val SAME_SPOT_TOLERANCE = 2.0
    /** Beim Weiterhören erst ab diesem Abstand springen. */
    const val RESUME_JUMP_TOLERANCE = 5.0
    /** So lange muss pausiert worden sein, bevor der Server nach einem neueren Stand gefragt wird. */
    const val RESUME_CHECK_AFTER_PAUSE_MS = 30_000L

    /** @property updatedAt Millisekunden seit 1970; `null`, wenn der Server keinen Zeitpunkt nennt. */
    data class ServerState(val position: Double, val updatedAt: Long?, val isFinished: Boolean)

    /**
     * Startposition eines neu geladenen Titels: Der neuere Stand gilt, nicht der weiter fortgeschrittene.
     *
     * @param localIsUnsent Der Stand auf dem Gerät ist noch nicht beim Server.
     * @param sessionPosition Stand, den der Server beim Öffnen der Wiedergabe nennt (ohne Zeitpunkt).
     * @param server Stand samt Zeitpunkt; `null`, wenn er nicht rechtzeitig kam.
     */
    fun startPosition(
        local: Double,
        localUpdatedAt: Long?,
        localIsUnsent: Boolean,
        sessionPosition: Double,
        server: ServerState?,
    ): Double {
        val serverTime = server?.updatedAt
        if (serverTime == null) {
            // Ohne Zeitpunkt: Ungesendetes nie verlieren, sonst ist der Server maßgeblich.
            if (localIsUnsent) return local
            return if (sessionPosition > 0) sessionPosition else local
        }
        // Fertig gehört meldet der Server als Ende; der Start am Anfang ist schon in `local` entschieden.
        if (server.isFinished) return local
        if (abs(server.position - local) <= SAME_SPOT_TOLERANCE) return local
        return if (serverTime > (localUpdatedAt ?: 0)) server.position else local
    }

    /**
     * Neuerer Stand für einen noch geladenen, pausierten Titel; `null` = hier weiterhören.
     *
     * @param lastSent Stelle, die dieses Gerät zuletzt gemeldet hat. Steht der Server dort, ist es unser eigener
     *   Stand (mit Server-Uhrzeit) und kein neuerer von einem anderen Gerät.
     */
    fun jumpTarget(position: Double, pausedAt: Long, lastSent: Double?, server: ServerState?): Double? {
        val serverTime = server?.updatedAt ?: return null
        if (server.isFinished || server.position <= 0 || serverTime <= pausedAt) return null
        if (lastSent != null && abs(server.position - lastSent) <= SAME_SPOT_TOLERANCE) return null
        return server.position.takeIf { abs(it - position) > RESUME_JUMP_TOLERANCE }
    }

    /** Darf ein auf dem Gerät geänderter Stand den des Servers ersetzen? */
    fun mayOverwrite(localUpdatedAt: Long?, localPosition: Double, localFinished: Boolean, server: ServerState?): Boolean {
        val serverTime = server?.updatedAt ?: return true
        if (localUpdatedAt == null || serverTime <= localUpdatedAt) return true
        // Gleiche Stelle: nur unser eigener Stand mit Server-Uhrzeit; ein „fertig“ fehlt dort noch.
        return localFinished != server.isFinished && abs(server.position - localPosition) <= SAME_SPOT_TOLERANCE
    }
}

// MARK: - Hörzeit ohne Server

/**
 * Gehörte Zeit eines Titels an einem Tag. [id] bleibt über alle Sendeversuche gleich: Der Server
 * aktualisiert dann denselben Eintrag, statt die Zeit doppelt zu zählen.
 *
 * @property day Kalendertag auf dem Gerät, `yyyy-MM-dd`.
 * @property startedAt Millisekunden seit 1970.
 * @property sentSeconds Davon hat der Server bereits bestätigt.
 * @property countedSeconds Davon steckt schon in der geladenen Hörstatistik.
 */
@Serializable
data class OfflineListeningEntry(
    val id: String,
    val libraryItemId: String,
    val episodeId: String? = null,
    val day: String,
    val startedAt: Long,
    val updatedAt: Long,
    val seconds: Int,
    val position: Double,
    val duration: Double,
    val title: String? = null,
    val author: String? = null,
    val sentSeconds: Int = 0,
    val countedSeconds: Int = 0,
) {
    val progressKey: String get() = if (episodeId.isNullOrEmpty()) libraryItemId else "$libraryItemId-$episodeId"
    val isUnsent: Boolean get() = seconds > sentSeconds
    internal val uncountedSeconds: Int get() = maxOf(0, seconds - countedSeconds)
}

/** Unveränderlich: Jede Änderung liefert einen neuen Stand. */
@Serializable
data class OfflineListeningLog(val entries: List<OfflineListeningEntry> = emptyList()) {
    val isEmpty: Boolean get() = entries.isEmpty()
    val unsent: List<OfflineListeningEntry> get() = entries.filter { it.isUnsent }
    val unsentSeconds: Int get() = entries.sumOf { maxOf(0, it.seconds - it.sentSeconds) }
    val sentSecondsById: Map<String, Int> get() = entries.associate { it.id to it.sentSeconds }

    /** Hörzeit gutschreiben, die bei [at] endete. Über Mitternacht wird auf beide Tage verteilt. */
    fun adding(
        seconds: Int,
        libraryItemId: String,
        episodeId: String?,
        position: Double,
        duration: Double,
        title: String? = null,
        author: String? = null,
        at: Long,
        zone: ZoneId = ZoneId.systemDefault(),
        makeId: () -> String = { UUID.randomUUID().toString() },
    ): OfflineListeningLog {
        if (seconds <= 0 || libraryItemId.isEmpty()) return this
        val midnight = Instant.ofEpochMilli(at).atZone(zone).toLocalDate().atStartOfDay(zone).toInstant().toEpochMilli()
        val today = minOf(seconds.toLong(), maxOf(0L, (at - midnight) / 1000)).toInt()
        val before = seconds - today
        var log = this
        if (before > 0) {
            log = log.addingWithinDay(
                before, libraryItemId, episodeId, maxOf(0.0, position - today), duration, title, author,
                midnight - 1000, zone, makeId,
            )
        }
        if (today > 0) log = log.addingWithinDay(today, libraryItemId, episodeId, position, duration, title, author, at, zone, makeId)
        return log
    }

    private fun addingWithinDay(
        seconds: Int,
        libraryItemId: String,
        episodeId: String?,
        position: Double,
        duration: Double,
        title: String?,
        author: String?,
        at: Long,
        zone: ZoneId,
        makeId: () -> String,
    ): OfflineListeningLog {
        val day = dayKey(at, zone)
        val episode = episodeId?.ifEmpty { null }
        val startedAt = at - seconds * 1000L
        val index = entries.indexOfLast {
            it.libraryItemId == libraryItemId && it.episodeId == episode && it.day == day &&
                (it.isUnsent || at - it.updatedAt < CONTINUATION_GAP_MS)
        }
        if (index < 0) {
            return copy(
                entries = entries + OfflineListeningEntry(
                    id = makeId(), libraryItemId = libraryItemId, episodeId = episode, day = day, startedAt = startedAt,
                    updatedAt = at, seconds = seconds, position = position, duration = duration, title = title, author = author,
                ),
            )
        }
        return replacing(index) { old ->
            // Nachgereichte ältere Zeit (Uhr) darf eine neuere Position nicht ersetzen.
            val newer = at >= old.updatedAt
            old.copy(
                seconds = old.seconds + seconds,
                updatedAt = if (newer) at else old.updatedAt,
                position = if (newer) position else old.position,
                duration = if (newer && duration > 0) duration else old.duration,
                startedAt = minOf(old.startedAt, startedAt),
                title = old.title ?: title,
                author = old.author ?: author,
            )
        }
    }

    private inline fun replacing(index: Int, change: (OfflineListeningEntry) -> OfflineListeningEntry) =
        copy(entries = entries.toMutableList().also { it[index] = change(it[index]) })

    /** Server hat [sent] angenommen. Inzwischen Dazugekommenes bleibt offen und geht unter derselben `id` nach. */
    fun markingSent(sent: OfflineListeningEntry): OfflineListeningLog {
        val index = entries.indexOfFirst { it.id == sent.id }
        if (index < 0) return this
        return replacing(index) { it.copy(sentSeconds = minOf(it.seconds, maxOf(it.sentSeconds, sent.seconds))) }
    }

    /** Der Server kennt den Titel nicht mehr. */
    fun removingId(id: String) = copy(entries = entries.filterNot { it.id == id })

    fun removingProgressKey(progressKey: String) = copy(entries = entries.filterNot { it.progressKey == progressKey })

    /** Neu geladene Statistik enthält alles, was laut [sentWhenRequested] (Stand beim Anfragen) schon gesendet war. */
    fun markingCounted(sentWhenRequested: Map<String, Int>) = copy(
        entries = entries.map { e ->
            val sent = sentWhenRequested[e.id] ?: return@map e
            e.copy(countedSeconds = minOf(e.seconds, maxOf(e.countedSeconds, sent)))
        },
    )

    /** Vollständig Erledigtes entfernen, sobald daran nicht mehr weitergehört werden kann. */
    fun pruned(now: Long) = copy(
        entries = entries.filter { e ->
            if (e.isUnsent) return@filter true
            val age = now - e.updatedAt
            !(age > SENT_RETENTION_MS || (e.countedSeconds >= e.seconds && age > CONTINUATION_GAP_MS))
        },
    )

    // MARK: Anzeige

    /** Sekunden je Tag, die in der geladenen Statistik noch fehlen. */
    val uncountedSecondsByDay: Map<String, Int> get() = uncountedBy { it.day }
    val uncountedSecondsByItem: Map<String, Int> get() = uncountedBy { it.libraryItemId }

    private fun uncountedBy(key: (OfflineListeningEntry) -> String): Map<String, Int> =
        entries.filter { it.uncountedSeconds > 0 }.groupBy(key).mapValues { (_, rows) -> rows.sumOf { it.uncountedSeconds } }

    companion object {
        /** Nach so langer Lücke beginnt für einen schon gesendeten Titel ein neuer Eintrag im Verlauf. */
        const val CONTINUATION_GAP_MS = 30 * 60 * 1000L
        /** Gesendete Einträge höchstens so lange behalten, falls die Statistik nie neu geladen wird. */
        const val SENT_RETENTION_MS = 2 * 24 * 60 * 60 * 1000L

        fun dayKey(at: Long, zone: ZoneId = ZoneId.systemDefault()): String =
            Instant.ofEpochMilli(at).atZone(zone).toLocalDate().toString()

        /** Englischer Wochentag, wie der Server ihn speichert (`Monday`). */
        fun weekday(day: String): String? =
            runCatching { LocalDate.parse(day).dayOfWeek }.getOrNull()?.let(::weekdayName)

        private fun weekdayName(day: DayOfWeek): String = day.getDisplayName(TextStyle.FULL, Locale.ENGLISH)
    }
}

// MARK: - Automatisch auf Downloads umschalten

/** Wann der Offline-Modus von selbst an- und ausgeht. Einzelne Aussetzer schalten nicht um. */
class ServerWatch {
    enum class Step { none, goOffline, goOnline }

    var failures = 0
        private set

    /**
     * @param isAutomaticOffline Der Modus läuft gerade und wurde nicht vom Nutzer gewählt.
     * @param isManualOffline Vom Nutzer gewählt: nie von selbst ändern.
     */
    fun record(answered: Boolean, isAutomaticOffline: Boolean, isManualOffline: Boolean, hasDownloads: Boolean): Step {
        failures = if (answered) 0 else failures + 1
        if (isManualOffline) return Step.none
        if (answered) return if (isAutomaticOffline) Step.goOnline else Step.none
        if (isAutomaticOffline || !hasDownloads || failures < FAILURES_BEFORE_OFFLINE) return Step.none
        return Step.goOffline
    }

    fun reset() { failures = 0 }

    /** Wartezeit bis zur nächsten Prüfung: erst schnell bestätigen, dann die Batterie schonen. */
    val nextDelayMs: Long
        get() = when (failures) {
            0, 1 -> 4_000
            in 2..6 -> 15_000
            else -> 60_000
        }

    companion object {
        const val FAILURES_BEFORE_OFFLINE = 2
    }
}
