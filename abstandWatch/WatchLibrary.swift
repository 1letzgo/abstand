import Foundation
import Observation

/// Ein Titel auf der Uhr; `position` und `updatedAt` sind der Stand hier, nicht der des iPhones.
nonisolated struct StoredTitle: Codable, Equatable, Identifiable, Sendable {
  var contents: WatchContents
  var position: Double
  var updatedAt: Int64
  var isComplete = false

  var id: String { key }
  var key: String { contents.title.key }
  var account: String { contents.account }
  var title: WatchTitle {
    var title = contents.title
    title.position = position
    title.updatedAt = updatedAt
    return title
  }
}

/// Dateien und Fortschritt auf der Uhr: `titles/<Titel>/title.json` neben den Audiodateien,
/// `reports.json` = noch nicht vom iPhone bestätigter Fortschritt.
@MainActor
@Observable
final class WatchLibrary {
  /// Passt gepackt sicher in eine Nachricht; der Rest folgt beim nächsten Mal.
  private static let maximumReports = 100

  private(set) var titles: [StoredTitle] = []
  @ObservationIgnored let root: URL
  @ObservationIgnored private var reports: [WatchReport] = []
  /// Noch nie verschickte Meldungen dürfen wachsen; verschickte nicht, sonst zählte Hörzeit doppelt.
  @ObservationIgnored private var growing: Set<String> = []
  @ObservationIgnored private var wereGrowing: Set<String> = []

  private var titlesFolder: URL { root.appending(path: "titles") }
  private var reportsFile: URL { root.appending(path: "reports.json") }

  init(root: URL) {
    self.root = root
    try? FileManager.default.createDirectory(at: titlesFolder, withIntermediateDirectories: true)
    var folder = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
    reports = Self.read([WatchReport].self, from: reportsFile) ?? []
    let folders = (try? FileManager.default.contentsOfDirectory(at: titlesFolder, includingPropertiesForKeys: nil)) ?? []
    titles = folders.compactMap { Self.read(StoredTitle.self, from: $0.appending(path: "title.json")) }
    for index in titles.indices { titles[index].isComplete = missingTracks(titles[index]).isEmpty }
  }

  func title(_ key: String) -> StoredTitle? { titles.first { $0.key == key } }

  // MARK: - Dateien

  /// Neue Dateiliste vom iPhone; schon Geladenes bleibt, wenn sich die Dateien nicht geändert haben.
  @discardableResult
  func save(_ contents: WatchContents) -> StoredTitle {
    let key = contents.title.key
    if let old = title(key), old.contents.tracks != contents.tracks || old.account != contents.account { remove(key) }
    var stored = StoredTitle(
      contents: contents, position: contents.title.position, updatedAt: contents.title.updatedAt)
    if let kept = title(key),
      !WatchProgressRules.adoptsPhonePosition(
        phoneUpdatedAt: stored.updatedAt, watchUpdatedAt: kept.updatedAt, isPlayingOnWatch: false)
    {
      stored.position = kept.position
      stored.updatedAt = kept.updatedAt
    }
    stored.isComplete = missingTracks(stored).isEmpty
    put(stored)
    return stored
  }

  /// Übernimmt eine angekommene Datei; `false`, wenn sie zu keinem bekannten Titel passt.
  func add(_ info: WatchFileInfo, from url: URL) -> Bool {
    guard var stored = title(info.key),
      let track = stored.contents.tracks.first(where: { $0.index == info.trackIndex && $0.size == info.size })
    else { return false }
    let target = file(of: stored, track)
    try? FileManager.default.removeItem(at: target)
    guard (try? FileManager.default.moveItem(at: url, to: target)) != nil else { return false }
    stored.isComplete = missingTracks(stored).isEmpty
    put(stored)
    return true
  }

  func remove(_ key: String) {
    try? FileManager.default.removeItem(at: folder(key))
    titles.removeAll { $0.key == key }
  }

  func file(of stored: StoredTitle, _ track: WatchTrack) -> URL {
    folder(stored.key).appending(path: "track_\(track.index).\(Self.safeName(track.fileExtension))")
  }

  func missingTracks(_ stored: StoredTitle) -> [WatchTrack] {
    stored.contents.tracks.filter { Self.size(of: file(of: stored, $0)) != $0.size }
  }

  func loadedTracks(_ stored: StoredTitle) -> [WatchTrack] {
    stored.contents.tracks.filter { Self.size(of: file(of: stored, $0)) == $0.size }
  }

  var freeBytes: Int64 {
    let attributes = try? FileManager.default.attributesOfFileSystem(forPath: root.path)
    return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
  }

  // MARK: - Fortschritt

  /// Fortschritt aus der Wiedergabe auf der Uhr; bleibt als Meldung liegen, bis das iPhone sie bestätigt.
  func record(_ key: String, position: Double, listenedSeconds: Int, isFinished: Bool) {
    guard var stored = title(key) else { return }
    stored.updatedAt = max(Self.now, stored.updatedAt + 1)
    stored.position = isFinished ? 0 : position
    put(stored)
    let title = stored.contents.title
    let open = reports.last { growing.contains($0.id) && $0.key == key && !$0.isFinished }
    let report = WatchReport(
      id: open?.id ?? UUID().uuidString, account: stored.account, itemId: title.itemId, episodeId: title.episodeId,
      position: position, duration: title.duration, isFinished: isFinished, updatedAt: stored.updatedAt,
      listenedSeconds: (open?.listenedSeconds ?? 0) + listenedSeconds)
    growing.insert(report.id)
    saveReports(reports.filter { $0.id != report.id } + [report])
  }

  /// Offenes für `account` (`nil` = noch unbekannt); ab jetzt wächst keine dieser Meldungen mehr.
  func reportsToSend(account: String?) -> [WatchReport] {
    let sending = Array(reports.filter { account == nil || $0.account == account }.prefix(Self.maximumReports))
    wereGrowing = growing.intersection(sending.map(\.id))
    growing.subtract(wereGrowing)
    return sending
  }

  /// Sicher nicht verschickt: dann muss nicht jede Minute eine neue Meldung dazukommen.
  func notSent() { growing.formUnion(wereGrowing) }

  /// `true`, wenn etwas davon noch offen war.
  func confirmReports(_ ids: [String]) -> Bool {
    let left = reports.filter { !ids.contains($0.id) }
    guard left.count != reports.count else { return false }
    saveReports(left)
    return true
  }

  /// Auf dem iPhone oder einem anderen Gerät weitergehört: von dort weitermachen.
  func adoptPhonePosition(_ phone: WatchTitle, isPlayingHere: Bool) {
    guard var stored = title(phone.key), !reports.contains(where: { $0.key == phone.key }),
      WatchProgressRules.adoptsPhonePosition(
        phoneUpdatedAt: phone.updatedAt, watchUpdatedAt: stored.updatedAt, isPlayingOnWatch: isPlayingHere)
    else { return }
    stored.position = phone.position
    stored.updatedAt = phone.updatedAt
    put(stored)
  }

  /// Das iPhone spielt genau hier: gilt immer, auch gegen offene Meldungen.
  func move(_ key: String, to position: Double) {
    guard var stored = title(key) else { return }
    stored.position = position
    stored.updatedAt = max(Self.now, stored.updatedAt + 1)
    put(stored)
  }

  // MARK: - Ablage

  static func safeName(_ name: String) -> String {
    name.replacing(/[^A-Za-z0-9_-]/, with: "_")
  }

  static func write<Value: Encodable>(_ value: Value, to file: URL) {
    // `.atomic`: ein leerer Akku mitten im Speichern darf den alten Stand nicht zerstören.
    try? JSONEncoder().encode(value).write(to: file, options: .atomic)
  }

  static func read<Value: Decodable>(_ type: Value.Type, from file: URL) -> Value? {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(type, from: $0) }
  }

  private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  private static func size(of file: URL) -> Int64? {
    ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value
  }

  private func folder(_ key: String) -> URL { titlesFolder.appending(path: Self.safeName(key)) }

  private func put(_ stored: StoredTitle) {
    try? FileManager.default.createDirectory(at: folder(stored.key), withIntermediateDirectories: true)
    Self.write(stored, to: folder(stored.key).appending(path: "title.json"))
    if let index = titles.firstIndex(where: { $0.key == stored.key }) { titles[index] = stored } else { titles.append(stored) }
  }

  private func saveReports(_ next: [WatchReport]) {
    reports = next
    Self.write(next, to: reportsFile)
  }
}
