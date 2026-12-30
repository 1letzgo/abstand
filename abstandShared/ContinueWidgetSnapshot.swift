import AppIntents
import Foundation

// Gehört zu App und Widget-Extension: Die App schreibt den Stand in die gemeinsame App Group,
// das Widget zeichnet ihn. Weder Token noch Serveradresse stehen darin.

nonisolated struct ContinueWidgetItem: Codable, Hashable, Identifiable, Sendable {
  var itemId: String
  var episodeId: String?
  var title: String
  var author: String
  /// 0…1
  var progress: Double
  var remainingSeconds: Double
  /// Dateiname im `covers`-Ordner des Snapshots.
  var coverFile: String?

  var id: String { episodeId.map { "\(itemId)-\($0)" } ?? itemId }
}

nonisolated struct ContinueWidgetSnapshot: Codable, Hashable, Sendable {
  var items: [ContinueWidgetItem] = []
  /// `id` des laufenden Titels.
  var playingId: String?
}

nonisolated enum ContinueWidgetStore {
  static let appGroup = "group.de.letzgo.abstand"
  static let widgetKind = "de.letzgo.abstand.continue"
  /// Mehr zeigt kein Widget.
  static let maximumItems = 4
  /// Kantenlänge der abgelegten Cover in Pixeln.
  static let coverPixelSize = 360

  private static var directory: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
      .appendingPathComponent("ContinueWidget", isDirectory: true)
  }

  private static var snapshotURL: URL? { directory?.appendingPathComponent("snapshot.json") }

  static var coversDirectory: URL? { directory?.appendingPathComponent("covers", isDirectory: true) }

  static func load() -> ContinueWidgetSnapshot {
    guard let url = snapshotURL, let data = try? Data(contentsOf: url),
      let snapshot = try? JSONDecoder().decode(ContinueWidgetSnapshot.self, from: data)
    else { return ContinueWidgetSnapshot() }
    return snapshot
  }

  static func save(_ snapshot: ContinueWidgetSnapshot) throws {
    guard let url = snapshotURL, let covers = coversDirectory else { return }
    try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
    try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    // Cover entfernter Titel wegräumen.
    let used = Set(snapshot.items.compactMap(\.coverFile))
    for file in (try? FileManager.default.contentsOfDirectory(atPath: covers.path)) ?? []
    where !used.contains(file) {
      try? FileManager.default.removeItem(at: covers.appendingPathComponent(file))
    }
  }

  static func coverURL(_ file: String?) -> URL? {
    guard let file, !file.isEmpty else { return nil }
    return coversDirectory?.appendingPathComponent(file)
  }
}

/// Brücke Intent → App, wie `SleepTimerActivityActionHub`.
@MainActor
enum ContinueWidgetActionHub {
  static var handler: ((_ itemId: String, _ episodeId: String?) async -> Void)?
}

/// Play/Pause im Widget. Läuft als `AudioPlaybackIntent` im App-Prozess, auch wenn die App dafür
/// erst im Hintergrund startet.
struct ToggleWidgetTitleIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play title"
  static let isDiscoverable = false

  @Parameter(title: "Title")
  var itemId: String

  @Parameter(title: "Episode")
  var episodeId: String?

  init() {}

  init(itemId: String, episodeId: String?) {
    self.itemId = itemId
    self.episodeId = episodeId
  }

  @MainActor
  func perform() async throws -> some IntentResult {
    await ContinueWidgetActionHub.handler?(itemId, episodeId)
    return .result()
  }
}
