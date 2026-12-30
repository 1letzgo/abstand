import Foundation

/// Rechnen über mehrere Audiodateien hinweg.
nonisolated enum WatchTracks {
  /// Datei (Listenplatz) und Sekunde darin für eine Stelle im ganzen Titel.
  static func locate(_ tracks: [WatchTrack], position: Double) -> (index: Int, seconds: Double) {
    guard !tracks.isEmpty else { return (0, 0) }
    let index = tracks.lastIndex { $0.start <= position + 0.001 } ?? 0
    let track = tracks[index]
    return (index, min(max(0, position - track.start), max(0, track.duration)))
  }

  static func position(_ tracks: [WatchTrack], index: Int, seconds: Double) -> Double {
    (tracks.indices.contains(index) ? tracks[index].start : 0) + max(0, seconds)
  }

  static func chapter(_ chapters: [WatchChapter], position: Double) -> String {
    chapters.last { $0.start <= position + 0.25 }?.title ?? ""
  }
}

/// Wer recht hat, wenn Uhr und iPhone denselben Titel kennen.
nonisolated enum WatchProgressRules {
  /// Fortschritt der Uhr übernehmen? Nie gegen eine laufende Wiedergabe und nie gegen einen neueren Stand.
  static func accepts(reportedAt: Int64, knownUpdatedAt: Int64?, isPlayingOnPhone: Bool) -> Bool {
    !isPlayingOnPhone && reportedAt > (knownUpdatedAt ?? 0)
  }

  /// Neueren Stand des iPhones auf der Uhr übernehmen, solange dort nichts läuft.
  static func adoptsPhonePosition(phoneUpdatedAt: Int64, watchUpdatedAt: Int64, isPlayingOnWatch: Bool) -> Bool {
    !isPlayingOnWatch && phoneUpdatedAt > watchUpdatedAt
  }
}
