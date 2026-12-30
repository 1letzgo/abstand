package de.letzgo.abstand.logic

import de.letzgo.abstand.data.AbsListeningStatsItemAggregate
import de.letzgo.abstand.data.AbsListeningStatsResponse
import de.letzgo.abstand.logic.ListeningPositionRule.ServerState
import de.letzgo.abstand.logic.ServerWatch.Step
import de.letzgo.abstand.model.HomeServerNotice
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter

/** Dieselben Prüffälle wie `tests/OfflineListeningTests.swift`. */
class OfflineListeningTest {
    private val berlin: ZoneId = ZoneId.of("Europe/Berlin")

    private fun ms(text: String): Long =
        LocalDateTime.parse(text, DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ss")).atZone(berlin).toInstant().toEpochMilli()

    private fun server(position: Double, at: Long, finished: Boolean = false) = ServerState(position, at, finished)

    @Test
    fun startPosition() {
        fun start(local: Double, at: Long?, session: Double, server: ServerState?, unsent: Boolean = false) =
            ListeningPositionRule.startPosition(local, at, unsent, session, server)

        fun expect(actual: Double, wanted: Double, name: String) = assertEquals(name, wanted, actual, 0.0)
        expect(start(500.0, 10, 200.0, server(200.0, 20)), 200.0, "neuer, aber weiter vorn im Buch")
        expect(start(500.0, 10, 900.0, server(900.0, 20)), 900.0, "Server neuer")
        expect(start(200.0, 30, 900.0, server(900.0, 20), unsent = true), 200.0, "Gerät neuer, obwohl der Server weiter ist")
        expect(start(200.0, null, 900.0, server(900.0, 20)), 900.0, "Gerät ohne Zeitpunkt")
        expect(start(200.0, 10, 0.0, server(900.0, 20, finished = true)), 200.0, "Server meldet fertig")
        expect(start(200.0, 10, 201.0, server(201.0, 20)), 200.0, "Rundung")
        expect(start(200.0, 10, 900.0, null, unsent = true), 200.0, "ohne Antwort bleibt Ungesendetes")
        expect(start(200.0, 10, 900.0, null), 900.0, "ohne Antwort gilt der Server")
        expect(start(200.0, 10, 0.0, null), 200.0, "Server kennt den Titel nicht")
    }

    @Test
    fun resume() {
        val paused = ms("2026-12-20 20:00:00")
        val later = paused + 60_000
        fun jump(position: Double, server: ServerState?, lastSent: Double? = null) = ListeningPositionRule.jumpTarget(position, paused, lastSent, server)
        assertEquals("anderswo weitergehört", 400.0, jump(100.0, server(400.0, later))!!, 0.0)
        assertEquals("anderswo zurückgesprungen", 100.0, jump(400.0, server(100.0, later))!!, 0.0)
        assertNull("Server älter", jump(100.0, server(400.0, paused - 1)))
        assertNull("kaum Abstand", jump(100.0, server(103.0, later)))
        assertNull("eigener Stand bei vorgehender Server-Uhr", jump(100.0, server(401.0, later), lastSent = 400.0))
        assertNull("anderswo fertig gehört", jump(100.0, server(400.0, later, finished = true)))
        assertNull("keine Antwort", jump(100.0, null))
    }

    @Test
    fun overwrite() {
        fun may(at: Long?, position: Double, server: ServerState?, finished: Boolean = false) =
            ListeningPositionRule.mayOverwrite(at, position, finished, server)
        assertEquals("Gerät neuer", true, may(30, 100.0, server(900.0, 20)))
        assertEquals("Server neuer", false, may(10, 900.0, server(100.0, 20)))
        assertEquals("Server hat nichts", true, may(10, 900.0, null))
        assertEquals("fertig fehlt dort noch", true, may(10, 900.0, server(900.0, 20), finished = true))
    }

    @Test
    fun log() {
        var number = 0
        var log = OfflineListeningLog()
        fun add(seconds: Int, at: String, item: String = "a", episode: String? = null, position: Double = 100.0) {
            log = log.adding(
                seconds = seconds, libraryItemId = item, episodeId = episode, position = position, duration = 1000.0,
                at = ms(at), zone = berlin, makeId = { "s${++number}" },
            )
        }
        add(20, "2026-12-20 20:00:00")
        add(20, "2026-12-20 20:00:20", position = 120.0)
        assertEquals("ein Eintrag je Titel und Tag", 1, log.entries.size)
        assertEquals("Summe", 40, log.entries[0].seconds)
        assertEquals("letzte Stelle", 120.0, log.entries[0].position, 0.0)
        assertEquals("Tag", "2026-12-20", log.entries[0].day)

        add(60, "2026-12-21 00:00:20", position = 200.0)
        assertEquals("über Mitternacht", listOf("2026-12-20", "2026-12-21"), log.entries.map { it.day })
        assertEquals("Aufteilung über Mitternacht", listOf(80, 20), log.entries.map { it.seconds })
        assertEquals("Stelle um Mitternacht", 180.0, log.entries[0].position, 0.0)

        // Während des Sendens weitergehört: Rest bleibt offen, unter derselben Kennung.
        val sent = log.entries[1]
        add(20, "2026-12-21 00:00:40", position = 220.0)
        log = log.markingSent(sent)
        assertTrue("Rest offen", log.entries[1].isUnsent)
        assertEquals("offene Sekunden", 100, log.unsentSeconds)
        assertEquals("gleiche Kennung", sent.id, log.entries[1].id)
        log = log.markingSent(log.entries[0])
        log = log.markingSent(log.entries[1])
        assertEquals("alles gesendet", 0, log.unsentSeconds)

        add(20, "2026-12-21 00:10:00", position = 240.0)
        assertEquals("kurze Pause: selber Eintrag", 2, log.entries.size)
        log = log.markingSent(log.entries[1])
        add(20, "2026-12-21 10:00:00", position = 260.0)
        assertEquals("lange Pause: neuer Eintrag", 3, log.entries.size)

        add(30, "2026-12-21 10:01:00", item = "p", episode = "e")
        assertEquals("Folge", "p-e", log.entries.last().progressKey)
        add(30, "2026-12-21 09:00:00", item = "p", episode = "e", position = 5.0)
        assertEquals("nachgereichte ältere Zeit ändert die Stelle nicht", 100.0, log.entries.last().position, 0.0)
        log = log.removingProgressKey("p-e")
        assertEquals("zurückgesetzt", 3, log.entries.size)
        add(0, "2026-12-21 10:01:00")
        assertEquals("nichts gehört", 3, log.entries.size)
        assertEquals("Wochentag", "Monday", OfflineListeningLog.weekday("2026-12-21"))
    }

    @Test
    fun statistics() {
        val now = ms("2026-12-21 12:00:00")
        fun OfflineListeningLog.add(seconds: Int) =
            adding(seconds = seconds, libraryItemId = "a", episodeId = null, position = 1.0, duration = 2.0, at = now, zone = berlin)
        val day = mapOf("2026-12-21" to 100)
        var log = OfflineListeningLog().add(100)
        assertEquals("sofort sichtbar", day, log.uncountedSecondsByDay)
        log = log.markingCounted(log.sentSecondsById)
        assertEquals("Statistik ohne die Zeit zählt nicht als enthalten", day, log.uncountedSecondsByDay)
        log = log.markingSent(log.entries[0])
        assertEquals("gesendet, Statistik noch alt", day, log.uncountedSecondsByDay)
        log = log.markingCounted(log.sentSecondsById)
        assertTrue("nicht doppelt zählen", log.uncountedSecondsByDay.isEmpty())
        log = log.pruned(now + 60_000)
        assertEquals("kann noch weitergehen", 1, log.entries.size)
        log = log.pruned(now + 3_600_000)
        assertEquals("erledigt", 0, log.entries.size)
        log = log.add(5).pruned(now + 90L * 24 * 3_600_000)
        assertEquals("Ungesendetes nie löschen", 1, log.entries.size)
    }

    @Test
    fun watch() {
        val watch = ServerWatch()
        fun expect(wanted: Step, name: String, answered: Boolean, auto: Boolean = false, manual: Boolean = false, downloads: Boolean = true) =
            assertEquals(name, wanted, watch.record(answered, auto, manual, downloads))
        expect(Step.none, "ein Aussetzer", false)
        expect(Step.none, "wieder da", true)
        expect(Step.none, "wieder ein Aussetzer", false)
        expect(Step.goOffline, "zweimal keine Antwort", false)
        expect(Step.none, "schon offline", false, auto = true)
        expect(Step.goOnline, "Server antwortet", true, auto = true)
        expect(Step.none, "bewusst offline", false, manual = true)
        expect(Step.none, "bewusst offline bleibt", false, manual = true)
        expect(Step.none, "bewusst offline endet nie von selbst", true, manual = true)
        watch.reset()
        expect(Step.none, "ohne Downloads", false, downloads = false)
        expect(Step.none, "ohne Downloads nicht umschalten", false, downloads = false)
    }

    @Test
    fun serverStatsPlusLocalTime() {
        val now = System.currentTimeMillis()
        val today = OfflineListeningLog.dayKey(now)
        val stats = AbsListeningStatsResponse(
            totalTime = 1000, today = 10, days = mapOf(today to 10), dayOfWeek = emptyMap(),
            items = mapOf("a" to AbsListeningStatsItemAggregate(id = "a", timeListening = 10, mediaMetadata = null)), recentSessions = emptyList(),
        )
        assertEquals(stats, stats.adding(OfflineListeningLog(), now))
        // Eine Sekunde passt auch kurz nach Mitternacht noch in den Tag.
        val log = OfflineListeningLog().adding(seconds = 1, libraryItemId = "a", episodeId = null, position = 1.0, duration = 2.0, at = now)
        val shown = stats.adding(log, now)
        assertEquals(1001, shown.totalTime)
        assertEquals(11, shown.items.getValue("a").timeListening)
        assertEquals(1, shown.dayOfWeek.values.sum())
        assertEquals(11, shown.days.values.sum())
    }

    @Test
    fun homeNotice() {
        fun notice(manual: Boolean = false, auto: Boolean = false, silent: Boolean = true, reachable: Boolean = false, downloads: Boolean = true, loggedIn: Boolean = true) =
            HomeServerNotice.of(loggedIn, manual, auto, silent, reachable, downloads)
        assertEquals(HomeServerNotice.usingDownloads, notice(auto = true))
        assertEquals(HomeServerNotice.unreachable, notice(downloads = false))
        assertNull("bewusst offline", notice(manual = true))
        assertNull("antwortet", notice(reachable = true, silent = false))
        assertNull("erster Aussetzer", notice(silent = false))
        assertNull("abgemeldet", notice(loggedIn = false))
    }
}
