import Combine
import Foundation
import Network
import os
import ReadiumShared
import SwiftData
import SwiftUI
import UIKit

/// Session/Auth- und Bootstrap-Domäne von `AppModel` — mechanisch aus AppModel.swift ausgelagert
/// (Struktur-Plan Schritt 2a: MARK-Auslagerung ohne Verhaltensänderung).
extension AppModel {
  // MARK: - Session / Auth
  // MARK: - Session / Auth

  func bootstrapFromStoredCredentials() async {
    if Task.isCancelled { return }
    let sp = AppLog.launchSignposter.beginInterval("bootstrap")
    defer { AppLog.launchSignposter.endInterval("bootstrap", sp) }
    guard ABSAPIClient.normalizeServerURL(serverURL) != nil, !token.isEmpty else { return }
    bootstrapSupersededByOffline = false

    // SwiftData-Store für den aktiven Account öffnen/wechseln (noch ohne Domänen-Daten, siehe Migrationsplan).
    if let localStore = currentLocalLibraryStore() {
      Task.detached(priority: .utility) {
        await localStore.markOpened()
      }
    }

    if offlineHomeMode {
      isAppBootstrapInProgress = false
      scheduleFinishDeferredLaunchLocalRestore()
      await bootstrapLocalSessionOnly()
      scheduleDeferredWorkAfterConnect()
      return
    }

    // Nur Downloads-Manifest früh — Katalog/Prewarm erst nach Connect + Home/Player.
    scheduleFinishDeferredLaunchLocalRestore()

    // Continue-Cache aus init fertig anwenden, bevor Cache-vs-Network entschieden wird.
    await waitForHomeContinueLaunchRestoreIfNeeded()
    guard !bootstrapSupersededByOffline else { return }

    // `scheduleHomeLaunchRestoreFromLocalStore()` in init — Home/Katalog sofort aus Cache.
    let hadCachedBootstrap = hasCachedBootstrapContent
    if !hadCachedBootstrap {
      isAppBootstrapInProgress = true
    }
    defer {
      if !bootstrapSupersededByOffline {
        isAppBootstrapInProgress = false
        flushTabVisibilityAfterBootstrap()
      }
      bootstrapSupersededByOffline = false
    }
    restoreServerClientIfNeeded()

    if hadCachedBootstrap {
      // LocalStore: Netzwerk parallel; Overlay bleibt bis Floating Bar bereit.
      deferredBootstrapNetworkTask?.cancel()
      deferredBootstrapNetworkTask = Task(priority: .utility) { @MainActor in
        await self.performDeferredBootstrapNetworkRefresh()
      }
      await finishLaunchPresentationAfterBootstrap()
      return
    }

    // Ohne Cache: Overlay bis Continue online (ggf. nach Authorize-Fallback).
    await performDeferredBootstrapNetworkRefresh()
    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
    await finishLaunchPresentationAfterBootstrap()
  }

  /// Home-Refresh und Mini-Player nach Bootstrap — blockiert Kaltstart nur ohne Cache.
  private func finishLaunchPresentationAfterBootstrap() async {
    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
    // Continue-Cache zuerst fertig anwenden — sonst force-Network bevor Shelves da sind.
    await waitForHomeContinueLaunchRestoreIfNeeded()
    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
    let hadCachedHome = !startShelves.isEmpty
    async let home = loadStartDashboard(
      skipAuthorizeRefresh: true,
      force: !hadCachedHome
    )
    async let player: Void = restoreLastPlayedOnLaunch()
    _ = await (home, player)
    await waitForLaunchFloatingPlayerReady()
    floatingChrome.syncChrome()
    if hadCachedHome {
      // Server-Abgleich im Hintergrund — local-first: kein Continue-Replace, Continue reading bleibt.
      Task(priority: .utility) { @MainActor in
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !self.offlineHomeUIActive, !self.bootstrapSupersededByOffline else { return }
        await self.loadStartDashboard(skipAuthorizeRefresh: true, force: true)
      }
    }
    scheduleDeferredWorkAfterConnect()
    resumeUnfinishedDownloads()
  }

  /// Katalog-Caches, Tab-Prewarm und Server-Reload — erst nach Connect, Home und Player.
  private func scheduleDeferredWorkAfterConnect() {
    guard !suppressDeferredWorkAfterBootstrap else { return }
    scheduleDeferredCatalogLocalRestoreAfterBootstrap()
    scheduleSecondaryTabPrewarm()
    scheduleDeferredCatalogReloadAfterBootstrap()
  }

  /// Laufende Bootstrap-/Katalog-Tasks abbrechen (Account-Wechsel, Logout, Offline während Bootstrap).
  func cancelDeferredBootstrapWork() {
    bootstrapCatalogReloadTask?.cancel()
    bootstrapCatalogReloadTask = nil
    deferredCatalogLocalRestoreTask?.cancel()
    deferredCatalogLocalRestoreTask = nil
    launchLocalRestoreTask?.cancel()
    launchLocalRestoreTask = nil
    homeLaunchLocalRestoreTask?.cancel()
    homeLaunchLocalRestoreTask = nil
    deferredBootstrapNetworkTask?.cancel()
    deferredBootstrapNetworkTask = nil
    deferredBootstrapAuthorizeTask?.cancel()
    deferredBootstrapAuthorizeTask = nil
    deferredLibrariesFetchTask?.cancel()
    deferredLibrariesFetchTask = nil
    storedCredentialsBootstrapTask?.cancel()
    storedCredentialsBootstrapTask = nil
    startDashboardPostProcessingTask?.cancel()
    startDashboardPostProcessingTask = nil
    booksToolbarSortReloadTask?.cancel()
    booksToolbarSortReloadTask = nil
    podcastCatalogSortReloadTask?.cancel()
    podcastCatalogSortReloadTask = nil
    searchTask?.cancel()
    searchTask = nil
    podcastSearchTask?.cancel()
    podcastSearchTask = nil
    podcastDirectorySearchTask?.cancel()
    podcastDirectorySearchTask = nil
    podcastLibrarySearchTask?.cancel()
    podcastLibrarySearchTask = nil
    libraryReloadSerial &+= 1
    startDashboardGeneration &+= 1
    authorizeApplyGeneration &+= 1
    deferredBooksCatalogLocalRestoreScheduled = false
    deferredBrowseListsLocalRestoreScheduled = false
    shouldPrewarmSecondaryTabs = false
  }

  /// Nach Account-Wechsel: LocalStore + Server-Kataloge für alle Tabs neu aufbauen.
  private func reloadAllViewsAfterAccountSwitch() async {
    guard !offlineHomeUIActive else { return }
    cancelDeferredBootstrapWork()
    await finishDeferredLaunchLocalRestore()
    async let settings: Bool = reloadSettingsTab(reloadCatalogs: true)
    async let home = loadStartDashboard(skipAuthorizeRefresh: true, force: true)
    _ = await (settings, home)
    scheduleSecondaryTabPrewarm()
  }

  /// Floating Bar: kurz stabilisieren bis Titel/Controls sichtbar (oder kein Resume).
  private func waitForLaunchFloatingPlayerReady() async {
    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
    var stableReadyStreak = 0
    for _ in 0..<120 {
      if bootstrapSupersededByOffline || offlineHomeUIActive { return }
      floatingChrome.syncChrome()
      if isLaunchFloatingPlayerReadyForInteraction() {
        stableReadyStreak += 1
        if stableReadyStreak >= 3 {
          try? await Task.sleep(nanoseconds: 150_000_000)
          floatingChrome.syncChrome()
          return
        }
      } else {
        stableReadyStreak = 0
      }
      // Kein Resume — Restore abgeschlossen, Floating Bar entfällt.
      if !isRestoringLaunchPlayback, !isPreparingPlayback, player.activeBook == nil {
        return
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
  }

  private func isLaunchFloatingPlayerReadyForInteraction() -> Bool {
    guard !isRestoringLaunchPlayback, !isPreparingPlayback else { return false }
    guard player.activeBook != nil else { return true }
    guard player.isPlaybackControlsReady else { return false }
    let snap = TabAccessoryMiniPlayerSnapshot.make(model: self)
    guard snap.activeBookId != nil, snap.canTogglePlayback, !snap.showsConnectionLoading else { return false }
    let title = snap.primaryLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty, title != String(localized: "Loading…") else { return false }
    return floatingChrome.gate.chromeVisible
  }

  /// Lazy-Bootstrap: Continue ohne `/authorize`; Authorize nur bei fehlgeschlagenem Continue-Refresh.
  /// URLSession mit `waitsForConnectivity = true` queued Requests automatisch — kein `NWPathMonitor`-Polling nötig.
  /// Nach erfolgreichem Continue: `/authorize` deferred nachladen für User-Type/Admin-Status.
  private func performDeferredBootstrapNetworkRefresh() async {
    let sp = AppLog.launchSignposter.beginInterval("refreshBootstrap")
    defer { AppLog.launchSignposter.endInterval("refreshBootstrap", sp) }
    isDeferredBootstrapNetworkRefreshInProgress = true
    defer { isDeferredBootstrapNetworkRefreshInProgress = false }

    if bootstrapSupersededByOffline || offlineHomeUIActive { return }

    guard ABSAPIClient.normalizeServerURL(serverURL) != nil, !token.isEmpty else { return }
    restoreServerClientIfNeeded()
    guard client != nil else { return }
    offlineHomeModeAuto = false

    let forceContinue = !hasCachedBootstrapContent
    var result = await loadStartDashboard(skipAuthorizeRefresh: true, force: forceContinue)
    if needsAuthorizeFallbackForContinue(result, attemptedOnline: result.attemptedNetwork) {
      await refreshProgressFromServer()
      guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
      result = await loadStartDashboard(skipAuthorizeRefresh: true, force: true)
      if !result.appliedOnline, let error = result.error, !hasCachedBootstrapContent {
        isRestoringLaunchPlayback = false
        player.setMiniPlayerPlaceholder(false)
        publishErrorUnlessBenignCancellation(error)
        if !isAuthHTTPStatus(error) {
          isServerReachable = false
          offlineHomeModeAuto = true
          mainTab = .start
          await prepareForOfflineHomeMode()
          await bootstrapLocalSessionOnly()
          await reloadLibraryViewsForModeTransition()
        }
        return
      }
    }

    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }

    if !result.attemptedNetwork {
      // Cache bereits vorhanden → `loadStartDashboard` hat früh zurückgegeben, ohne
      // tatsächlich einen Request zu starten. Erreichbarkeit darf dann nicht einfach
      // angenommen werden — echter Probe-Call statt Blindvertrauen.
      await probeServerConnection()
      guard isServerReachable else { return }
      // Bereits per `probeServerConnection()` autorisiert — kein zweiter `/authorize`-Call nötig,
      // aber Bibliotheksliste im Hintergrund trotzdem wie im Normalpfad nachziehen.
      scheduleDeferredLibrariesFetchFromServer()
      return
    }

    isServerReachable = true
    // `/authorize` deferred: User-Type (admin/root), Media-Progress, Bookmarks.
    // Nicht blockierend für Home — läuft parallel zum Libraries-Fetch.
    deferredBootstrapAuthorizeTask?.cancel()
    deferredBootstrapAuthorizeTask = Task(priority: .utility) { @MainActor [weak self] in
      guard let self, let c = self.client else { return }
      let epoch = self.accountSessionEpoch
      self.authorizeApplyGeneration &+= 1
      let authorizeGeneration = self.authorizeApplyGeneration
      do {
        let auth = try await c.authorize()
        guard !Task.isCancelled,
          !self.bootstrapSupersededByOffline,
          !self.offlineHomeUIActive,
          self.accountSessionEpoch == epoch,
          self.authorizeApplyGeneration == authorizeGeneration
        else { return }
        self.applyAuthorizeSession(auth)
      } catch {
        if !AbstandErrorFilter.isBenignCancellation(error) {
          AppLog.bootstrap.warning("Deferred authorize failed: \(error.localizedDescription, privacy: .public)")
        }
      }
    }
    scheduleDeferredLibrariesFetchFromServer()
  }

  func isAuthHTTPStatus(_ error: Error?) -> Bool {
    guard let error else { return false }
    // 401 kommt zentral als `.unauthorized` (throwForStatus) — nicht als `.httpStatus`.
    if case ABSAPIError.unauthorized = error { return true }
    guard case ABSAPIError.httpStatus(let code, _) = error else { return false }
    return code == 401 || code == 403
  }

  private func hasCachedContinueInLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext() else { return false }
    var progressDescriptor = FetchDescriptor<LocalProgress>()
    progressDescriptor.fetchLimit = 1
    if !((try? context.fetch(progressDescriptor)) ?? []).isEmpty { return true }
    guard let libId = selectedBooksLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines),
      !libId.isEmpty
    else { return false }
    if let cached = LocalLibraryQueries.homeShelves(context: context, libraryId: libId) {
      return cached.contains { isHomeContinueCategory($0.category) && ($0.hasBooks || $0.hasPodcastEpisodes) }
    }
    return false
  }

  /// Gewählte Podcast-Bibliothek oder gespeicherter Stub (Kaltstart vor Katalog-Restore).
  func resolvedPodcastLibraryId() -> String? {
    if let id = selectedPodcastLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
      return id
    }
    let stored =
      UserDefaults.standard.string(forKey: Keys.podcastsLibrary)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if stored.isEmpty || stored == Keys.librarySelectionNone { return nil }
    return stored
  }

  private func hasOpenProgressExpectingContinue() -> Bool {
    progressByItemId.values.contains {
      !$0.isFinished && $0.currentTime > Self.continueListeningMinPositionSeconds
    }
  }

  private func continueShelfHasVisibleItems() -> Bool {
    guard let idx = preferredHomeContinueShelfIndex() else { return false }
    let shelf = startShelves[idx]
    return !shelf.books.isEmpty || !shelf.podcastEpisodes.isEmpty
  }

  /// Entscheidet, ob nach fehlgeschlagenem Token-Continue ein `/authorize` nötig ist.
  private func needsAuthorizeFallbackForContinue(
    _ result: ContinueRefreshAttemptResult,
    attemptedOnline: Bool
  ) -> Bool {
    if isAuthHTTPStatus(result.error) { return true }
    guard attemptedOnline else { return false }
    if !result.appliedOnline {
      if hasCachedContinueInLocalStore() || hasCachedBootstrapContent { return false }
      return true
    }
    repairContinueListeningShelfFromLocalProgressOnly()
    syncContinueListeningShelvesWithProgress()
    if hasOpenProgressExpectingContinue(), !continueShelfHasVisibleItems() {
      return true
    }
    return false
  }

  /// Bibliotheksliste nach Lazy-Bootstrap — nicht blockierend für Home/Overlay.
  private func scheduleDeferredLibrariesFetchFromServer() {
    deferredLibrariesFetchTask?.cancel()
    deferredLibrariesFetchTask = Task(priority: .utility) { @MainActor [weak self] in
      await self?.refreshLibrariesFromServerInBackground()
    }
  }

  private func refreshLibrariesFromServerInBackground() async {
    guard !bootstrapSupersededByOffline, !offlineHomeUIActive else { return }
    guard mayUseServerNetwork, isNetworkReachable else { return }
    let epoch = accountSessionEpoch
    restoreServerClientIfNeeded()
    guard let c = client else { return }
    do {
      let list = try await c.libraries()
      guard !Task.isCancelled,
        !bootstrapSupersededByOffline,
        !offlineHomeUIActive,
        accountSessionEpoch == epoch
      else { return }
      applyLibrariesFromServer(list)
      let defaultLibId = UserDefaults.standard.string(forKey: Keys.userDefaultLibraryId)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      await resolveLibrariesAfterServerFetch(
        userDefaultLibraryId: (defaultLibId?.isEmpty == false) ? defaultLibId : nil
      )
    } catch {
      AppLog.bootstrap.warning(
        "Deferred libraries fetch failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  var hasCachedBootstrapContent: Bool {
    if !startShelves.isEmpty || !books.isEmpty || !podcastEpisodes.isEmpty { return true }
    return hasCachedLaunchArtifactsFlag()
  }

  func cachedLaunchArtifactsDefaultsKey() -> String {
    if let key = activeAccountKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
      return "\(Keys.hasCachedLaunchArtifacts).\(key)"
    }
    return Keys.hasCachedLaunchArtifacts
  }

  /// Persistiertes Kaltstart-Signal statt SwiftData-Fetch: `hasCachedBootstrapContent` steckt in der
  /// `.task(id:)`-Interpolation von `StartDashboardView` und wird im Bootstrap ausgewertet, bevor der
  /// LocalStore-Restore durch ist. Ein Fetch an dieser Stelle ist teuer und macht den Pfad timing-abhängig
  /// (mal `force: true` mit Overlay, mal local-first).
  private func hasCachedLaunchArtifactsFlag() -> Bool {
    guard cacheAccountURL() != nil else { return false }
    let key = cachedLaunchArtifactsDefaultsKey()
    if let stored = UserDefaults.standard.object(forKey: key) as? Bool { return stored }
    // Erster Start nach dem Update: einmalig aus dem LocalStore ableiten und merken.
    let available = hasCachedLaunchArtifactsInLocalStore()
    UserDefaults.standard.set(available, forKey: key)
    return available
  }

  /// Flag nachziehen — sowohl nach Persists als auch nach dem Restore, der den echten Zustand kennt.
  /// Schreibt nur bei echter Änderung — der Wiedergabe-Tick ruft das alle paar Sekunden mit `true` auf.
  func setHasCachedLaunchArtifacts(_ available: Bool) {
    guard cacheAccountURL() != nil else { return }
    let key = cachedLaunchArtifactsDefaultsKey()
    if UserDefaults.standard.object(forKey: key) as? Bool == available { return }
    UserDefaults.standard.set(available, forKey: key)
  }

  /// LocalStore-Artefakte für schnellen Kaltstart (auch wenn Regale im Speicher noch leer sind).
  private func hasCachedLaunchArtifactsInLocalStore() -> Bool {
    guard cacheAccountURL() != nil else { return false }
    if hasCachedContinueInLocalStore() { return true }
    guard let context = currentLocalLibraryMainContext() else { return false }
    var descriptor = FetchDescriptor<LocalProgress>()
    descriptor.fetchLimit = 1
    return ((try? context.fetch(descriptor)) ?? []).isEmpty == false
  }

  /// Bootstrap direkt nach init — `.task` auf der Root-View kommt oft erst Sekunden später.
  func scheduleBootstrapFromStoredCredentials() {
    storedCredentialsBootstrapTask?.cancel()
    storedCredentialsBootstrapTask = Task(priority: .userInitiated) { @MainActor [weak self] in
      await self?.bootstrapFromStoredCredentials()
    }
  }

  /// Katalog-Caches aus LocalStore — gestaffelt nach Bootstrap, nicht beim Tab-Wechsel.
  func scheduleDeferredCatalogLocalRestoreAfterBootstrap() {
    guard !deferredBooksCatalogLocalRestoreScheduled else { return }
    deferredBooksCatalogLocalRestoreScheduled = true
    deferredCatalogLocalRestoreTask?.cancel()
    deferredCatalogLocalRestoreTask = Task(priority: .utility) { @MainActor [weak self] in
      // Ein Yield statt fixem Sleep — Home-Frame hat Vorrang, LocalStore-Restore folgt sofort danach.
      await Task.yield()
      try? await Task.sleep(nanoseconds: 500_000_000)
      await Task.yield()
      guard let self, !Task.isCancelled, !self.offlineHomeUIActive, !self.bootstrapSupersededByOffline else { return }
      if self.books.isEmpty {
        await self.restoreBooksCatalogPagesFromLocalStoreAsync()
      }
      await Task.yield()
      guard !Task.isCancelled else { return }
      if !self.deferredBrowseListsLocalRestoreScheduled {
        self.deferredBrowseListsLocalRestoreScheduled = true
        self.restoreAllBrowseListsFromLocalStore()
      }
      await Task.yield()
      guard !Task.isCancelled else { return }
      if self.podcastEpisodes.isEmpty, self.podcastShows.isEmpty {
        self.restorePodcastCatalogFromLocalStore()
      }
      await Task.yield()
      guard !Task.isCancelled else { return }
      guard let account = self.cacheAccountURL() else { return }
      // Ganz am Ende der Idle-Kette, außerhalb des MainActor-Takts: alte/verwaiste Cover
      // (nach Revision-Wechsel) begrenzen, ohne den Start zu belasten.
      Task.detached(priority: .background) {
        CoverImageCache.pruneStaleEntries(account: account)
      }
    }
  }

  /// Tab-Views nach kurzer Idle-Phase vorbauen — Wechsel ohne Erst-Mount-Ruckler.
  private func scheduleSecondaryTabPrewarm() {
    Task { @MainActor [weak self] in
      await Task.yield()
      try? await Task.sleep(nanoseconds: 500_000_000)
      self?.shouldPrewarmSecondaryTabs = true
    }
  }

  /// Bibliotheks-Kataloge nach Bootstrap — niedrige Priorität, Home bleibt bedienbar.
  private func scheduleDeferredCatalogReloadAfterBootstrap() {
    bootstrapCatalogReloadTask?.cancel()
    bootstrapCatalogReloadTask = Task(priority: .utility) { @MainActor [weak self] in
      // Statt eines geschätzten Fix-Delays: auf den LocalStore-Restore warten (der eigentliche
      // Vorlauf, den wir abpuffern wollen) und danach nur noch eine kurze Sicherheitsspanne.
      await self?.deferredCatalogLocalRestoreTask?.value
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      await Task.yield()
      guard let self, !Task.isCancelled, !self.offlineHomeUIActive, !self.bootstrapSupersededByOffline else { return }
      // Bücher- und Podcast-Katalog sind unabhängig — parallel laden.
      // `preserveOtherCachedPages`: stiller Hintergrund-Refresh mit unverändertem Sort/Filter —
      // Folgeseiten im LocalStore nicht wegen der frischen Seite 0 wegwerfen.
      async let books: Void = self.reloadLibrary(reset: true, preserveOtherCachedPages: true)
      async let podcasts: Void = self.reloadPodcastLibrary(reset: true)
      _ = await (books, podcasts)
    }
  }

  /// App-Start / Auto-Offline: nur LocalStore und Downloads, kein Netzwerk.
  private func bootstrapLocalSessionOnly() async {
    ensureLocalProgressLoaded()
    await loadStartDashboard()
    // Offline-Kaltstart: Resume aus dem letzten lokalen Fortschritt — ohne diesen Aufruf bleibt der
    // Floating Player leer, obwohl der Titel heruntergeladen ist (`restoreLastPlayedOnLaunch` hängt
    // sonst allein am Online-Pfad `finishLaunchPresentationAfterBootstrap`).
    await restoreLastPlayedOnLaunch()
    isRestoringLaunchPlayback = false
    player.setMiniPlayerPlaceholder(false)
    floatingChrome.syncChrome()
  }

  /// Vor Offline-Modus: aktuelle Position lokal + Play-Session an den Server, dann Netzwerk trennen.
  func prepareForOfflineHomeMode() async {
    recordActivePlaybackProgressLocally(markPendingServerSync: true)
    // Synchron persistieren — sonst kann ein schneller App-Kill den async Write verlieren.
    await persistProgressToLocalStoreNow()

    // Offline-UI ist hier bereits aktiv → `mayUseServerNetwork` ist false. Client/apiClient
    // leben noch bis zum Suspend am Ende — letzte Session/PATCH trotzdem absetzen.
    // Von selbst umgeschaltet: der Server antwortet gerade nicht, nicht auf ihn warten.
    let isAutomatic = offlineHomeModeAuto && !offlineHomeMode
    if !isAutomatic, isNetworkReachable, client != nil {
      await player.flushPendingPlaySessionSync()
      guard offlineHomeUIActive else { return }
      if player.isRemotePlaySessionActive, let c = client, let book = player.activeBook {
        let dur = player.totalDuration
        if dur > 0 {
          let pos = player.globalPosition
          let prog = min(1, max(0, pos / dur))
          try? await c.patchProgress(
            libraryItemId: book.id,
            episodeId: player.activePlaybackEpisodeId,
            patch: ABSProgressPatch(
              currentTime: pos, duration: dur, progress: prog, isFinished: nil
            )
          )
          if let key = activePlaybackProgressLookupKey() {
            pendingLocalProgressSyncKeys.remove(key)
          }
        }
      }
    }

    // Was die Session nicht mehr absetzen konnte (kein Netz / Fehler) → Offline-Hörzeit parken,
    // bevor tearDown/suspend `pendingListenSeconds` verwerfen.
    logPendingPlayerListening()

    guard offlineHomeUIActive else { return }
    await adaptActivePlaybackForOfflineHomeMode(keepsStream: isAutomatic)
    guard offlineHomeUIActive else { return }
    isServerReachable = false
    // Automatik: Die Verbindung kann gleich zurück sein, der Player behält seine Sitzung.
    if !isAutomatic { player.suspendServerNetworkingForOfflineMode() }
    // Instanz für die Offline-Wiedergabe aufheben — sonst entstünde ein zweiter Client mit demselben
    // rotierenden Refresh-Token (zwei Single-Flights → der zweite Refresh fliegt mit 401 raus).
    if let c = client { rememberSessionClient(c) }
    client = nil
  }

  /// Bei lokalem Download auf Dateien umschalten; Stream-Wiedergabe ohne Download beenden, außer bei
  /// `keepsStream` (Automatik): Gepuffertes darf zu Ende laufen, und oft ist der Server gleich wieder da.
  private func adaptActivePlaybackForOfflineHomeMode(keepsStream: Bool) async {
    guard player.activeBook != nil else { return }
    if keepsStream, player.isCasting { return }
    if player.isUsingLocalTrackFiles { return }

    let position = player.globalPosition
    let wasPlaying = player.isPlaying
    // Position nochmals lokal — tearDown setzt globalPosition auf 0.
    recordActivePlaybackProgressLocally(markPendingServerSync: true)

    if let episode = podcastEpisodeForActivePlayback() {
      let storageKey = podcastEpisodeOfflineStorageId(episode)
      if localDownloadRoot(for: storageKey) != nil {
        player.tearDownPlayer()
        await playPodcastEpisode(episode, autoPlay: wasPlaying, resumeAtOverride: position)
        floatingChrome.syncChrome()
        return
      }
    } else if let book = player.activeBook, resolvedLocalDownloadForPlayback(book: book) != nil {
      player.tearDownPlayer()
      await play(book: book, resumeAtOverride: position, autoPlay: wasPlaying)
      floatingChrome.syncChrome()
      return
    }

    if keepsStream { return }
    await dismissPlayer(idlePlaceholder: false)
    floatingChrome.syncChrome()
  }

  func restoreServerClientIfNeeded() {
    guard client == nil else { return }
    client = sessionClientForCurrentCredentials()
  }

  /// Client nur für lokale Wiedergabe (kein Authorize); entsteht nach `suspendServerClientForOfflineHome`.
  /// Je Session genau eine Instanz (gecacht), damit es für das rotierende Refresh-Token nur einen
  /// Single-Flight gibt.
  func clientForOfflineLocalPlayback() -> ABSAPIClient? {
    if let c = client { return c }
    return sessionClientForCurrentCredentials()
  }

  /// Identität der Zugangsdaten, für die ein gecachter Client gilt.
  private struct SessionClientKey: Equatable {
    let server: String
    let token: String
    let refreshToken: String
  }

  /// Zuletzt gebauter bzw. beim Offline-Wechsel abgelegter Client dieser Session.
  private static var cachedSessionClient: (key: SessionClientKey, client: ABSAPIClient)?

  private func currentSessionClientKey() -> SessionClientKey? {
    guard let url = ABSAPIClient.normalizeServerURL(serverURL), !token.isEmpty else { return nil }
    return SessionClientKey(server: url.absoluteString, token: token, refreshToken: refreshToken)
  }

  /// Gecachten Client wiederverwenden, solange Server und Tokens gleich sind; sonst neu bauen.
  private func sessionClientForCurrentCredentials() -> ABSAPIClient? {
    guard let key = currentSessionClientKey(), let url = ABSAPIClient.normalizeServerURL(serverURL) else {
      return nil
    }
    if let cached = Self.cachedSessionClient, cached.key == key { return cached.client }
    let c = ABSAPIClient(baseURL: url, token: token, refreshToken: refreshToken)
    Self.cachedSessionClient = (key, c)
    return c
  }

  /// Bestehenden Client für die aktuellen Zugangsdaten merken (z. B. vor `client = nil`).
  private func rememberSessionClient(_ c: ABSAPIClient) {
    guard let key = currentSessionClientKey() else { return }
    Self.cachedSessionClient = (key, c)
  }

  func login(server: String, method: AbstandSignInMethod) async {
    errorMessage = nil
    guard let url = ABSAPIClient.normalizeServerURL(server) else {
      errorMessage = String(localized: "Please enter a valid server URL.")
      return
    }
    AbstandCertificateStore.resetDeclined()
    // OpenID: erst die Browser-Anmeldung, danach der Verbindungsaufbau — dessen Hinweis läge sonst
    // über dem Anmeldefenster.
    var signedIn: ABSLoginResponse?
    if case .openID = method {
      do {
        signedIn = try await method.signIn(server: url)
      } catch {
        publishErrorUnlessBenignCancellation(error)
        return
      }
    }
    if isLoggedIn {
      syncStoredAccountFromSession()
    }
    defer { refreshDownloadedShelfFromManifests() }
    bootstrapSupersededByOffline = false
    isAppBootstrapInProgress = true
    defer {
      if !bootstrapSupersededByOffline {
        isAppBootstrapInProgress = false
        flushTabVisibilityAfterBootstrap()
      }
      bootstrapSupersededByOffline = false
    }
    offlineHomeModeAuto = false
    var serverSessionEstablished = false
    do {
      let res: ABSLoginResponse
      if let signedIn { res = signedIn } else { res = try await method.signIn(server: url) }
      if bootstrapSupersededByOffline || offlineHomeUIActive { return }
      // Ohne Token keine Session — lieber sauberer Login-Fehler als leerer Bearer.
      guard !res.user.effectiveBearerToken.isEmpty else { throw ABSAPIError.unauthorized(String(localized: "Server returned no session token.")) }
      // Neues JWT-Auth: Access-Token als Bearer + Refresh-Token; alte Server liefern nur `token`.
      token = res.user.effectiveBearerToken
      refreshToken = res.user.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      UserDefaults.standard.set(refreshToken, forKey: Keys.refreshToken)
      serverURL = server.trimmingCharacters(in: .whitespacesAndNewlines)
      UserDefaults.standard.set(serverURL, forKey: Keys.server)
      UserDefaults.standard.set(token, forKey: Keys.token)
      let c = ABSAPIClient(baseURL: url, token: token, refreshToken: refreshToken)
      client = c
      serverSessionEstablished = true
      applyAuthorizeSession(res)
      syncStoredAccountFromSession()
      loadDownloadedItemIdsForActiveAccount()
      isServerReachable = true
      applyLibrariesFromServer(try await c.libraries())
      if bootstrapSupersededByOffline || offlineHomeUIActive { return }
      await resolveLibrariesAfterServerFetch(userDefaultLibraryId: res.userDefaultLibraryId)
      if bootstrapSupersededByOffline || offlineHomeUIActive { return }
      mainTab = .start
      await finishLaunchPresentationAfterBootstrap()
    } catch {
      if bootstrapSupersededByOffline || offlineHomeUIActive { return }
      isRestoringLaunchPlayback = false
      player.setMiniPlayerPlaceholder(false)
      publishErrorUnlessBenignCancellation(error)
      if serverSessionEstablished {
        isServerReachable = true
        mainTab = .start
        await finishLaunchPresentationAfterBootstrap()
        return
      }
      isServerReachable = false
    }
  }

  // MARK: - Abgelaufene Session

  /// Nach einem 401: einmal prüfen, ob die Session wirklich tot ist, und dann die Anmeldung anbieten.
  func handleSessionUnauthorized() {
    guard isLoggedIn, !isSessionExpired, sessionProbeTask == nil, !offlineHomeUIActive, let c = client
    else { return }
    let epoch = accountSessionEpoch
    sessionProbeTask = Task { @MainActor [weak self] in
      let result = await c.probeSession()
      // Abgebrochen = Account gewechselt oder inzwischen neu angemeldet.
      guard let self, !Task.isCancelled else { return }
      self.sessionProbeTask = nil
      let message = self.deferredUnauthorizedMessage
      self.deferredUnauthorizedMessage = nil
      guard self.accountSessionEpoch == epoch, self.client === c else { return }
      if result == .rejected {
        self.isSessionExpired = true
        self.sessionReauthRequested = true
      } else if let message {
        self.errorMessage = message
      }
    }
  }

  /// Vorbelegung für das Anmelde-Sheet; nach Kaltstart ist `sessionUsername` noch leer.
  var reauthUsername: String {
    let live = sessionUsername.trimmingCharacters(in: .whitespacesAndNewlines)
    if !live.isEmpty { return live }
    return storedAccounts.first(where: { $0.accountKey == activeAccountKey })?.username ?? ""
  }

  /// User-ID, zu der die neue Anmeldung passen muss; nach Kaltstart ohne Server nur im gespeicherten Account.
  private var reauthUserId: String {
    let live = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !live.isEmpty { return live }
    let stored = storedAccounts.first(where: { $0.accountKey == activeAccountKey })?.userId ?? ""
    return stored.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Fehlertext für die Anmelde-Sheets; leer = vom Nutzer abgebrochen.
  private func signInErrorText(_ error: Error) -> String {
    if AbstandErrorFilter.isBenignCancellation(error) { return "" }
    if case ABSAPIError.httpStatus(401, _) = error { return String(localized: "Wrong username or password.") }
    return error.localizedDescription
  }

  func resetSessionExpiry() {
    sessionProbeTask?.cancel()
    sessionProbeTask = nil
    deferredUnauthorizedMessage = nil
    if isSessionExpired { isSessionExpired = false }
    if sessionReauthRequested { sessionReauthRequested = false }
  }

  /// Aktiven Account erneut anmelden, ohne Session-Zustand, Downloads oder Wiedergabe abzuräumen.
  /// - Returns: `nil` bei Erfolg, sonst Fehlertext für das Sheet (leer = abgebrochen).
  func reauthenticate(method: AbstandSignInMethod) async -> String? {
    guard let url = ABSAPIClient.normalizeServerURL(serverURL) else {
      return String(localized: "Please enter a valid server URL.")
    }
    AbstandCertificateStore.resetDeclined()
    let epoch = accountSessionEpoch
    let expectedUserId = reauthUserId
    let res: ABSLoginResponse
    do {
      let active = await ServerAddressRouter.shared.ensureEvaluated(url)
      res = try await method.signIn(server: active)
    } catch {
      return signInErrorText(error)
    }
    let newToken = res.user.effectiveBearerToken
    guard !newToken.isEmpty else { return String(localized: "Server returned no session token.") }
    let newRefresh = res.user.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // Anderer User: dessen Fortschritt darf nicht in diesen Account laufen — neue Server-Session verwerfen.
    // Account währenddessen gewechselt: still abbrechen, das Sheet gehört schon zum alten Account.
    let accountChanged = accountSessionEpoch != epoch
    guard !accountChanged, expectedUserId.isEmpty || res.user.id == expectedUserId else {
      if !newRefresh.isEmpty { await ABSAPIClient.logout(server: url, refreshToken: newRefresh) }
      return accountChanged ? "" : String(localized: "This is a different account. Use “Add account” in Settings instead.")
    }

    let oldToken = token
    token = newToken
    refreshToken = newRefresh
    UserDefaults.standard.set(newToken, forKey: Keys.token)
    UserDefaults.standard.set(newRefresh, forKey: Keys.refreshToken)
    // Bestehende Instanz weiterverwenden: Player und Downloads halten sie.
    let c = client ?? ABSAPIClient(baseURL: url, token: newToken, refreshToken: newRefresh)
    await c.replaceSession(accessToken: newToken, refreshToken: newRefresh)
    if !offlineHomeUIActive { client = c }
    rememberSessionClient(c)
    await player.replaceSession(accessToken: newToken, refreshToken: newRefresh, replacing: oldToken)
    applyAuthorizeSession(res)
    errorMessage = nil
    guard !offlineHomeUIActive else { return nil }
    isServerReachable = true
    resumeUnfinishedDownloads(ignoringCooldown: true)
    coverImageCacheRevision &+= 1
    // Im Hintergrund nachladen, damit das Sheet sofort schließt.
    Task { @MainActor in
      guard self.accountSessionEpoch == epoch else { return }
      async let settings: Bool = self.reloadSettingsTab(reloadCatalogs: true)
      async let home = self.loadStartDashboard(skipAuthorizeRefresh: true, force: true)
      _ = await (settings, home)
    }
    return nil
  }

  /// Entfernt den aktiven Account und wechselt zum nächsten gespeicherten — oder zeigt Login.
  func logout() {
    guard let key = activeAccountKey ?? resolvedStoredAccountKey() else {
      clearInMemorySessionState(clearCredentials: true)
      return
    }
    removeStoredAccount(accountKey: key)
  }

  /// Account aus der Liste entfernen; bei aktivem Account wie `logout()` zum nächsten wechseln.
  func removeStoredAccount(accountKey: String) {
    let key = accountKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { return }
    let removingActive = key == activeAccountKey
    // Serverseitige Session beenden, damit das Refresh-Token nicht 30 Tage gültig bleibt (best effort).
    if let removed = storedAccounts.first(where: { $0.accountKey == key }),
      let refresh = removed.refreshToken, !refresh.isEmpty,
      let url = ABSAPIClient.normalizeServerURL(removed.serverURL)
    {
      Task.detached(priority: .utility) { await ABSAPIClient.logout(server: url, refreshToken: refresh) }
    }
    storedAccounts.removeAll { $0.accountKey == key }
    persistStoredAccounts()
    discardUnfinishedDownloads(accountKey: key)
    UpNextStore.removeStoredList(accountKey: key)
    guard removingActive else { return }
    if let next = storedAccounts.first {
      // Den entfernten Account beim Wechsel nicht wieder aus der laufenden Session einsortieren.
      Task { await switchToAccount(next.accountKey, savingCurrentSession: false) }
      return
    }
    activeAccountKey = nil
    ABSStoredAccountsPersistence.saveActiveAccountKey(nil)
    clearInMemorySessionState(clearCredentials: true)
  }

  func isActiveStoredAccount(_ account: ABSStoredAccount) -> Bool {
    account.accountKey == activeAccountKey
  }

  /// - Parameter savingCurrentSession: `false` beim Entfernen des aktiven Accounts — sonst legt
  ///   `syncStoredAccountFromSession()` den gerade entfernten Account mit seinen (abgemeldeten)
  ///   Tokens wieder in der Liste an.
  func switchToAccount(_ accountKey: String, savingCurrentSession: Bool = true) async {
    guard !isSwitchingAccount else { return }
    guard accountKey != activeAccountKey,
      let account = storedAccounts.first(where: { $0.accountKey == accountKey })
    else { return }
    isSwitchingAccount = true
    defer { isSwitchingAccount = false }
    // Epoch sofort erhöhen: späte Antworten des alten Accounts dürfen während des Bootstraps des
    // neuen die Epoch-Guards nicht mehr passieren. Der zweite Bump am Ende baut die Views neu auf.
    accountSessionEpoch &+= 1
    if savingCurrentSession {
      syncStoredAccountFromSession()
    }
    // Letzte Position des laufenden Titels noch im alten Account sichern (Store + Pending-Sync-Keys
    // sind je Account persistiert) — der Abriss des Players synct Hörzeit und schließt die Session.
    if player.activeBook != nil {
      recordActivePlaybackProgressLocally(markPendingServerSync: true)
    }
    persistDownloads(skipRefresh: true)
    CoverImageCache.evictMemory()
    coverImageCacheRevision &+= 1
    clearInMemorySessionState(clearCredentials: false)
    serverURL = account.serverURL
    token = account.token
    refreshToken = account.refreshToken ?? ""
    UserDefaults.standard.set(serverURL, forKey: Keys.server)
    UserDefaults.standard.set(token, forKey: Keys.token)
    UserDefaults.standard.set(refreshToken, forKey: Keys.refreshToken)
    activeAccountKey = accountKey
    ABSStoredAccountsPersistence.saveActiveAccountKey(accountKey)
    // Vor Authorize: UserId setzen, damit LocalStore und Home sofort zum richtigen Account zeigen.
    let switchedUserId = account.userId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !switchedUserId.isEmpty {
      sessionUserId = switchedUserId
      UserDefaults.standard.set(switchedUserId, forKey: Keys.sessionUserId)
    }
    sessionUsername = account.username
    sessionUserType = account.userType ?? "user"
    applyLibraryPreferencesFromStoredAccount(account)
    loadDownloadedItemIdsForActiveAccount()
    // Discard-/Finished-Keys des neuen Accounts laden, bevor Home-Restore Progress merged.
    loadLocalFinishedProgressKeys()
    loadDiscardedProgressKeys()
    loadPendingLocalProgressSyncKeys()
    if let cacheRoot = cacheAccountURL() {
      EbookLocalStore.updateActiveSession(account: cacheRoot, userId: switchedUserId.isEmpty ? nil : switchedUserId)
      PlayerTranscriptCacheStore.updateActiveAccount(cacheRoot)
    }
    restoreHomeLaunchStateFromLocalStore(libraryIdOverride: account.booksLibraryId)
    isAppBootstrapInProgress = true
    storedCredentialsBootstrapTask?.cancel()
    storedCredentialsBootstrapTask = nil
    suppressDeferredWorkAfterBootstrap = true
    defer { suppressDeferredWorkAfterBootstrap = false }
    await bootstrapFromStoredCredentials()
    accountSessionEpoch &+= 1
    await reloadAllViewsAfterAccountSwitch()
  }

  static func bootstrapStoredAccountsState() -> (accounts: [ABSStoredAccount], activeKey: String?) {
    var accounts = ABSStoredAccountsPersistence.loadAccounts()
    if accounts.isEmpty {
      accounts = migrateLegacySingleAccountIntoStore()
    }
    var activeKey = ABSStoredAccountsPersistence.loadActiveAccountKey()
    if activeKey == nil, let first = accounts.first {
      activeKey = first.accountKey
      ABSStoredAccountsPersistence.saveActiveAccountKey(activeKey)
    }
    if let currentKey = activeKey, !accounts.contains(where: { $0.accountKey == currentKey }),
      let fallback = accounts.first
    {
      activeKey = fallback.accountKey
      ABSStoredAccountsPersistence.saveActiveAccountKey(activeKey)
    }
    return (accounts, activeKey)
  }

  private static func migrateLegacySingleAccountIntoStore() -> [ABSStoredAccount] {
    let server = UserDefaults.standard.string(forKey: Keys.server)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let token = UserDefaults.standard.string(forKey: Keys.token)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let userId = UserDefaults.standard.string(forKey: Keys.sessionUserId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard ABSAPIClient.normalizeServerURL(server) != nil, !token.isEmpty, !userId.isEmpty else { return [] }
    let account = ABSStoredAccount(
      accountKey: ABSStoredAccount.makeKey(serverURL: server, userId: userId),
      serverURL: server,
      token: token,
      userId: userId,
      username: "",
      userType: nil,
      booksLibraryId: UserDefaults.standard.string(forKey: Keys.booksLibrary),
      podcastsLibraryId: UserDefaults.standard.string(forKey: Keys.podcastsLibrary),
      ebooksLibraryId: UserDefaults.standard.string(forKey: Keys.booksLibrary),
      lastUsedAt: Date()
    )
    ABSStoredAccountsPersistence.saveAccounts([account])
    ABSStoredAccountsPersistence.saveActiveAccountKey(account.accountKey)
    return [account]
  }

  /// Vom Client erneuerte Tokens übernehmen (nur wenn sie zur aktiven Session gehören — nach einem
  /// Account-Wechsel kann noch ein Refresh des alten Clients eintreffen; der landet dann im
  /// gespeicherten Account, dem er gehört).
  func adoptRefreshedSessionTokens(
    serverURL refreshedServer: String,
    accessToken: String,
    refreshToken newRefresh: String,
    previousRefreshToken: String
  ) {
    let previous = previousRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !accessToken.isEmpty, !previous.isEmpty else { return }
    let activeServerMatches =
      ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString
      .caseInsensitiveCompare(refreshedServer) == .orderedSame
    // Gleicher Server reicht nicht: nach einem Wechsel A→B auf demselben Server kann ein alter Client
    // von A noch erneuern — dessen Tokens dürfen B nicht überschreiben. Nur die eigene Session übernehmen.
    let current = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
    // Legacy-Session ohne Refresh-Token erneuert nie selbst — fremde Rotation ebenfalls ignorieren.
    guard activeServerMatches, !current.isEmpty, current == previous else {
      adoptRefreshedTokensForStoredAccount(
        serverURL: refreshedServer, accessToken: accessToken, refreshToken: newRefresh, previousRefreshToken: previous)
      return
    }
    let oldKey = currentSessionClientKey()
    token = accessToken
    UserDefaults.standard.set(accessToken, forKey: Keys.token)
    if !newRefresh.isEmpty {
      refreshToken = newRefresh
      UserDefaults.standard.set(newRefresh, forKey: Keys.refreshToken)
    }
    syncStoredAccountFromSession(markActive: false)
    // Alle lebenden Clients angleichen (App-Client + ggf. eigene Player-Instanz aus dem Offline-Pfad) —
    // sonst erneuert der andere Client später mit dem bereits rotierten Refresh-Token und fliegt raus.
    // Compare-and-Swap: eine verspätete Notification darf einen neueren Stand nicht zurückrollen.
    var clientsToAdopt: [ABSAPIClient] = []
    if let c = client { clientsToAdopt.append(c) }
    if let cached = Self.cachedSessionClient {
      if !clientsToAdopt.contains(where: { $0 === cached.client }) { clientsToAdopt.append(cached.client) }
      // Gecachter Client gehört zu dieser Session → unter den neuen Zugangsdaten weiterführen.
      if cached.key == oldKey, let newKey = currentSessionClientKey() {
        Self.cachedSessionClient = (newKey, cached.client)
      }
    }
    for c in clientsToAdopt {
      let rotated = newRefresh
      Task {
        await c.adoptRotatedTokens(accessToken: accessToken, refreshToken: rotated, previousRefreshToken: previous)
      }
    }
    player.adoptRefreshedTokens(accessToken: accessToken, refreshToken: newRefresh, previousRefreshToken: previous)
    // Cover-/Asset-Requests lesen `token` direkt — Views neu binden.
    objectWillChange.send()
  }

  /// Rotation eines nicht (mehr) aktiven Accounts: in dessen gespeicherten Eintrag schreiben — sonst
  /// bleibt dort das serverseitig schon invalidierte Refresh-Token und der Wechsel zurück erzwingt Re-Login.
  private func adoptRefreshedTokensForStoredAccount(
    serverURL refreshedServer: String,
    accessToken: String,
    refreshToken newRefresh: String,
    previousRefreshToken previous: String
  ) {
    guard
      let idx = storedAccounts.firstIndex(where: { account in
        account.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) == previous
          && ABSAPIClient.normalizeServerURL(account.serverURL)?.absoluteString
            .caseInsensitiveCompare(refreshedServer) == .orderedSame
      })
    else { return }
    storedAccounts[idx].token = accessToken
    if !newRefresh.isEmpty { storedAccounts[idx].refreshToken = newRefresh }
    persistStoredAccounts()
  }

  func syncStoredAccountFromSession() {
    syncStoredAccountFromSession(markActive: true)
  }

  func syncStoredAccountFromSession(markActive: Bool) {
    guard ABSAPIClient.normalizeServerURL(serverURL) != nil, !token.isEmpty else { return }
    let userId = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !userId.isEmpty else { return }
    let key = ABSStoredAccount.makeKey(serverURL: serverURL, userId: userId)
    let booksLib = UserDefaults.standard.string(forKey: Keys.booksLibrary)
    let podcastsLib = UserDefaults.standard.string(forKey: Keys.podcastsLibrary)
    let primaryEbooksLib = UserDefaults.standard.string(forKey: Keys.ebooksLibrary)
    let activeEbooks = activeEbooksLibraryIds
    let activeBooks = activeBooksLibraryIds
    let activePods = activePodcastLibraryIds
    if let idx = storedAccounts.firstIndex(where: { $0.accountKey == key }) {
      storedAccounts[idx].token = token
      storedAccounts[idx].refreshToken = refreshToken.isEmpty ? nil : refreshToken
      storedAccounts[idx].serverURL = serverURL
      storedAccounts[idx].userId = userId
      // Name/Typ stehen erst nach `/authorize` fest (Kaltstart, Server unerreichbar) — nicht leeren.
      if !sessionUsername.isEmpty { storedAccounts[idx].username = sessionUsername }
      if !sessionUserType.isEmpty { storedAccounts[idx].userType = sessionUserType }
      storedAccounts[idx].booksLibraryId = booksLib
      storedAccounts[idx].podcastsLibraryId = podcastsLib
      storedAccounts[idx].ebooksLibraryId = booksLib
      storedAccounts[idx].activeBooksLibraryIds = activeBooks
      storedAccounts[idx].activePodcastLibraryIds = activePods
      storedAccounts[idx].primaryEbooksLibraryId = primaryEbooksLib
      storedAccounts[idx].activeEbooksLibraryIds = activeEbooks
    } else if let legacyIdx = activeAccountKey.flatMap({ key in storedAccounts.firstIndex(where: { $0.accountKey == key }) }),
      storedAccounts[legacyIdx].userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      // Migration: userId war beim ersten Speichern noch leer — Eintrag umbenennen.
      storedAccounts[legacyIdx].accountKey = key
      storedAccounts[legacyIdx].token = token
      storedAccounts[legacyIdx].refreshToken = refreshToken.isEmpty ? nil : refreshToken
      storedAccounts[legacyIdx].serverURL = serverURL
      storedAccounts[legacyIdx].userId = userId
      if !sessionUsername.isEmpty { storedAccounts[legacyIdx].username = sessionUsername }
      if !sessionUserType.isEmpty { storedAccounts[legacyIdx].userType = sessionUserType }
      storedAccounts[legacyIdx].booksLibraryId = booksLib
      storedAccounts[legacyIdx].podcastsLibraryId = podcastsLib
      storedAccounts[legacyIdx].ebooksLibraryId = booksLib
      storedAccounts[legacyIdx].activeBooksLibraryIds = activeBooks
      storedAccounts[legacyIdx].activePodcastLibraryIds = activePods
      storedAccounts[legacyIdx].primaryEbooksLibraryId = primaryEbooksLib
      storedAccounts[legacyIdx].activeEbooksLibraryIds = activeEbooks
    } else {
      storedAccounts.append(
        ABSStoredAccount(
          accountKey: key,
          serverURL: serverURL,
          token: token,
          refreshToken: refreshToken.isEmpty ? nil : refreshToken,
          userId: userId,
          username: sessionUsername,
          userType: sessionUserType.isEmpty ? nil : sessionUserType,
          booksLibraryId: booksLib,
          podcastsLibraryId: podcastsLib,
          ebooksLibraryId: booksLib,
          activeBooksLibraryIds: activeBooks,
          activePodcastLibraryIds: activePods,
          primaryEbooksLibraryId: primaryEbooksLib,
          activeEbooksLibraryIds: activeEbooks,
          lastUsedAt: Date()
        ))
    }
    if markActive {
      activeAccountKey = key
      ABSStoredAccountsPersistence.saveActiveAccountKey(key)
    }
    persistStoredAccounts()
  }

  /// Neuen Account speichern, ohne die aktuelle Session zu wechseln.
  /// - Returns: `nil` bei Erfolg, sonst Fehlertext für die Anzeige **im Sheet**. Kein globales
  ///   `errorMessage`: dessen Root-Alert würde über dem offenen „Add account“-Sheet präsentieren, und
  ///   der Kaltstart-Filter verschluckte Netzwerkfehler (Spinner stoppt ohne Hinweis).
  func addStoredAccount(server: String, method: AbstandSignInMethod) async -> String? {
    guard let url = ABSAPIClient.normalizeServerURL(server) else {
      return String(localized: "Please enter a valid server URL.")
    }
    AbstandCertificateStore.resetDeclined()
    syncStoredAccountFromSession()
    let preserveActiveKey = activeAccountKey
    do {
      let res = try await method.signIn(server: url)
      upsertStoredAccountFromUser(
        res.user,
        serverURL: server.trimmingCharacters(in: .whitespacesAndNewlines),
        markActive: false
      )
      activeAccountKey = preserveActiveKey
      ABSStoredAccountsPersistence.saveActiveAccountKey(preserveActiveKey)
      persistStoredAccounts()
      return nil
    } catch {
      return signInErrorText(error)
    }
  }

}
