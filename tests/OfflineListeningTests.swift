import Foundation

typealias Rule = ListeningPositionRule
typealias Server = ListeningPositionRule.ServerState

var failures = 0
var checks = 0

func expect<T: Equatable>(_ actual: T, _ wanted: T, _ name: String, line: Int = #line) {
  checks += 1
  guard actual != wanted else { return }
  failures += 1
  print("FEHLER Zeile \(line): \(name): erwartet \(wanted), bekommen \(actual)")
}

@main
enum OfflineListeningTests {
  static let berlin = TimeZone(identifier: "Europe/Berlin")!

  static func date(_ text: String) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = berlin
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.date(from: text)!
  }

  static func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

  static func main() {
    startPosition()
    resume()
    overwrite()
    log()
    statistics()
    watch()
    print("\(checks) Prüfungen, \(failures) Fehler")
    exit(failures == 0 ? 0 : 1)
  }

  static func startPosition() {
    func start(_ local: Double, _ at: Int64?, unsent: Bool = false, session: Double, _ server: Server?) -> Double {
      Rule.startPosition(
        local: local, localUpdatedAt: at, localIsUnsent: unsent, sessionPosition: session, server: server)
    }
    expect(start(500, 10, session: 200, Server(position: 200, updatedAt: 20, isFinished: false)), 200,
      "neuer, aber weiter vorn im Buch")
    expect(start(500, 10, session: 900, Server(position: 900, updatedAt: 20, isFinished: false)), 900, "Server neuer")
    expect(start(200, 30, unsent: true, session: 900, Server(position: 900, updatedAt: 20, isFinished: false)), 200,
      "Gerät neuer, obwohl der Server weiter ist")
    expect(start(200, nil, session: 900, Server(position: 900, updatedAt: 20, isFinished: false)), 900,
      "Gerät ohne Zeitpunkt")
    expect(start(200, 10, session: 0, Server(position: 900, updatedAt: 20, isFinished: true)), 200,
      "Server meldet fertig")
    expect(start(200, 10, session: 201, Server(position: 201, updatedAt: 20, isFinished: false)), 200, "Rundung")
    expect(start(200, 10, unsent: true, session: 900, nil), 200, "ohne Antwort bleibt Ungesendetes")
    expect(start(200, 10, session: 900, nil), 900, "ohne Antwort gilt der Server")
    expect(start(200, 10, session: 0, nil), 200, "Server kennt den Titel nicht")
  }

  static func resume() {
    let paused = date("2026-12-20 20:00:00")
    func jump(_ position: Double, lastSent: Double? = nil, _ server: Server?) -> Double? {
      Rule.jumpTarget(position: position, pausedAt: paused, lastSent: lastSent, server: server)
    }
    let later = ms(paused) + 60_000
    expect(jump(100, Server(position: 400, updatedAt: later, isFinished: false)), 400, "anderswo weitergehört")
    expect(jump(400, Server(position: 100, updatedAt: later, isFinished: false)), 100, "anderswo zurückgesprungen")
    expect(jump(100, Server(position: 400, updatedAt: ms(paused) - 1, isFinished: false)), nil, "Server älter")
    expect(jump(100, Server(position: 103, updatedAt: later, isFinished: false)), nil, "kaum Abstand")
    expect(jump(100, lastSent: 400, Server(position: 401, updatedAt: later, isFinished: false)), nil,
      "eigener Stand bei vorgehender Server-Uhr")
    expect(jump(100, Server(position: 400, updatedAt: later, isFinished: true)), nil, "anderswo fertig gehört")
    expect(jump(100, nil), nil, "keine Antwort")
  }

  static func overwrite() {
    func may(_ at: Int64?, _ position: Double, finished: Bool = false, _ server: Server?) -> Bool {
      Rule.mayOverwrite(localUpdatedAt: at, localPosition: position, localFinished: finished, server: server)
    }
    expect(may(30, 100, Server(position: 900, updatedAt: 20, isFinished: false)), true, "Gerät neuer")
    expect(may(10, 900, Server(position: 100, updatedAt: 20, isFinished: false)), false, "Server neuer")
    expect(may(10, 900, nil), true, "Server hat nichts")
    expect(may(10, 900, finished: true, Server(position: 900, updatedAt: 20, isFinished: false)), true,
      "fertig fehlt dort noch")
  }

  static func log() {
    var number = 0
    func id() -> String { number += 1; return "s\(number)" }
    var log = OfflineListeningLog()
    func add(_ seconds: Int, _ at: String, item: String = "a", episode: String? = nil, position: Double = 100) {
      log.add(
        seconds: seconds, libraryItemId: item, episodeId: episode, position: position, duration: 1000,
        at: date(at), timeZone: berlin, makeId: id)
    }
    add(20, "2026-12-20 20:00:00")
    add(20, "2026-12-20 20:00:20", position: 120)
    expect(log.entries.count, 1, "ein Eintrag je Titel und Tag")
    expect(log.entries[0].seconds, 40, "Summe")
    expect(log.entries[0].position, 120, "letzte Stelle")
    expect(log.entries[0].day, "2026-12-20", "Tag")

    add(60, "2026-12-21 00:00:20", position: 200)
    expect(log.entries.map(\.day), ["2026-12-20", "2026-12-21"], "über Mitternacht")
    expect(log.entries.map(\.seconds), [80, 20], "Aufteilung über Mitternacht")
    expect(log.entries[0].position, 180, "Stelle um Mitternacht")

    // Während des Sendens weitergehört: Rest bleibt offen, unter derselben Kennung.
    let sent = log.entries[1]
    add(20, "2026-12-21 00:00:40", position: 220)
    log.markSent(sent)
    expect(log.entries[1].isUnsent, true, "Rest offen")
    expect(log.unsentSeconds, 100, "offene Sekunden")
    expect(log.entries[1].id, sent.id, "gleiche Kennung")
    log.markSent(log.entries[0])
    log.markSent(log.entries[1])
    expect(log.unsentSeconds, 0, "alles gesendet")

    add(20, "2026-12-21 00:10:00", position: 240)
    expect(log.entries.count, 2, "kurze Pause: selber Eintrag")
    log.markSent(log.entries[1])
    add(20, "2026-12-21 10:00:00", position: 260)
    expect(log.entries.count, 3, "lange Pause: neuer Eintrag")

    add(30, "2026-12-21 10:01:00", item: "p", episode: "e")
    expect(log.entries.last?.progressKey, "p-e", "Folge")
    add(30, "2026-12-21 09:00:00", item: "p", episode: "e", position: 5)
    expect(log.entries.last?.position, 100, "nachgereichte ältere Zeit ändert die Stelle nicht")
    log.remove(progressKey: "p-e")
    expect(log.entries.count, 3, "zurückgesetzt")
    add(0, "2026-12-21 10:01:00")
    expect(log.entries.count, 3, "nichts gehört")

    expect(OfflineListeningLog.weekday(ofDay: "2026-12-21"), "Monday", "Wochentag")
    let data = try! JSONEncoder().encode(log)
    expect(try! JSONDecoder().decode(OfflineListeningLog.self, from: data), log, "Speichern und Laden")
  }

  static func statistics() {
    var log = OfflineListeningLog()
    let now = date("2026-12-21 12:00:00")
    log.add(seconds: 100, libraryItemId: "a", episodeId: nil, position: 1, duration: 2, at: now, timeZone: berlin)
    expect(log.uncountedSecondsByDay, ["2026-12-21": 100], "sofort sichtbar")
    log.markCounted(sentWhenRequested: log.sentSecondsById)
    expect(log.uncountedSecondsByDay, ["2026-12-21": 100], "Statistik ohne die Zeit zählt nicht als enthalten")
    log.markSent(log.entries[0])
    expect(log.uncountedSecondsByDay, ["2026-12-21": 100], "gesendet, Statistik noch alt")
    log.markCounted(sentWhenRequested: log.sentSecondsById)
    expect(log.uncountedSecondsByDay, [:], "nicht doppelt zählen")
    log.prune(now: now.addingTimeInterval(60))
    expect(log.entries.count, 1, "kann noch weitergehen")
    log.prune(now: now.addingTimeInterval(3600))
    expect(log.entries.count, 0, "erledigt")
    log.add(seconds: 5, libraryItemId: "a", episodeId: nil, position: 1, duration: 2, at: now, timeZone: berlin)
    log.prune(now: now.addingTimeInterval(90 * 24 * 3600))
    expect(log.entries.count, 1, "Ungesendetes nie löschen")
  }

  static func watch() {
    var watch = ServerWatch()
    func step(_ answered: Bool, auto: Bool = false, manual: Bool = false, downloads: Bool = true) -> ServerWatch.Step {
      watch.record(answered: answered, isAutomaticOffline: auto, isManualOffline: manual, hasDownloads: downloads)
    }
    expect(step(false), .none, "ein Aussetzer")
    expect(step(true), .none, "wieder da")
    expect(step(false), .none, "wieder ein Aussetzer")
    expect(step(false), .goOffline, "zweimal keine Antwort")
    expect(step(false, auto: true), .none, "schon offline")
    expect(step(true, auto: true), .goOnline, "Server antwortet")
    expect(step(false, manual: true), .none, "bewusst offline")
    expect(step(false, manual: true), .none, "bewusst offline bleibt")
    expect(step(true, manual: true), .none, "bewusst offline endet nie von selbst")
    watch.reset()
    expect(step(false, downloads: false), .none, "ohne Downloads")
    expect(step(false, downloads: false), .none, "ohne Downloads nicht umschalten")
  }
}
