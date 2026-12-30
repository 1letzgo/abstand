import Foundation

// Hörzeit ohne Serverkontakt und die Regeln, welche Hörposition gilt. Bewusst ohne UI und ohne Netzwerk,
// damit `tests/run.sh` diese Datei allein prüfen kann.

// MARK: - Hörposition

nonisolated enum ListeningPositionRule {
  /// Unterschiede darunter sind Rundung bzw. der eigene, eben gesendete Stand.
  static let sameSpotTolerance: Double = 2
  /// Beim Weiterhören erst ab diesem Abstand springen.
  static let resumeJumpTolerance: Double = 5
  /// So lange muss pausiert worden sein, bevor der Server nach einem neueren Stand gefragt wird.
  static let resumeCheckAfterPause: TimeInterval = 30

  struct ServerState: Equatable, Sendable {
    let position: Double
    /// Millisekunden seit 1970; `nil`, wenn der Server keinen Zeitpunkt nennt.
    let updatedAt: Int64?
    let isFinished: Bool
  }

  /// Startposition eines neu geladenen Titels: Der neuere Stand gilt, nicht der weiter fortgeschrittene.
  /// - Parameters:
  ///   - localIsUnsent: Der Stand auf dem Gerät ist noch nicht beim Server.
  ///   - sessionPosition: Stand, den der Server beim Öffnen der Wiedergabe nennt (ohne Zeitpunkt).
  ///   - server: Stand samt Zeitpunkt; `nil`, wenn er nicht rechtzeitig kam.
  static func startPosition(
    local: Double, localUpdatedAt: Int64?, localIsUnsent: Bool,
    sessionPosition: Double, server: ServerState?
  ) -> Double {
    guard let server, let serverTime = server.updatedAt else {
      // Ohne Zeitpunkt: Ungesendetes nie verlieren, sonst ist der Server maßgeblich.
      if localIsUnsent { return local }
      return sessionPosition > 0 ? sessionPosition : local
    }
    // Fertig gehört meldet der Server als Ende; der Start am Anfang ist schon in `local` entschieden.
    if server.isFinished { return local }
    if abs(server.position - local) <= sameSpotTolerance { return local }
    return serverTime > (localUpdatedAt ?? 0) ? server.position : local
  }

  /// Neuerer Stand für einen noch geladenen, pausierten Titel; `nil` = hier weiterhören.
  /// - Parameter lastSent: Stelle, die dieses Gerät zuletzt gemeldet hat. Steht der Server dort, ist es unser
  ///   eigener Stand (mit Server-Uhrzeit) und kein neuerer von einem anderen Gerät.
  static func jumpTarget(position: Double, pausedAt: Date, lastSent: Double?, server: ServerState?) -> Double? {
    guard let server, let serverTime = server.updatedAt, !server.isFinished, server.position > 0 else { return nil }
    guard serverTime > Int64(pausedAt.timeIntervalSince1970 * 1000) else { return nil }
    if let lastSent, abs(server.position - lastSent) <= sameSpotTolerance { return nil }
    return abs(server.position - position) > resumeJumpTolerance ? server.position : nil
  }

  /// Darf ein auf dem Gerät geänderter Stand den des Servers ersetzen?
  static func mayOverwrite(localUpdatedAt: Int64?, localPosition: Double, localFinished: Bool, server: ServerState?) -> Bool {
    guard let server, let serverTime = server.updatedAt, let localTime = localUpdatedAt else { return true }
    if serverTime <= localTime { return true }
    // Gleiche Stelle: nur unser eigener Stand mit Server-Uhrzeit; ein „fertig“ fehlt dort noch.
    return localFinished != server.isFinished && abs(server.position - localPosition) <= sameSpotTolerance
  }
}

// MARK: - Hörzeit ohne Server

/// Gehörte Zeit eines Titels an einem Tag. `id` bleibt über alle Sendeversuche gleich: Der Server
/// aktualisiert dann denselben Eintrag, statt die Zeit doppelt zu zählen.
nonisolated struct OfflineListeningEntry: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var libraryItemId: String
  var episodeId: String?
  /// Kalendertag auf dem Gerät, `yyyy-MM-dd`.
  var day: String
  /// Millisekunden seit 1970.
  var startedAt: Int64
  var updatedAt: Int64
  var seconds: Int
  var position: Double
  var duration: Double
  var title: String?
  var author: String?
  /// Davon hat der Server bereits bestätigt.
  var sentSeconds: Int = 0
  /// Davon steckt schon in der geladenen Hörstatistik.
  var countedSeconds: Int = 0

  var progressKey: String {
    guard let episodeId, !episodeId.isEmpty else { return libraryItemId }
    return "\(libraryItemId)-\(episodeId)"
  }

  var isUnsent: Bool { seconds > sentSeconds }
}

nonisolated struct OfflineListeningLog: Codable, Equatable, Sendable {
  private(set) var entries: [OfflineListeningEntry] = []

  /// Nach so langer Lücke beginnt für einen schon gesendeten Titel ein neuer Eintrag im Verlauf.
  static let continuationGap: TimeInterval = 30 * 60
  /// Gesendete Einträge höchstens so lange behalten, falls die Statistik nie neu geladen wird.
  static let sentRetention: TimeInterval = 2 * 24 * 60 * 60

  var isEmpty: Bool { entries.isEmpty }
  var unsent: [OfflineListeningEntry] { entries.filter(\.isUnsent) }

  static func dayKey(_ date: Date, timeZone: TimeZone = .current) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
  }

  /// Englischer Wochentag, wie der Server ihn speichert (`Monday`).
  static func weekday(ofDay day: String) -> String? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
    guard let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) else {
      return nil
    }
    let names = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    return names[calendar.component(.weekday, from: date) - 1]
  }

  /// Hörzeit gutschreiben, die bei `date` endete. Über Mitternacht wird auf beide Tage verteilt.
  mutating func add(
    seconds: Int, libraryItemId: String, episodeId: String?, position: Double, duration: Double,
    title: String? = nil, author: String? = nil, at date: Date = Date(), timeZone: TimeZone = .current,
    makeId: () -> String = { UUID().uuidString.lowercased() }
  ) {
    guard seconds > 0, !libraryItemId.isEmpty else { return }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let midnight = calendar.startOfDay(for: date)
    let today = min(seconds, max(0, Int(date.timeIntervalSince(midnight))))
    let before = seconds - today
    if before > 0 {
      addWithinDay(
        seconds: before, libraryItemId: libraryItemId, episodeId: episodeId,
        position: max(0, position - Double(today)), duration: duration, title: title, author: author,
        at: midnight.addingTimeInterval(-1), timeZone: timeZone, makeId: makeId)
    }
    if today > 0 {
      addWithinDay(
        seconds: today, libraryItemId: libraryItemId, episodeId: episodeId, position: position,
        duration: duration, title: title, author: author, at: date, timeZone: timeZone, makeId: makeId)
    }
  }

  private mutating func addWithinDay(
    seconds: Int, libraryItemId: String, episodeId: String?, position: Double, duration: Double,
    title: String?, author: String?, at date: Date, timeZone: TimeZone, makeId: () -> String
  ) {
    let day = Self.dayKey(date, timeZone: timeZone)
    let now = Int64(date.timeIntervalSince1970 * 1000)
    let episode = episodeId.flatMap { $0.isEmpty ? nil : $0 }
    let index = entries.lastIndex {
      $0.libraryItemId == libraryItemId && $0.episodeId == episode && $0.day == day
        && ($0.isUnsent || now - $0.updatedAt < Int64(Self.continuationGap * 1000))
    }
    guard let index else {
      entries.append(
        OfflineListeningEntry(
          id: makeId(), libraryItemId: libraryItemId, episodeId: episode, day: day,
          startedAt: now - Int64(seconds) * 1000, updatedAt: now, seconds: seconds,
          position: position, duration: duration, title: title, author: author))
      return
    }
    entries[index].seconds += seconds
    // Nachgereichte ältere Zeit (Apple Watch) darf eine neuere Position nicht ersetzen.
    if now >= entries[index].updatedAt {
      entries[index].updatedAt = now
      entries[index].position = position
      if duration > 0 { entries[index].duration = duration }
    }
    entries[index].startedAt = min(entries[index].startedAt, now - Int64(seconds) * 1000)
    if entries[index].title == nil { entries[index].title = title }
    if entries[index].author == nil { entries[index].author = author }
  }

  /// Server hat `sent` angenommen. Inzwischen Dazugekommenes bleibt offen und geht unter derselben `id` nach.
  mutating func markSent(_ sent: OfflineListeningEntry) {
    guard let index = entries.firstIndex(where: { $0.id == sent.id }) else { return }
    entries[index].sentSeconds = min(entries[index].seconds, max(entries[index].sentSeconds, sent.seconds))
  }

  /// Der Server kennt den Titel nicht mehr.
  mutating func remove(id: String) { entries.removeAll { $0.id == id } }

  mutating func remove(progressKey: String) { entries.removeAll { $0.progressKey == progressKey } }

  /// Neu geladene Statistik enthält alles, was `sentWhenRequested` (Stand beim Anfragen) schon gesendet war.
  mutating func markCounted(sentWhenRequested: [String: Int]) {
    for index in entries.indices {
      guard let sent = sentWhenRequested[entries[index].id] else { continue }
      entries[index].countedSeconds = min(entries[index].seconds, max(entries[index].countedSeconds, sent))
    }
  }

  var sentSecondsById: [String: Int] {
    Dictionary(entries.map { ($0.id, $0.sentSeconds) }, uniquingKeysWith: max)
  }

  /// Vollständig Erledigtes entfernen, sobald daran nicht mehr weitergehört werden kann.
  mutating func prune(now: Date = Date()) {
    let ms = Int64(now.timeIntervalSince1970 * 1000)
    entries.removeAll { entry in
      guard !entry.isUnsent else { return false }
      let age = Double(ms - entry.updatedAt) / 1000
      return age > Self.sentRetention || (entry.countedSeconds >= entry.seconds && age > Self.continuationGap)
    }
  }

  // MARK: Anzeige

  /// Sekunden je Tag, die in der geladenen Statistik noch fehlen.
  var uncountedSecondsByDay: [String: Int] {
    entries.reduce(into: [:]) { result, entry in
      let missing = entry.seconds - entry.countedSeconds
      if missing > 0 { result[entry.day, default: 0] += missing }
    }
  }

  var uncountedSecondsByItem: [String: Int] {
    entries.reduce(into: [:]) { result, entry in
      let missing = entry.seconds - entry.countedSeconds
      if missing > 0 { result[entry.libraryItemId, default: 0] += missing }
    }
  }

  var unsentSeconds: Int { entries.reduce(0) { $0 + max(0, $1.seconds - $1.sentSeconds) } }
}

// MARK: - Automatisch auf Downloads umschalten

/// Wann der Offline-Modus von selbst an- und ausgeht. Einzelne Aussetzer schalten nicht um.
nonisolated struct ServerWatch: Equatable, Sendable {
  enum Step: Equatable, Sendable { case none, goOffline, goOnline }

  static let failuresBeforeOffline = 2
  private(set) var failures = 0

  /// - Parameters:
  ///   - isAutomaticOffline: Der Modus läuft gerade und wurde nicht vom Nutzer gewählt.
  ///   - isManualOffline: Vom Nutzer gewählt: nie von selbst ändern.
  mutating func record(answered: Bool, isAutomaticOffline: Bool, isManualOffline: Bool, hasDownloads: Bool) -> Step {
    failures = answered ? 0 : failures + 1
    if isManualOffline { return .none }
    if answered { return isAutomaticOffline ? .goOnline : .none }
    guard !isAutomaticOffline, hasDownloads, failures >= Self.failuresBeforeOffline else { return .none }
    return .goOffline
  }

  mutating func reset() { failures = 0 }

  /// Wartezeit bis zur nächsten Prüfung: erst schnell bestätigen, dann die Batterie schonen.
  var nextDelay: TimeInterval {
    switch failures {
    case 0, 1: 4
    case 2...6: 15
    default: 60
    }
  }
}
