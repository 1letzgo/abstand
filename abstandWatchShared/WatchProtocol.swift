import Foundation

// Sprache zwischen Uhr und iPhone. Die Uhr fragt (`WatchRequest`), das iPhone antwortet oder meldet
// Neues (`PhoneUpdate`). Anmeldung und Server kennt nur das iPhone. Gegenstück zu Android: `watchlink`.

/// Ein Hörbuch oder eine Podcast-Folge; `key` ist auf beiden Geräten derselbe.
nonisolated struct WatchTitle: Codable, Equatable, Sendable, Identifiable {
  var itemId: String
  var episodeId: String?
  var title: String
  var author = ""
  var duration: Double = 0
  var position: Double = 0
  /// Stand von `position` in Millisekunden seit 1970; 0 = nie gehört.
  var updatedAt: Int64 = 0

  var id: String { key }
  var key: String { Self.key(itemId: itemId, episodeId: episodeId) }

  static func key(itemId: String, episodeId: String?) -> String {
    let episode = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return episode.isEmpty ? itemId : "\(itemId)-\(episode)"
  }
}

nonisolated struct WatchNowPlaying: Codable, Equatable, Sendable {
  var title: WatchTitle
  var chapter = ""
  var isPlaying = false
  var rate: Float = 1

  /// Position nach `elapsed` Sekunden seit Empfang, ohne dass das iPhone jede Sekunde senden muss.
  func position(after elapsed: Double) -> Double {
    let position = title.position + (isPlaying ? max(0, elapsed) * Double(rate) : 0)
    return title.duration > 0 ? min(max(0, position), title.duration) : max(0, position)
  }
}

/// Eine Audiodatei eines Titels; `start` und `duration` in Sekunden, `size` in Bytes.
nonisolated struct WatchTrack: Codable, Equatable, Sendable {
  var index: Int
  var start: Double
  var duration: Double
  var size: Int64
  var fileExtension: String
}

nonisolated struct WatchChapter: Codable, Equatable, Sendable {
  var start: Double
  var title: String
}

/// Alles, was die Uhr zum Abspielen ohne iPhone braucht, außer den Dateien selbst.
nonisolated struct WatchContents: Codable, Equatable, Sendable {
  var account: String
  var title: WatchTitle
  var tracks: [WatchTrack]
  var chapters: [WatchChapter] = []
}

/// Fortschritt von der Uhr. `id` macht die Meldung einmalig, falls sie doppelt ankommt.
nonisolated struct WatchReport: Codable, Equatable, Sendable, Identifiable {
  var id: String
  var account: String
  var itemId: String
  var episodeId: String?
  var position: Double
  var duration: Double
  var isFinished = false
  var updatedAt: Int64
  var listenedSeconds = 0

  var key: String { WatchTitle.key(itemId: itemId, episodeId: episodeId) }
}

/// Auftrag, einen Titel auf die Uhr zu kopieren. Das iPhone merkt ihn sich, bis alle Dateien unterwegs sind.
nonisolated struct WatchCopyOrder: Codable, Equatable, Sendable {
  var title: WatchTitle
  /// Freier Platz auf der Uhr in Bytes.
  var freeBytes: Int64
  /// Schon vorhandene Dateien.
  var loaded: [WatchTrack] = []
}

nonisolated enum WatchCopyFailure: String, Codable, Sendable {
  case notEnoughSpace, unavailable, interrupted
}

/// Stand eines Kopierauftrags aus Sicht des iPhones.
nonisolated struct WatchCopyState: Codable, Equatable, Sendable {
  var key: String
  /// `true`, solange das iPhone den Titel erst selbst lädt.
  var isLoadingOnPhone = false
  /// Bytes der gerade laufenden Übertragungen.
  var bytesInFlight: Int64 = 0
}

nonisolated enum WatchControl: String, Codable, Sendable {
  case toggle, pause, back, forward, nextRate
}

nonisolated enum WatchRequest: Codable, Equatable, Sendable {
  /// Die Uhr-App ist sichtbar: Stand schicken.
  case hello
  case control(WatchControl)
  /// Auf dem iPhone abspielen.
  case play(itemId: String, episodeId: String?)
  case copy(WatchCopyOrder)
  case cancelCopy(key: String)
  case cover(itemId: String)
  case reports([WatchReport])
}

nonisolated struct PhoneState: Codable, Equatable, Sendable {
  /// Fingerabdruck des Kontos, `nil` = abgemeldet.
  var account: String?
  var nowPlaying: WatchNowPlaying?
  var continueListening: [WatchTitle] = []
  var downloads: [WatchTitle] = []
  var copies: [WatchCopyState] = []
  var backSeconds = 15
  var forwardSeconds = 30
  /// Zeitpunkt in Sekunden seit 1970: ein liegen gebliebener Stand darf keine Position hochrechnen.
  var sentAt: Double = 0
}

nonisolated enum PhoneUpdate: Codable, Equatable, Sendable {
  case state(PhoneState)
  case contents(WatchContents)
  case copyFailed(key: String, WatchCopyFailure)
  /// JPEG, leer = kein Cover.
  case cover(itemId: String, Data)
  case playFailed(key: String)
  /// Diese Meldungen sind verbucht und können auf der Uhr weg.
  case reportsDone([String])
}

/// Gepacktes JSON; Unbekanntes (neuere App auf der Gegenseite) ergibt `nil` statt eines Absturzes.
nonisolated enum WatchCodec {
  /// Obergrenze von WatchConnectivity für eine Nachricht (64 KB), mit Luft für die Verpackung.
  static let maximumBytes = 60_000
  /// Schlüssel, unter dem eine Nachricht in `applicationContext` und `userInfo` steckt.
  static let payloadKey = "payload"

  static func encode<Message: Encodable>(_ message: Message) -> Data? {
    guard let json = try? JSONEncoder().encode(message) else { return nil }
    return try? (json as NSData).compressed(using: .zlib) as Data
  }

  static func decode<Message: Decodable>(_ type: Message.Type, from data: Data) -> Message? {
    guard let json = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
    return try? JSONDecoder().decode(type, from: json)
  }
}

/// Angaben, die mit jeder Audiodatei zur Uhr reisen.
nonisolated struct WatchFileInfo: Sendable {
  var key: String
  var trackIndex: Int
  var size: Int64

  init(key: String, trackIndex: Int, size: Int64) {
    self.key = key
    self.trackIndex = trackIndex
    self.size = size
  }

  init?(metadata: [String: Any]?) {
    guard let key = metadata?["key"] as? String, let track = metadata?["track"] as? Int,
      let size = metadata?["size"] as? Int
    else { return nil }
    self.init(key: key, trackIndex: track, size: Int64(size))
  }

  var metadata: [String: Any] { ["key": key, "track": trackIndex, "size": Int(size)] }
}
