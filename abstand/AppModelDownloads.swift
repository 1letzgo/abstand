import Foundation

/// Ein begonnener Download, der noch nicht fertig ist. Überlebt App-Neustart und Account-Wechsel.
struct UnfinishedDownload: Codable, Identifiable, Equatable {
  var storageItemId: String
  var libraryItemId: String
  var episodeId: String?
  var libraryId: String?
  var title: String
  var author: String
  /// Nur der Account, der den Download begonnen hat, darf ihn fortsetzen.
  var accountKey: String?
  /// Smart Download: nur im WLAN fortsetzen.
  var wifiOnly: Bool
  /// Wartet auf den Nutzer (Speicher voll) statt automatisch weiterzumachen.
  var needsUserAction: Bool = false
  /// Grund der letzten Unterbrechung für die Anzeige.
  var message: String?

  var id: String { storageItemId }

  static func load() -> [UnfinishedDownload] {
    guard let data = UserDefaults.standard.data(forKey: AppModel.Keys.unfinishedDownloads) else { return [] }
    return (try? ABSJSON.decoder().decode([UnfinishedDownload].self, from: data)) ?? []
  }
}

extension AppModel {
  /// Automatische Versuche desselben Titels höchstens so oft.
  private static let automaticDownloadCooldown: TimeInterval = 30

  /// Unterbrochene Downloads des aktiven Accounts, die gerade weder laden noch warten.
  var pausedDownloads: [UnfinishedDownload] {
    unfinishedDownloads.filter {
      $0.accountKey == activeAccountKey && downloads.activeItemId != $0.storageItemId
        && !downloads.queuedItemIds.contains($0.storageItemId)
    }
  }

  func pausedDownload(storageItemId: String) -> UnfinishedDownload? {
    pausedDownloads.first { $0.storageItemId == storageItemId }
  }

  func noteDownloadStarted(book: ABSBook, episodeId: String?, storageItemId: String, wifiOnly: Bool) {
    let episode = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let entry = UnfinishedDownload(
      storageItemId: storageItemId,
      libraryItemId: book.id,
      episodeId: episode.isEmpty ? nil : episode,
      libraryId: book.libraryId,
      title: book.displayTitle,
      author: book.displayAuthors,
      accountKey: activeAccountKey,
      wifiOnly: wifiOnly
    )
    unfinishedDownloads.removeAll { $0.storageItemId == storageItemId }
    unfinishedDownloads.append(entry)
    persistUnfinishedDownloads()
  }

  func noteDownloadEnded(storageItemId: String, outcome: DownloadOutcome, silent: Bool) {
    switch outcome {
    case .finished, .cancelled:
      forgetUnfinishedDownload(storageItemId: storageItemId)
    case .failed(let error):
      forgetUnfinishedDownload(storageItemId: storageItemId)
      if !silent { errorMessage = Self.finalDownloadMessage(error) }
    case .interrupted(let error):
      guard let i = unfinishedDownloads.firstIndex(where: { $0.storageItemId == storageItemId }) else { return }
      let isStorageFull = error is DownloadStorageError
      unfinishedDownloads[i].needsUserAction = isStorageFull
      unfinishedDownloads[i].message = Self.interruptedDownloadMessage(error)
      persistUnfinishedDownloads()
      if isStorageFull, !silent { errorMessage = error.localizedDescription }
    }
  }

  func forgetUnfinishedDownload(storageItemId: String) {
    guard unfinishedDownloads.contains(where: { $0.storageItemId == storageItemId }) else { return }
    unfinishedDownloads.removeAll { $0.storageItemId == storageItemId }
    lastAutomaticDownloadAttempt[storageItemId] = nil
    persistUnfinishedDownloads()
  }

  /// Account entfernt: niemand kann seine angefangenen Downloads noch fortsetzen.
  func discardUnfinishedDownloads(accountKey: String) {
    for entry in unfinishedDownloads where entry.accountKey == accountKey {
      downloads.cancel(itemId: entry.storageItemId)
      downloads.deleteDownload(itemId: entry.storageItemId)
      pendingDownloadCatalog.removeValue(forKey: entry.storageItemId)
      forgetUnfinishedDownload(storageItemId: entry.storageItemId)
    }
  }

  private func persistUnfinishedDownloads() {
    guard let data = try? ABSJSON.encoder().encode(unfinishedDownloads) else { return }
    UserDefaults.standard.set(data, forKey: Keys.unfinishedDownloads)
  }

  /// Vom Nutzer in „Manage downloads“ oder am Titel angestoßen.
  func resumeDownload(_ entry: UnfinishedDownload) {
    startUnfinishedDownload(entry, silent: false)
  }

  /// Setzt unterbrochene Downloads des aktiven Accounts fort — bei Netzrückkehr, App-Start, Rückkehr in
  /// die App und nach erneuter Anmeldung. Ohne Meldungen; Dauerfehler bremst der Mindestabstand.
  func resumeUnfinishedDownloads(ignoringCooldown: Bool = false) {
    guard isNetworkReachable, !offlineHomeUIActive, !isSessionExpired, client != nil else { return }
    let now = Date()
    for entry in pausedDownloads where !entry.needsUserAction {
      if entry.wifiOnly, !networkUsesUnmeteredLAN { continue }
      if !ignoringCooldown, let last = lastAutomaticDownloadAttempt[entry.storageItemId],
        now.timeIntervalSince(last) < Self.automaticDownloadCooldown
      {
        continue
      }
      lastAutomaticDownloadAttempt[entry.storageItemId] = now
      startUnfinishedDownload(entry, silent: true)
    }
  }

  private func startUnfinishedDownload(_ entry: UnfinishedDownload, silent: Bool) {
    // Schon fertig (z. B. Eintrag blieb nach einem Absturz stehen)?
    if downloadedItemIds.contains(entry.storageItemId) {
      forgetUnfinishedDownload(storageItemId: entry.storageItemId)
      return
    }
    let stub = ABSBook.fromDownloadManifest(
      ABSDownloadManifest(
        format: 1,
        libraryItemId: entry.libraryItemId,
        episodeId: entry.episodeId,
        libraryId: entry.libraryId,
        displayTitle: entry.title,
        displayAuthor: entry.author,
        playSessionId: "",
        savedAtEpoch: Date().timeIntervalSince1970,
        audioFileExtension: nil,
        totalDuration: nil,
        tracks: [],
        chapters: nil
      ))
    beginOfflineItemDownload(
      book: stub, episodeId: entry.episodeId, storageItemId: entry.storageItemId,
      wifiOnly: entry.wifiOnly, silent: silent)
  }

  /// iOS hat die App für fertige Hintergrund-Downloads geweckt: übernehmen, auch ohne sichtbare Oberfläche.
  func finishBackgroundDownloads() {
    restoreServerClientIfNeeded()
    resumeUnfinishedDownloads(ignoringCooldown: true)
  }

  private static func interruptedDownloadMessage(_ error: Error) -> String {
    if error is DownloadStorageError { return error.localizedDescription }
    if case ABSAPIError.unauthorized = error { return String(localized: "Sign in again to continue.") }
    if case ABSAPIError.httpStatus = error { return String(localized: "The server had a problem. Continues automatically.") }
    return String(localized: "Continues when the connection is back.")
  }

  private static func finalDownloadMessage(_ error: Error) -> String {
    if case ABSAPIError.httpStatus(let code, _) = error {
      return code == 403
        ? String(localized: "Your account isn’t allowed to download this title.")
        : String(localized: "This title is no longer available on the server.")
    }
    return error.localizedDescription
  }
}
