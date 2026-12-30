import Combine
import CryptoKit
import Foundation
import UIKit
import WidgetKit
import os

/// Schreibt „Continue listening“ für die Widgets in die App Group und stößt sie bei echten Änderungen an.
@MainActor
final class ContinueWidgetPublisher {
  /// Während der Wiedergabe wandert die Position ständig; so oft darf das Widget nachziehen.
  private static let progressRefreshSeconds: Double = 300
  private static let coalesceDelay: Duration = .milliseconds(700)

  private weak var model: AppModel?
  private var cancellables: Set<AnyCancellable> = []
  private var publishTask: Task<Void, Never>?
  private var lastPublished: ContinueWidgetSnapshot?
  private var lastPublishedAt: Date?

  func bind(model: AppModel) {
    guard self.model == nil else { return }
    self.model = model
    ContinueWidgetActionHub.handler = { [weak model] itemId, episodeId in
      await model?.toggleWidgetTitle(itemId: itemId, episodeId: episodeId)
    }
    let changes: [AnyPublisher<Void, Never>] = [
      model.$startShelves.map { _ in }.eraseToAnyPublisher(),
      model.$progressByItemId.map { _ in }.eraseToAnyPublisher(),
      model.$serverURL.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      model.player.$activeBook.map(\.?.id).removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      model.player.$activePlaybackEpisodeId.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
      model.player.$isPlaying.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
    ]
    Publishers.MergeMany(changes)
      .sink { [weak self] in self?.schedule() }
      .store(in: &cancellables)
  }

  private func schedule() {
    guard publishTask == nil else { return }
    publishTask = Task { [weak self] in
      try? await Task.sleep(for: Self.coalesceDelay)
      guard let self else { return }
      self.publishTask = nil
      await self.publish()
    }
  }

  private func publish() async {
    guard let model else { return }
    // Kaltstart: solange nichts geladen ist, den letzten Stand stehen lassen statt ihn zu leeren.
    if model.isLoggedIn, model.startShelves.isEmpty, model.player.activeBook == nil,
      !ContinueWidgetStore.load().items.isEmpty, model.progressByItemId.isEmpty
    {
      return
    }
    let epoch = model.accountSessionEpoch
    var snapshot = ContinueWidgetSnapshot()
    if model.isLoggedIn {
      snapshot.playingId = model.player.isPlaying ? model.activePlaybackProgressLookupKey() : nil
      for candidate in model.continueWidgetItems(limit: ContinueWidgetStore.maximumItems) {
        var item = candidate
        item.coverFile = await Self.storeCover(for: item, model: model)
        snapshot.items.append(item)
      }
    }
    guard epoch == model.accountSessionEpoch, isWorthPublishing(snapshot) else { return }
    do { try ContinueWidgetStore.save(snapshot) } catch {
      AppLog.library.warning("Widget snapshot failed: \(error.localizedDescription, privacy: .public)")
      return
    }
    lastPublished = snapshot
    lastPublishedAt = Date()
    WidgetCenter.shared.reloadTimelines(ofKind: ContinueWidgetStore.widgetKind)
  }

  /// Andere Titel, anderer Zustand: sofort. Nur die Position hat sich bewegt: höchstens alle paar Minuten.
  private func isWorthPublishing(_ snapshot: ContinueWidgetSnapshot) -> Bool {
    guard let lastPublished, let lastPublishedAt else { return snapshot != ContinueWidgetStore.load() }
    guard snapshot != lastPublished else { return false }
    let sameTitles =
      snapshot.playingId == lastPublished.playingId
      && snapshot.items.map(\.id) == lastPublished.items.map(\.id)
      && snapshot.items.map(\.coverFile) == lastPublished.items.map(\.coverFile)
    return !sameTitles || Date().timeIntervalSince(lastPublishedAt) >= Self.progressRefreshSeconds
  }

  private static func storeCover(for item: ContinueWidgetItem, model: AppModel) async -> String? {
    guard let directory = ContinueWidgetStore.coversDirectory, let url = model.coverURL(for: item.itemId)
    else { return nil }
    let key = CoverImageCache.cacheKey(
      scopeId: item.itemId, revision: model.coverImageCacheRevision(forBookId: item.itemId))
    let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".jpg"
    let target = directory.appendingPathComponent(name)
    if FileManager.default.fileExists(atPath: target.path) { return name }
    guard
      let image = await CoverImageLoader.shared.image(
        key: key, account: model.coverImageCacheAccountDirectory(), url: url, token: model.token)
    else { return nil }
    let data = await Task.detached(priority: .utility) { () -> Data? in
      let side = CGFloat(ContinueWidgetStore.coverPixelSize)
      return image.preparingThumbnail(of: fittingSize(image.size, side: side))?.jpegData(compressionQuality: 0.85)
    }.value
    guard let data else { return nil }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: target, options: .atomic)
      return name
    } catch { return nil }
  }

  private nonisolated static func fittingSize(_ size: CGSize, side: CGFloat) -> CGSize {
    guard size.width > 0, size.height > 0 else { return CGSize(width: side, height: side) }
    let scale = min(1, side / min(size.width, size.height))
    return CGSize(width: size.width * scale, height: size.height * scale)
  }
}

extension AppModel {
  /// „Continue listening“ in Anzeige-Reihenfolge — Quelle für Widgets und Uhr.
  func continueListeningRows() -> [ABSStartShelfMergedRow] {
    guard let index = preferredHomeContinueShelfIndex() else { return [] }
    let shelf = startShelves[index]
    return ABSStartShelfMergedRow.merged(
      books: shelf.books, podcastEpisodes: shelf.podcastEpisodes, progress: progressByItemId)
  }

  func continueWidgetItems(limit: Int) -> [ContinueWidgetItem] {
    var items = continueListeningRows().map { row -> ContinueWidgetItem in
      switch row {
      case .book(let book):
        return widgetItem(
          itemId: book.id, episodeId: nil, title: book.displayTitle, author: book.displayAuthors,
          key: book.id, duration: book.media.duration ?? 0)
      case .podcastEpisode(let episode):
        return widgetItem(
          itemId: episode.libraryItemId, episodeId: episode.episodeId, title: episode.episodeTitle,
          author: episode.showTitle.isEmpty ? episode.authorLine : episode.showTitle,
          key: episode.progressLookupKey, duration: episode.duration)
      }
    }
    // Der laufende Titel steht immer vorn, auch wenn das Regal ihn noch nicht kennt.
    if let active = activeUpcomingTitle, let key = activePlaybackProgressLookupKey(), let book = player.activeBook {
      let current =
        items.first { $0.id == key }
        ?? widgetItem(
          itemId: book.id, episodeId: player.activePlaybackEpisodeId, title: active.title,
          author: active.subtitle, key: key, duration: player.totalDuration)
      items.removeAll { $0.id == current.id }
      items.insert(current, at: 0)
    }
    return Array(items.prefix(limit))
  }

  private func widgetItem(
    itemId: String, episodeId: String?, title: String, author: String, key: String, duration: Double
  ) -> ContinueWidgetItem {
    var position = progressByItemId[key]?.currentTime ?? 0
    var total = progressByItemId[key]?.duration ?? 0
    if activePlaybackProgressLookupKey() == key, player.totalDuration > 0 {
      position = player.globalPosition
      total = player.totalDuration
    }
    if total <= 0 { total = duration }
    return ContinueWidgetItem(
      itemId: itemId, episodeId: episodeId, title: title, author: author,
      progress: total > 0 ? min(1, max(0, position / total)) : 0,
      remainingSeconds: max(0, total - position), coverFile: nil)
  }

  /// Play/Pause aus dem Widget; nach einem Kaltstart erst auf Anmeldung und letzten Titel warten.
  func toggleWidgetTitle(itemId: String, episodeId: String?) async {
    let deadline = Date().addingTimeInterval(10)
    while !isLoggedIn || isRestoringLaunchPlayback || isPreparingPlayback, Date() < deadline {
      try? await Task.sleep(for: .milliseconds(200))
    }
    guard isLoggedIn else { return }
    if isActivelyPlayingMedia(libraryItemId: itemId, episodeId: episodeId) {
      if player.isPlaying { player.pause() } else { player.play() }
      return
    }
    await playTitle(itemId: itemId, episodeId: episodeId)
  }

  /// Titel nur über seine IDs starten (Widget, Uhr).
  @discardableResult
  func playTitle(itemId: String, episodeId: String?) async -> Bool {
    let known = continueWidgetItems(limit: .max).first { $0.itemId == itemId && $0.episodeId == episodeId }
    let item = UpNextItem(
      itemId: itemId, episodeId: episodeId, title: known?.title ?? "", author: known?.author ?? "")
    guard let title = await resolveUpNextItem(item) else { return false }
    return await startUpNext(title)
  }
}
