import Combine
import CryptoKit
import Foundation
import UIKit
import WatchConnectivity
import os

/// iPhone-Seite der Uhr-App: beantwortet Anfragen der Uhr aus dem laufenden `AppModel` und schickt
/// Dateien. Ohne gekoppelte Uhr passiert hier nichts.
@MainActor
final class WatchBridge: NSObject {
  static let shared = WatchBridge()

  private static let maximumTitles = 25
  private nonisolated static let coverPixels: CGFloat = 220
  private static let keptReportIds = 200
  /// So viel bleibt auf der Uhr frei.
  private static let spareBytes: Int64 = 150_000_000
  private static let readyTimeout: TimeInterval = 8
  private static let jumpSeconds = 2.0
  /// Solange die Uhr nicht zuschaut, reicht für wandernde Positionen ein seltener Stand.
  private static let contextRefreshSeconds: TimeInterval = 300

  /// Ein Kopierauftrag bleibt gemerkt, bis alle Dateien an das System übergeben sind.
  private struct PendingCopy: Codable {
    var account: String
    var order: WatchCopyOrder
  }

  private let session: WCSession? = WCSession.isSupported() ? .default : nil
  private var cancellables: Set<AnyCancellable> = []
  private var liveTask: Task<Void, Never>?
  private var lastState: PhoneState?
  private var lastContextAt = Date.distantPast
  private var downloadedTitles: (account: String, ids: Set<String>, titles: [WatchTitle])?

  private var pendingCopies: [PendingCopy] = [] {
    didSet { UserDefaults.standard.set(try? JSONEncoder().encode(pendingCopies), forKey: AppModel.Keys.watchCopies) }
  }
  /// Auf dem iPhone selbst angestoßen (nur in diesem App-Lauf), damit ein Fehlschlag auffällt.
  private var startedDownloads: Set<String> = []
  private var isProcessingCopies = false
  private var processesCopiesAgain = false

  private var model: AppModel { AppModel.shared }
  private var player: PlaybackController { AppModel.shared.player }

  /// Beim App-Start, auch wenn die Uhr die App im Hintergrund weckt.
  func start() {
    guard let session, session.delegate == nil else { return }
    if let data = UserDefaults.standard.data(forKey: AppModel.Keys.watchCopies),
      let stored = try? JSONDecoder().decode([PendingCopy].self, from: data)
    {
      pendingCopies = stored
    }
    session.delegate = self
    session.activate()
    let changes: [AnyPublisher<Void, Never>] = [
      model.$startShelves.map { _ in }.eraseToAnyPublisher(),
      model.$progressByItemId.map { _ in }.eraseToAnyPublisher(),
      model.$activeAccountKey.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      model.$downloadedItemIds.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      player.$activeBook.map(\.?.id).removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      player.$isPlaying.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
    ]
    Publishers.MergeMany(changes)
      .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
      .sink { [weak self] in self?.updateContext() }
      .store(in: &cancellables)
    Publishers.Merge3(
      model.$downloadedItemIds.removeDuplicates().map { _ in },
      model.$activeAccountKey.removeDuplicates().map { _ in },
      model.downloads.$activeItemId.removeDuplicates().map { _ in }
    )
    .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
    .sink { [weak self] in self?.processCopies() }
    .store(in: &cancellables)
  }

  // MARK: - Anfragen

  private func handle(_ request: WatchRequest) async -> PhoneUpdate? {
    let background = UIApplication.shared.beginBackgroundTask(withName: "de.letzgo.abstand.watch")
    defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
    await awaitReady()
    switch request {
    case .hello:
      let state = currentState()
      lastState = state
      followIfVisible()
      processCopies()
      return .state(state)
    case .control(let control):
      perform(control)
      return .state(currentState())
    case .play(let itemId, let episodeId):
      if model.isActivelyPlayingMedia(libraryItemId: itemId, episodeId: episodeId) {
        player.play()
      } else if await !model.playTitle(itemId: itemId, episodeId: episodeId) {
        return .playFailed(key: WatchTitle.key(itemId: itemId, episodeId: episodeId))
      }
      return .state(currentState())
    case .copy(let order):
      guard let account = accountFingerprint else {
        return .copyFailed(key: order.title.key, .unavailable)
      }
      pendingCopies.removeAll { $0.order.title.key == order.title.key }
      pendingCopies.append(PendingCopy(account: account, order: order))
      startedDownloads.remove(order.title.key)
      processCopies()
      return nil
    case .cancelCopy(let key):
      pendingCopies.removeAll { $0.order.title.key == key }
      transfers(for: key).forEach { $0.cancel() }
      return .state(currentState())
    case .cover(let itemId):
      return .cover(itemId: itemId, await cover(for: itemId) ?? Data())
    case .reports(let reports):
      return await apply(reports)
    }
  }

  /// Von der Uhr geweckt: Anmeldung und letzter Titel brauchen einen Moment.
  private func awaitReady() async {
    let deadline = Date().addingTimeInterval(Self.readyTimeout)
    while model.isLoggedIn, model.isRestoringLaunchPlayback || model.isPreparingPlayback, Date() < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
    guard model.isLoggedIn else { return }
    model.restoreServerClientIfNeeded()
    model.ensureLocalProgressLoaded()
  }

  private func perform(_ control: WatchControl) {
    switch control {
    case .toggle: if player.isPlaying { player.pause() } else { player.play() }
    case .pause: player.pause()
    case .back: player.skip(seconds: -Double(player.skipBackwardSeconds))
    case .forward: player.skip(seconds: Double(player.skipForwardSeconds))
    case .nextRate:
      let presets = PlaybackController.playbackRatePresets
      if let next = presets.first(where: { $0 > player.playbackRate + 0.01 }) ?? presets.first {
        player.setPlaybackRate(next)
      }
    }
  }

  // MARK: - Senden

  /// Sofort, wenn die Uhr-App sichtbar ist; sonst in die Warteschlange des Systems.
  private func deliver(_ update: PhoneUpdate) {
    guard let session, session.activationState == .activated, session.isWatchAppInstalled,
      let data = encoded(update)
    else { return }
    if case .state = update {
      if session.isReachable { session.sendMessageData(data, replyHandler: nil) }
      return
    }
    guard session.isReachable else {
      session.transferUserInfo([WatchCodec.payloadKey: data])
      return
    }
    session.sendMessageData(
      data, replyHandler: { _ in },
      errorHandler: { _ in
        // Gerade weggedreht: dann eben über die Warteschlange.
        WCSession.default.transferUserInfo([WatchCodec.payloadKey: data])
      })
  }

  private func encoded(_ update: PhoneUpdate) -> Data? {
    guard let data = WatchCodec.encode(update) else { return nil }
    if data.count <= WatchCodec.maximumBytes { return data }
    // Sehr viele Kapitel: lieber ohne Kapitelnamen als gar nicht.
    guard case .contents(var contents) = update, !contents.chapters.isEmpty else {
      AppLog.library.warning("Watch message too large: \(data.count, privacy: .public)")
      return nil
    }
    contents.chapters = []
    return encoded(.contents(contents))
  }

  /// Jede Sekunde vergleichen, solange die Uhr zuschaut; die Position rechnet die Uhr selbst weiter.
  private func followIfVisible() {
    guard liveTask == nil, session?.isReachable == true else { return }
    liveTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, self.session?.isReachable == true else { break }
        let state = self.currentState()
        guard self.isWorthSending(state) else { continue }
        self.lastState = state
        self.deliver(.state(state))
      }
      self?.liveTask = nil
      self?.updateContext()
    }
  }

  private func isWorthSending(_ state: PhoneState) -> Bool {
    guard let lastState else { return true }
    if Self.withoutPositions(state) != Self.withoutPositions(lastState) { return true }
    guard let now = state.nowPlaying, let before = lastState.nowPlaying else { return false }
    let expected = before.position(after: state.sentAt - lastState.sentAt)
    return abs(now.title.position - expected) > Self.jumpSeconds
  }

  private static func withoutPositions(_ state: PhoneState) -> PhoneState {
    func still(_ title: WatchTitle) -> WatchTitle {
      var title = title
      title.position = 0
      title.updatedAt = 0
      return title
    }
    var state = state
    state.sentAt = 0
    state.nowPlaying = state.nowPlaying.map { playing in
      var playing = playing
      playing.title = still(playing.title)
      return playing
    }
    state.continueListening = state.continueListening.map(still)
    state.downloads = state.downloads.map(still)
    return state
  }

  /// Letzter Stand für die Uhr, auch wenn ihre App gerade nicht läuft.
  private func updateContext() {
    guard let session, session.activationState == .activated, session.isWatchAppInstalled, !session.isReachable
    else { return }
    var state = currentState()
    state.copies = []
    let isMoving = state.nowPlaying?.isPlaying == true
    let isDue = Date().timeIntervalSince(lastContextAt) >= Self.contextRefreshSeconds
    guard !isMoving || isDue || lastState.map({ Self.withoutPositions($0) != Self.withoutPositions(state) }) ?? true
    else { return }
    guard let data = encoded(.state(state)) else { return }
    do {
      try session.updateApplicationContext([WatchCodec.payloadKey: data])
      lastState = state
      lastContextAt = Date()
    } catch {
      AppLog.library.warning("Watch context failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  // MARK: - Stand

  /// Die Uhr braucht das Konto nur zum Unterscheiden, nicht Server oder Namen.
  private var accountFingerprint: String? {
    guard model.isLoggedIn, let key = model.activeAccountKey, !key.isEmpty else { return nil }
    return SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private func currentState() -> PhoneState {
    var state = PhoneState(sentAt: Date().timeIntervalSince1970)
    guard let account = accountFingerprint else { return state }
    state.account = account
    state.nowPlaying = nowPlaying()
    state.continueListening = Array(continueListening().prefix(Self.maximumTitles))
    state.downloads = Array(downloads(account: account).prefix(Self.maximumTitles)).map(withProgress)
    state.copies = copyStates(account: account)
    state.backSeconds = player.skipBackwardSeconds
    state.forwardSeconds = player.skipForwardSeconds
    return state
  }

  private func nowPlaying() -> WatchNowPlaying? {
    guard let active = model.activeUpcomingTitle, let book = player.activeBook else { return nil }
    let episode = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var title = WatchTitle(
      itemId: book.id, episodeId: episode.isEmpty ? nil : episode, title: active.title,
      author: Self.author(active.subtitle), duration: player.totalDuration, position: player.globalPosition)
    title.updatedAt =
      player.isPlaying
      ? Int64(Date().timeIntervalSince1970 * 1000) : model.progressByItemId[title.key]?.lastUpdate ?? 0
    return WatchNowPlaying(
      title: title, chapter: player.currentChapterTitle, isPlaying: player.isPlaying, rate: player.playbackRate)
  }

  private func continueListening() -> [WatchTitle] {
    let rows = model.continueListeningRows()
    if !rows.isEmpty || !model.startShelves.isEmpty { return rows.map(Self.title).map(withProgress) }
    // Von der Uhr im Hintergrund geweckt: Startseite noch nicht geladen, das Widget kennt den letzten Stand.
    return ContinueWidgetStore.load().items.map { item in
      let total = item.progress < 1 ? item.remainingSeconds / (1 - item.progress) : 0
      return withProgress(
        WatchTitle(
          itemId: item.itemId, episodeId: item.episodeId, title: item.title, author: Self.author(item.author),
          duration: total))
    }
  }

  /// Liest die Titel nur neu von der Platte, wenn sich die Downloads geändert haben.
  private func downloads(account: String) -> [WatchTitle] {
    if let known = downloadedTitles, known.account == account, known.ids == model.downloadedItemIds {
      return known.titles
    }
    let titles = model.downloadedRowsForCarPlay().map(Self.title)
      .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    downloadedTitles = (account, model.downloadedItemIds, titles)
    return titles
  }

  private static func title(_ row: ABSStartShelfMergedRow) -> WatchTitle {
    switch row {
    case .book(let book):
      return WatchTitle(
        itemId: book.id, title: book.displayTitle, author: author(book.displayAuthors),
        duration: book.media.duration ?? 0)
    case .podcastEpisode(let episode):
      return WatchTitle(
        itemId: episode.libraryItemId, episodeId: episode.episodeId, title: episode.episodeTitle,
        author: author(episode.showTitle.isEmpty ? episode.authorLine : episode.showTitle),
        duration: episode.duration)
    }
  }

  private static func author(_ text: String) -> String { text == "—" ? "" : text }

  private func withProgress(_ title: WatchTitle) -> WatchTitle {
    guard let row = model.progressByItemId[title.key] else { return title }
    var title = title
    if title.duration <= 0 { title.duration = row.duration }
    title.position = row.isFinished ? 0 : row.currentTime
    title.updatedAt = row.lastUpdate ?? 0
    return title
  }

  // MARK: - Auf die Uhr kopieren

  private func transfers(for key: String? = nil) -> [WCSessionFileTransfer] {
    (session?.outstandingFileTransfers ?? []).filter {
      guard let info = WatchFileInfo(metadata: $0.file.metadata) else { return false }
      return key == nil || info.key == key
    }
  }

  private func copyStates(account: String) -> [WatchCopyState] {
    var states = pendingCopies.filter { $0.account == account }
      .map { WatchCopyState(key: $0.order.title.key, isLoadingOnPhone: true) }
    for transfer in transfers() {
      guard let info = WatchFileInfo(metadata: transfer.file.metadata) else { continue }
      let bytes = Int64(transfer.progress.fractionCompleted * Double(info.size))
      if let index = states.firstIndex(where: { $0.key == info.key }) {
        states[index].bytesInFlight += bytes
      } else {
        states.append(WatchCopyState(key: info.key, bytesInFlight: bytes))
      }
    }
    return states
  }

  private func processCopies() {
    guard !pendingCopies.isEmpty else { return }
    guard !isProcessingCopies else {
      processesCopiesAgain = true
      return
    }
    isProcessingCopies = true
    Task {
      repeat {
        processesCopiesAgain = false
        guard let account = accountFingerprint else { break }
        for copy in pendingCopies where copy.account == account { await process(copy) }
      } while processesCopiesAgain
      isProcessingCopies = false
    }
  }

  private func process(_ copy: PendingCopy) async {
    let title = copy.order.title
    let storageId = title.key.replacingOccurrences(of: "/", with: "_")
    guard let root = model.localDownloadRoot(for: storageId) else {
      await loadOnPhone(title, storageId: storageId)
      return
    }
    let found = await Task.detached(priority: .userInitiated) { () -> (ABSDownloadManifest, [WatchTrack], [URL])? in
      guard let manifest = ABSDownloadManifest.load(from: root) else { return nil }
      return Self.files(root: root, manifest: manifest).map { (manifest, $0.tracks, $0.urls) }
    }.value
    guard isWaiting(title.key) else { return }
    guard let (manifest, tracks, urls) = found else { return fail(title.key, .unavailable) }
    let outstanding = Set(transfers(for: title.key).compactMap { WatchFileInfo(metadata: $0.file.metadata)?.trackIndex })
    let missing = tracks.indices.filter { !copy.order.loaded.contains(tracks[$0]) && !outstanding.contains(tracks[$0].index) }
    guard missing.reduce(0, { $0 + tracks[$1].size }) <= copy.order.freeBytes - Self.spareBytes else {
      return fail(title.key, .notEnoughSpace)
    }
    let total = manifest.totalDuration ?? tracks.reduce(0) { $0 + $1.duration }
    let current = withProgress(
      WatchTitle(
        itemId: title.itemId, episodeId: title.episodeId, title: manifest.displayTitle ?? title.title,
        author: Self.author(manifest.displayAuthor ?? title.author), duration: total))
    deliver(
      .contents(
        WatchContents(
          account: copy.account, title: current, tracks: tracks,
          chapters: (manifest.chapters ?? []).map { WatchChapter(start: $0.start, title: $0.title) })))
    for index in missing {
      let track = tracks[index]
      let info = WatchFileInfo(key: title.key, trackIndex: track.index, size: track.size)
      session?.transferFile(urls[index], metadata: info.metadata)
    }
    finish(title.key)
  }

  /// `nil`, wenn auch nur eine Datei fehlt.
  private nonisolated static func files(root: URL, manifest: ABSDownloadManifest) -> (tracks: [WatchTrack], urls: [URL])? {
    var tracks: [WatchTrack] = []
    var urls: [URL] = []
    for track in manifest.tracks.sorted(by: { $0.startOffset < $1.startOffset }) {
      guard let url = PlaybackController.resolvedLocalTrackURL(root: root, trackIndex: track.index, manifest: manifest),
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0
      else { return nil }
      tracks.append(
        WatchTrack(
          index: track.index, start: track.startOffset, duration: track.duration, size: Int64(size),
          fileExtension: url.pathExtension))
      urls.append(url)
    }
    return tracks.isEmpty ? nil : (tracks, urls)
  }

  /// Noch nicht auf dem iPhone: erst hier laden. Weiter geht es, sobald der Titel da ist.
  private func loadOnPhone(_ title: WatchTitle, storageId: String) async {
    let isLoading =
      model.downloads.activeItemId == storageId || model.downloads.queuedItemIds.contains(storageId)
    guard !isLoading, model.pausedDownload(storageItemId: storageId) == nil else { return }
    guard startedDownloads.insert(title.key).inserted else { return fail(title.key, .unavailable) }
    let item = UpNextItem(itemId: title.itemId, episodeId: title.episodeId, title: title.title, author: title.author)
    let resolved = await model.resolveUpNextItem(item)
    guard isWaiting(title.key) else { return }
    switch resolved {
    case .book(let book): model.startDownload(book: book)
    case .episode(let episode): model.startDownloadPodcastEpisode(episode)
    case nil: fail(title.key, .unavailable)
    }
  }

  private func isWaiting(_ key: String) -> Bool { pendingCopies.contains { $0.order.title.key == key } }

  private func finish(_ key: String) {
    pendingCopies.removeAll { $0.order.title.key == key }
    startedDownloads.remove(key)
  }

  private func fail(_ key: String, _ failure: WatchCopyFailure) {
    finish(key)
    deliver(.copyFailed(key: key, failure))
  }

  // MARK: - Cover

  private func cover(for itemId: String) async -> Data? {
    guard let url = model.coverURL(for: itemId) else { return nil }
    let key = CoverImageCache.cacheKey(
      scopeId: itemId, revision: model.coverImageCacheRevision(forBookId: itemId))
    guard
      let image = await CoverImageLoader.shared.image(
        key: key, account: model.coverImageCacheAccountDirectory(), url: url, token: model.token)
    else { return nil }
    return await Task.detached(priority: .utility) {
      let scale = min(1, Self.coverPixels / max(image.size.width, image.size.height, 1))
      let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
      return image.preparingThumbnail(of: size)?.jpegData(compressionQuality: 0.8)
    }.value
  }

  // MARK: - Fortschritt von der Uhr

  private func apply(_ reports: [WatchReport]) async -> PhoneUpdate? {
    // Anderes Konto: die Uhr behält die Meldung, bis es wieder angemeldet ist.
    let mine = reports.filter { $0.account == accountFingerprint }
    guard !mine.isEmpty else { return nil }
    let defaults = UserDefaults.standard
    var done = defaults.stringArray(forKey: AppModel.Keys.watchReportIds) ?? []
    let fresh = mine.filter { !done.contains($0.id) }
    // Vor dem Verbuchen merken: kommt dieselbe Meldung doppelt an, zählt die Hörzeit trotzdem einmal.
    done += fresh.map(\.id)
    defaults.set(Array(done.suffix(Self.keptReportIds)), forKey: AppModel.Keys.watchReportIds)
    for report in fresh.sorted(by: { $0.updatedAt < $1.updatedAt }) { await model.applyWatchReport(report) }
    if !fresh.isEmpty { syncToServer() }
    return .reportsDone(mine.map(\.id))
  }

  private func syncToServer() {
    let background = UIApplication.shared.beginBackgroundTask(withName: "de.letzgo.abstand.watch-progress")
    Task {
      _ = await model.syncOfflineProgressToServer()
      if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
    }
  }
}

// MARK: - WCSessionDelegate

extension WatchBridge: WCSessionDelegate {
  nonisolated func session(
    _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
  ) {
    Task { @MainActor in
      self.updateContext()
      self.processCopies()
    }
  }

  nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

  /// Andere Uhr gekoppelt: neu verbinden.
  nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

  nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
    Task { @MainActor in self.updateContext() }
  }

  nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
    Task { @MainActor in self.followIfVisible() }
  }

  nonisolated func session(
    _ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void
  ) {
    nonisolated(unsafe) let reply = replyHandler
    guard let request = WatchCodec.decode(WatchRequest.self, from: messageData) else { return reply(Data()) }
    Task { @MainActor in
      let update = await self.handle(request)
      reply(update.flatMap(self.encoded) ?? Data())
    }
  }

  nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
    guard let data = userInfo[WatchCodec.payloadKey] as? Data,
      let request = WatchCodec.decode(WatchRequest.self, from: data)
    else { return }
    Task { @MainActor in
      if let update = await self.handle(request) { self.deliver(update) }
    }
  }

  nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
    guard let error, !fileTransfer.progress.isCancelled,
      let info = WatchFileInfo(metadata: fileTransfer.file.metadata)
    else { return }
    AppLog.library.warning("Watch transfer failed: \(error.localizedDescription, privacy: .public)")
    Task { @MainActor in self.deliver(.copyFailed(key: info.key, .interrupted)) }
  }
}

extension AppModel {
  /// Auf der Uhr gehört: Stand übernehmen, wenn er neuer ist. Die Hörzeit zählt in jedem Fall.
  func applyWatchReport(_ report: WatchReport) async {
    let isLoaded = isActivelyPlayingMedia(libraryItemId: report.itemId, episodeId: report.episodeId)
    // Eine vorgehende Uhr darf spätere Stände nicht auf Dauer aussperren.
    let updatedAt = min(report.updatedAt, Int64(Date().timeIntervalSince1970 * 1000))
    if WatchProgressRules.accepts(
      reportedAt: updatedAt, knownUpdatedAt: progressByItemId[report.key]?.lastUpdate,
      isPlayingOnPhone: isLoaded && player.isPlaying)
    {
      if !report.isFinished {
        applyProgressFromOtherDevice(
          libraryItemId: report.itemId, episodeId: report.episodeId, position: report.position,
          duration: report.duration, updatedAt: updatedAt)
        if isLoaded { player.seek(global: report.position) }
      } else if let episodeId = report.episodeId, !episodeId.isEmpty {
        let episode =
          podcastEpisodes.first { $0.progressLookupKey == report.key }
          ?? ABSPodcastEpisodeListItem(
            libraryItemId: report.itemId, libraryId: nil, episodeId: episodeId, episodeTitle: "",
            showTitle: "", authorLine: "", duration: report.duration, publishedAt: nil)
        await markPodcastEpisodeFinished(episode)
      } else {
        await markFinished(bookId: report.itemId)
      }
    }
    logOfflineListening(
      seconds: report.listenedSeconds, libraryItemId: report.itemId, episodeId: report.episodeId,
      position: report.position, duration: report.duration,
      at: Date(timeIntervalSince1970: Double(updatedAt) / 1000))
    await flushPendingOfflineListeningTime()
  }
}
