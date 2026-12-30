import Foundation
import UIKit
import os

// Hören ohne Server: Hörzeit merken und nachreichen, Statistik ergänzen, von selbst auf Downloads umschalten.
// Die Regeln dazu stehen ohne App-Bezug in `OfflineListening.swift` (geprüft durch `tests/run.sh`).

// MARK: - Hörzeit

extension AppModel {
  /// Hörzeit je Server **und** Benutzer: Ein Account-Wechsel darf sie nie einem anderen gutschreiben.
  func offlineListeningStorageKey() -> String {
    progressGuardStorageKey(base: Keys.offlineListeningLog)
  }

  static func loadOfflineListeningLog(storageKey: String) -> OfflineListeningLog {
    guard let data = UserDefaults.standard.data(forKey: storageKey),
      let log = try? JSONDecoder().decode(OfflineListeningLog.self, from: data)
    else { return OfflineListeningLog() }
    return log
  }

  /// Einziger Schreibweg: immer frisch laden, damit nach einem `await` nichts Dazugekommenes verloren geht.
  func mutateOfflineListeningLog(
    storageKey: String, refreshesDisplay: Bool = true, _ change: (inout OfflineListeningLog) -> Void
  ) {
    let before = Self.loadOfflineListeningLog(storageKey: storageKey)
    var log = before
    change(&log)
    guard log != before else { return }
    if log.isEmpty {
      UserDefaults.standard.removeObject(forKey: storageKey)
    } else if let data = try? JSONEncoder().encode(log) {
      UserDefaults.standard.set(data, forKey: storageKey)
    }
    guard refreshesDisplay, storageKey == offlineListeningStorageKey() else { return }
    refreshDisplayedListeningStats()
    rebuildListeningAchievementsIfDue()
  }

  /// - Parameter storageKey: vorab festgehaltener Account, falls der Aufrufer zwischendurch `await`et.
  func logOfflineListening(
    seconds: Int, libraryItemId: String, episodeId: String?, position: Double, duration: Double,
    at date: Date = Date(), storageKey: String? = nil
  ) {
    guard seconds > 0 else { return }
    mutateOfflineListeningLog(storageKey: storageKey ?? offlineListeningStorageKey()) {
      $0.add(
        seconds: seconds, libraryItemId: libraryItemId, episodeId: episodeId, position: position,
        duration: duration, at: date)
      $0.prune()
    }
  }

  /// Rest-Hörzeit des Players übernehmen, bevor er beendet oder vom Server getrennt wird.
  func logPendingPlayerListening() {
    guard let book = player.activeBook else { return }
    logOfflineListening(
      seconds: player.consumePendingListenSeconds(), libraryItemId: book.id,
      episodeId: player.activePlaybackEpisodeId, position: player.playbackGlobalPosition(),
      duration: player.totalDuration)
  }

  /// Bis 2.1 wurden nur Sekunden je Titel gemerkt: einmalig übernehmen, Tag und Stelle aus dem Fortschritt.
  private func migrateLegacyOfflineListeningSeconds() {
    let userKnown = !progressGuardUserId().isEmpty
    let scoped = progressGuardStorageKey(base: Keys.pendingOfflineListeningSeconds)
    for key in Set([scoped, Keys.pendingOfflineListeningSeconds]) {
      if key == Keys.pendingOfflineListeningSeconds, !userKnown { continue }
      guard let data = UserDefaults.standard.data(forKey: key) else { continue }
      if let map = try? ABSJSON.decoder().decode([String: Int].self, from: data) {
        for (progressKey, seconds) in map {
          guard let row = progressByItemId[progressKey] else { continue }
          let date = row.lastUpdate.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
          logOfflineListening(
            seconds: seconds, libraryItemId: row.libraryItemId, episodeId: row.episodeId,
            position: row.currentTime, duration: row.duration, at: min(date, Date()))
        }
      }
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  /// Gemerkte Hörzeit nachreichen, mit dem Tag, an dem gehört wurde.
  func flushPendingOfflineListeningTime() async {
    guard !isFlushingPendingOfflineListeningTime else { return }
    guard let c = client, isNetworkReachable, mayUseServerNetwork else { return }
    ensureLocalProgressLoaded()
    if localProgressLoaded { migrateLegacyOfflineListeningSeconds() }
    // Account vor dem ersten `await` festhalten.
    let storageKey = offlineListeningStorageKey()
    let unsent = Self.loadOfflineListeningLog(storageKey: storageKey).unsent
    guard !unsent.isEmpty else { return }
    isFlushingPendingOfflineListeningTime = true
    defer { isFlushingPendingOfflineListeningTime = false }
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    let batchSize = 50
    for start in stride(from: 0, to: unsent.count, by: batchSize) {
      let batch = Array(unsent[start..<min(start + batchSize, unsent.count)])
      do {
        let results = try await c.syncLocalSessions(
          batch, deviceId: PlaybackController.stableDeviceId(), appVersion: version)
        mutateOfflineListeningLog(storageKey: storageKey) { log in
          for result in results {
            if result.success, let entry = batch.first(where: { $0.id == result.id }) {
              log.markSent(entry)
            } else if result.isGone {
              log.remove(id: result.id)
            }
          }
          log.prune()
        }
      } catch {
        AppLog.library.warning(
          "Offline listening upload failed, kept: \(error.localizedDescription, privacy: .public)")
        return
      }
      guard client === c else { return }
    }
  }

  /// Nach einem Verbindungsfehler oder im Vordergrund: Antwortet der Server, Liegengebliebenes nachreichen;
  /// sonst gilt er als weg, und die Beobachtung übernimmt.
  func verifyServerReachable() {
    guard isServerReachable, !isCheckingServerAfterFailure, mayUseServerNetwork else { return }
    isCheckingServerAfterFailure = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isCheckingServerAfterFailure = false }
      let epoch = self.accountSessionEpoch
      let answers = await self.serverAnswers()
      guard epoch == self.accountSessionEpoch else { return }
      if answers {
        await self.flushPendingOfflineListeningTime()
      } else {
        self.isServerReachable = false
      }
    }
  }
}

// MARK: - Statistik

extension AppModel {
  /// Angezeigte Statistik = Stand des Servers plus Hörzeit, die darin noch fehlt.
  func refreshDisplayedListeningStats() {
    let log = Self.loadOfflineListeningLog(storageKey: offlineListeningStorageKey())
    let unsent = isClearingSessionState ? 0 : log.unsentSeconds
    if unsentListeningSeconds != unsent { unsentListeningSeconds = unsent }
    listeningStats = serverListeningStats?.adding(log)
  }

  /// Achievements gehen über die ganze Statistik: bei laufender Wiedergabe höchstens alle fünf Minuten.
  private func rebuildListeningAchievementsIfDue() {
    guard listeningStats != nil else { return }
    if let last = lastOfflineAchievementsRebuild, Date().timeIntervalSince(last) < 300 { return }
    lastOfflineAchievementsRebuild = Date()
    scheduleListeningAchievementsRebuild()
  }

  /// „Wird noch übertragen“ nur zeigen, wenn es wirklich hängt, nicht in den Sekunden zwischen zwei Syncs.
  var showsUnsentListeningHint: Bool {
    unsentListeningSeconds > 0 && (offlineHomeUIActive || !isServerReachable || !isNetworkReachable)
  }
}

// MARK: - Server beobachten

extension AppModel {
  enum HomeServerNotice: Equatable { case usingDownloads, unreachable }

  /// Hinweis auf Home; im bewusst gewählten Offline-Modus keiner.
  var homeServerNotice: HomeServerNotice? {
    guard isLoggedIn, !offlineHomeMode else { return nil }
    if offlineHomeModeAuto { return downloadedItemIds.isEmpty ? .unreachable : .usingDownloads }
    return isServerSilent && !isServerReachable ? .unreachable : nil
  }

  private var shouldWatchServer: Bool {
    isLoggedIn && !offlineHomeMode && !isClearingSessionState
      && (offlineHomeModeAuto || !isServerReachable)
      && UIApplication.shared.applicationState != .background
  }

  /// Aus `isServerReachable.didSet`.
  func serverReachabilityDidChange(from old: Bool) {
    guard isServerReachable else {
      startServerWatchIfNeeded()
      return
    }
    guard !old else { return }
    if isServerSilent { isServerSilent = false }
    serverWatch.reset()
    resumeUnfinishedDownloads()
    guard mayUseServerNetwork, !isLeavingOfflineMode else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      if self.localProgressLoaded, !self.pendingLocalProgressSyncKeys.isEmpty {
        _ = await self.syncOfflineProgressToServer()
      } else {
        await self.flushPendingOfflineListeningTime()
      }
    }
  }

  /// Läuft, solange der Server nicht antwortet, und endet von selbst.
  func startServerWatchIfNeeded() {
    guard serverWatchTask == nil, shouldWatchServer else { return }
    serverWatchGeneration &+= 1
    let generation = serverWatchGeneration
    serverWatchTask = Task { @MainActor [weak self] in
      var wait: TimeInterval = 3
      var bootstrapGrace = 3
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(wait))
        guard let self, !Task.isCancelled, self.shouldWatchServer else { break }
        // Dem App-Start den Vortritt lassen, aber nicht endlos: Ohne Server hängt er selbst in der Leitung.
        let isStarting = self.isAppBootstrapInProgress || self.isDeferredBootstrapNetworkRefreshInProgress
        if self.isLeavingOfflineMode || (isStarting && bootstrapGrace > 0) {
          if isStarting { bootstrapGrace -= 1 }
          wait = 2
          continue
        }
        await self.checkServerOnce(generation: generation)
        guard generation == self.serverWatchGeneration else { return }
        // Antwortet, aber die Anmeldung klappt nicht: nicht im Sekundentakt nachfragen.
        wait = self.serverWatch.failures == 0 ? 60 : self.serverWatch.nextDelay
      }
      if let self, generation == self.serverWatchGeneration { self.serverWatchTask = nil }
    }
  }

  func stopServerWatch() {
    serverWatchGeneration &+= 1
    serverWatchTask?.cancel()
    serverWatchTask = nil
    serverWatch.reset()
    isServerSilent = false
    isCheckingServer = false
  }

  /// Neues Netz, Vordergrund oder „Erneut versuchen“: sofort prüfen statt die Wartezeit abzuwarten.
  func checkServerNow() {
    guard shouldWatchServer, !isAppBootstrapInProgress, !isDeferredBootstrapNetworkRefreshInProgress,
      !isLeavingOfflineMode
    else {
      startServerWatchIfNeeded()
      return
    }
    serverWatchGeneration &+= 1
    let generation = serverWatchGeneration
    serverWatchTask?.cancel()
    serverWatchTask = Task { @MainActor [weak self] in
      await self?.checkServerOnce(generation: generation)
      guard let self, generation == self.serverWatchGeneration else { return }
      self.serverWatchTask = nil
      self.startServerWatchIfNeeded()
    }
  }

  private func checkServerOnce(generation: Int) async {
    let epoch = accountSessionEpoch
    isCheckingServer = true
    let answered = await serverAnswers()
    guard generation == serverWatchGeneration else { return }
    isCheckingServer = false
    guard epoch == accountSessionEpoch, !isClearingSessionState else { return }
    let step = serverWatch.record(
      answered: answered, isAutomaticOffline: offlineHomeModeAuto, isManualOffline: offlineHomeMode,
      hasDownloads: !downloadedItemIds.isEmpty)
    let silent = !answered && serverWatch.failures >= ServerWatch.failuresBeforeOffline
    if isServerSilent != silent { isServerSilent = silent }
    switch step {
    case .goOffline:
      offlineHomeModeAuto = true
      scheduleOfflineModeTransition(entering: true)
    case .goOnline:
      exitOfflineHomeUI()
    case .none:
      if answered, mayUseServerNetwork { await probeServerConnection() }
    }
  }

  /// Antwortet der Server gerade? Beide Adressen, ohne Anmeldedaten. Manche Server sperren `/status`:
  /// dann entscheidet eine angemeldete Anfrage.
  func serverAnswers() async -> Bool {
    guard isNetworkReachable, let primary = ABSAPIClient.normalizeServerURL(serverURL) else { return false }
    let url = await ServerAddressRouter.shared.reevaluate(primary)
    if await ServerAddressRouter.isAudiobookshelf(at: url) { return true }
    guard !Task.isCancelled, let c = clientForOfflineLocalPlayback() else { return false }
    let reply = await AbstandDeadline.value(within: 5) { () async -> Bool? in
      do {
        _ = try await c.libraries()
        return true
      } catch ABSAPIError.unauthorized {
        return true
      } catch {
        return false
      }
    }
    return reply ?? false
  }
}

// MARK: - Welche Hörposition gilt

extension AppModel {
  func serverListeningState(_ row: ABSUserMediaProgress) -> ListeningPositionRule.ServerState {
    .init(position: row.currentTime, updatedAt: row.lastUpdate, isFinished: row.isFinished)
  }

  private func fetchServerListeningState(
    libraryItemId: String, episodeId: String?, within seconds: Double
  ) async -> ListeningPositionRule.ServerState? {
    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return nil }
    let row = await AbstandDeadline.value(within: seconds) {
      (try? await c.fetchMediaProgress(libraryItemId: libraryItemId, episodeId: episodeId)) ?? nil
    }
    return row.map(serverListeningState)
  }

  /// Startstelle eines Titels, wenn Gerät und Server Verschiedenes sagen: der neuere Stand.
  func resolvedStartPosition(
    libraryItemId: String, episodeId: String?, local: Double, session: Double
  ) async -> Double {
    if abs(session - local) <= ListeningPositionRule.sameSpotTolerance { return local }
    let key = episodeId.map { "\(libraryItemId)-\($0)" } ?? libraryItemId
    let localUpdatedAt = progressByItemId[key]?.lastUpdate
    let isUnsent = pendingLocalProgressSyncKeys.contains(key)
    let server = await fetchServerListeningState(libraryItemId: libraryItemId, episodeId: episodeId, within: 2)
    return ListeningPositionRule.startPosition(
      local: local, localUpdatedAt: localUpdatedAt, localIsUnsent: isUnsent, sessionPosition: session,
      server: server)
  }

  /// Weiterhören eines noch geladenen Titels: neuere Stelle von einem anderen Gerät, sonst `nil`.
  func newerServerPosition(
    libraryItemId: String, episodeId: String?, position: Double, since: Date, lastSent: Double?
  ) async -> Double? {
    guard isServerReachable else { return nil }
    let server = await fetchServerListeningState(libraryItemId: libraryItemId, episodeId: episodeId, within: 1.5)
    return ListeningPositionRule.jumpTarget(
      position: position, pausedAt: since, lastSent: lastSent, server: server)
  }
}
