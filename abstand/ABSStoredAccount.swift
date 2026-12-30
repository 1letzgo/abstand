import Foundation

/// Persistierter Audiobookshelf-Account (Token + Metadaten für schnellen Wechsel).
struct ABSStoredAccount: Codable, Identifiable, Equatable {
  var accountKey: String
  var serverURL: String
  var token: String
  /// Refresh-Token für `/auth/refresh`; `nil` bei Legacy-Sessions (altes, nicht ablaufendes Token).
  var refreshToken: String? = nil
  var userId: String
  var username: String
  var userType: String?
  var booksLibraryId: String?
  var podcastsLibraryId: String?
  /// Legacy: spiegelte nur `booksLibraryId` — nicht als eBook-Primary lesen (siehe `primaryEbooksLibraryId`).
  var ebooksLibraryId: String?
  /// Aktive Books-Library-IDs (inkl. Primary); `nil` = noch nicht migriert.
  var activeBooksLibraryIds: [String]? = nil
  /// Aktive Podcast-Library-IDs (inkl. Primary); `nil` = noch nicht migriert.
  var activePodcastLibraryIds: [String]? = nil
  /// Primary eBook-Library (`Keys.ebooksLibrary`); `nil` = nie gewählt → automatisch wie Audiobooks.
  var primaryEbooksLibraryId: String? = nil
  /// Aktive eBook-Library-IDs (inkl. eBook-Primary); `nil` = noch nicht migriert.
  var activeEbooksLibraryIds: [String]? = nil
  /// Zweite Adresse desselben Servers (zu Hause / unterwegs); `serverURL` bleibt die Identität.
  var alternateServerURL: String? = nil
  var lastUsedAt: Date

  var id: String { accountKey }

  static func makeKey(serverURL: String, userId: String) -> String {
    let normalized =
      ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString.lowercased()
      ?? serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let uid = userId.trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(normalized)|\(uid)"
  }

  var displayServerHost: String {
    ABSAPIClient.normalizeServerURL(serverURL)?.host ?? serverURL
  }

  var displayUsername: String {
    let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? String(localized: "Account") : name
  }
}

enum ABSStoredAccountsPersistence {
  static let accountsKey = "abstand_stored_accounts"
  static let activeAccountKey = "abstand_active_account_key"

  static func loadAccounts() -> [ABSStoredAccount] {
    guard let data = UserDefaults.standard.data(forKey: accountsKey) else { return [] }
    return (try? ABSJSON.decoder().decode([ABSStoredAccount].self, from: data)) ?? []
  }

  static func saveAccounts(_ accounts: [ABSStoredAccount]) {
    guard let data = try? ABSJSON.encoder().encode(accounts) else { return }
    UserDefaults.standard.set(data, forKey: accountsKey)
  }

  static func loadActiveAccountKey() -> String? {
    UserDefaults.standard.string(forKey: activeAccountKey)
  }

  static func saveActiveAccountKey(_ key: String?) {
    if let key, !key.isEmpty {
      UserDefaults.standard.set(key, forKey: activeAccountKey)
    } else {
      UserDefaults.standard.removeObject(forKey: activeAccountKey)
    }
  }
}
