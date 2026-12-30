import Foundation

/// Preset cron schedules for Audiobookshelf `autoDownloadSchedule` (5-field cron).
enum PodcastAutoDownloadInterval: String, CaseIterable, Identifiable, Equatable {
  case everyHour
  case every6Hours
  case every12Hours
  case daily
  case weekly

  var id: String { rawValue }

  var label: String {
    switch self {
    case .everyHour: String(localized: "Every hour")
    case .every6Hours: String(localized: "Every 6 hours")
    case .every12Hours: String(localized: "Every 12 hours")
    case .daily: String(localized: "Daily")
    case .weekly: String(localized: "Weekly")
    }
  }

  var cronExpression: String {
    switch self {
    case .everyHour: "0 * * * *"
    case .every6Hours: "0 */6 * * *"
    case .every12Hours: "0 */12 * * *"
    case .daily: "0 0 * * *"
    case .weekly: "0 0 * * 1"
    }
  }

  static let `default` = PodcastAutoDownloadInterval.daily

  static func from(cron: String?) -> PodcastAutoDownloadInterval {
    let normalized = normalizeCron(cron)
    if let match = allCases.first(where: { $0.cronExpression == normalized }) {
      return match
    }
    let parts = normalized.split(whereSeparator: \.isWhitespace).map(String.init)
    guard parts.count >= 5 else { return .default }
    let hour = parts[1]
    let dom = parts[2]
    let month = parts[3]
    let dow = parts[4]
    if dom == "*", month == "*", dow != "*" { return .weekly }
    // Stunden-Feld vor „täglich“ prüfen — `5 */6 * * *` hat auch `* * *` in Tag/Monat/Wochentag.
    if hour.hasPrefix("*/12") { return .every12Hours }
    if hour.hasPrefix("*/6") { return .every6Hours }
    if hour == "*" { return .everyHour }
    if dom == "*", month == "*" { return .daily }
    return .default
  }

  private static func normalizeCron(_ cron: String?) -> String {
    cron?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ") ?? ""
  }
}
