import CarPlay
import Combine
import Foundation
import UIKit

/// CarPlay-Oberfläche (Audio-Kategorie): Tab-Leiste mit „Continue listening“, „Library“ (`CarPlayLibrary.swift`) und „Downloads“,
/// Wiedergabe über `PlaybackController`, Transportsteuerung über Now Playing / Remote Commands.
///
/// Die Templates werden vollständig neu gebaut, wenn sich Regale, Downloads, Login oder der
/// laufende Titel ändern — CarPlay hat keine Diff-API, `updateSections` ersetzt ohnehin alles.
@MainActor
final class CarPlayCoordinator: NSObject {
  static let shared = CarPlayCoordinator()

  /// Fallback, falls das Fahrzeug keine Grenzen meldet (CarPlay erlaubt maximal 12 Sektionen).
  private static let defaultMaximumItemCount = 48
  private static let defaultMaximumSectionCount = 8

  private(set) weak var appModel: AppModel?
  private(set) weak var interfaceController: CPInterfaceController?
  private var cancellables = Set<AnyCancellable>()
  private var connectTask: Task<Void, Never>?
  private var artworkTasks: [String: Task<Void, Never>] = [:]
  /// Alle Zeilen, die auf dasselbe Cover warten — ein Ladevorgang bedient sie gemeinsam.
  private var artworkPendingItems: [String: [WeakListItemBox]] = [:]
  /// Generation pro Key: Nur der Task, dessen Generation noch eingetragen ist, räumt auf.
  private var artworkTaskGenerations: [String: UInt64] = [:]
  private var artworkGenerationCounter: UInt64 = 0
  /// Wiederverwendete Listen-Templates — sonst springt die Tab-Auswahl bei jedem Refresh zurück.
  private let continueTemplate = CPListTemplate(title: String(localized: "Continue"), sections: [])
  private let downloadsTemplate = CPListTemplate(title: String(localized: "Downloads"), sections: [])
  let libraryTemplate = CPListTemplate(title: String(localized: "Library"), sections: [])
  /// Stand, zu dem `libraryTemplate` gebaut ist.
  var librarySignature: String?
  /// Zähler der geöffneten Listen: nur der letzte Tipp darf eine Liste zeigen.
  var libraryRequest = 0
  private var tabBarTemplate: CPTabBarTemplate?
  /// Kurzes Bestätigen nach „Lesezeichen setzen“ (gefülltes Symbol), dann wieder normal.
  private var bookmarkConfirmTask: Task<Void, Never>?
  private static let bookmarkConfirmSeconds: UInt64 = 2

  private override init() {
    super.init()
  }

  func bind(appModel: AppModel) {
    guard self.appModel !== appModel else { return }
    cancellables.removeAll()
    self.appModel = appModel

    appModel.$startShelves
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)

    appModel.$downloadedShelfBooks
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)

    appModel.$serverURL
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)

    // Alles, was den Tab „Library“ verändert: gewählte Bibliotheken, Netz und Offline-Modus.
    Publishers.MergeMany(
      appModel.$selectedBooksLibrary.map { _ in () }.eraseToAnyPublisher(),
      appModel.$selectedPodcastLibrary.map { _ in () }.eraseToAnyPublisher(),
      appModel.$isNetworkReachable.map { _ in () }.eraseToAnyPublisher(),
      appModel.$offlineHomeMode.map { _ in () }.eraseToAnyPublisher(),
      appModel.$offlineHomeModeAuto.map { _ in () }.eraseToAnyPublisher()
    )
    .receive(on: RunLoop.main)
    .sink { [weak self] _ in
      guard let self, self.tabBarTemplate != nil else { return }
      self.updateLibraryTemplate()
    }
    .store(in: &cancellables)

    appModel.player.$activeBook
      .map(\.?.id)
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)

    // Folgenwechsel innerhalb derselben Show ändert `activeBook.id` nicht — Markierung trotzdem nachziehen.
    appModel.player.$activePlaybackEpisodeId
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)

    // Play/Pause ändert nur die Markierung der laufenden Zeile — kein voller Neuaufbau.
    appModel.player.$isPlaying
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.refreshTemplatesIfConnected() }
      .store(in: &cancellables)
  }

  func connect(interfaceController: CPInterfaceController) {
    self.interfaceController = interfaceController
    interfaceController.delegate = self
    configureNowPlayingTemplate()

    connectTask?.cancel()
    connectTask = Task { [weak self] in
      guard let self, let model = self.appModel else { return }
      // Aus dem Auto gestartet: Downloads-Liste steht sofort, Regale kommen ggf. erst nach Bootstrap.
      model.refreshDownloadedShelfFromManifests()
      self.setRootTemplate()
      if model.isLoggedIn, model.startShelves.isEmpty {
        await model.loadStartDashboard()
      }
      guard !Task.isCancelled else { return }
      self.refreshTemplatesIfConnected()
    }
  }

  func disconnect(interfaceController: CPInterfaceController) {
    guard self.interfaceController === interfaceController else { return }
    connectTask?.cancel()
    connectTask = nil
    artworkTasks.values.forEach { $0.cancel() }
    artworkTasks.removeAll()
    artworkTaskGenerations.removeAll()
    artworkPendingItems.removeAll()
    tabBarTemplate = nil
    libraryRequest += 1
    self.interfaceController = nil
  }

  // MARK: - Templates

  private func setRootTemplate() {
    guard let interfaceController else { return }
    updateListTemplates()
    let tabs = CPTabBarTemplate(templates: [continueTemplate, libraryTemplate, downloadsTemplate])
    tabBarTemplate = tabs
    // `CPTabBarTemplate` darf ausschließlich Root sein — nie pushen oder präsentieren.
    interfaceController.setRootTemplate(tabs, animated: true, completion: nil)
  }

  private func refreshTemplatesIfConnected() {
    guard interfaceController != nil else { return }
    updateNowPlayingBookmarkControls()
    guard tabBarTemplate != nil else {
      setRootTemplate()
      return
    }
    updateListTemplates()
    updatePushedRows()
  }

  /// Geöffnete Bibliothekslisten behalten ihre Zeilen, nur Markierung und Fortschritt ziehen nach.
  private func updatePushedRows() {
    guard let interfaceController, let model = appModel else { return }
    for case let template as CPListTemplate in interfaceController.templates {
      for case let item as CPListItem in template.sections.flatMap(\.items) {
        guard let key = item.userInfo as? String else { continue }
        applyPlaybackState(to: item, progressKey: key, model: model)
      }
    }
  }

  private func updateListTemplates() {
    libraryTemplate.tabTitle = String(localized: "Library")
    libraryTemplate.tabImage = UIImage(systemName: "books.vertical.fill")
    updateLibraryTemplate()
    continueTemplate.tabTitle = String(localized: "Continue")
    continueTemplate.tabImage = UIImage(systemName: "play.circle.fill")
    downloadsTemplate.tabTitle = String(localized: "Downloads")
    downloadsTemplate.tabImage = UIImage(systemName: "arrow.down.circle.fill")

    continueTemplate.updateSections(clamped(continueSections()))
    downloadsTemplate.updateSections(clamped(downloadsSections()))
  }

  /// Fahrzeuggrenzen einhalten: zu lange Listen weist CarPlay sonst komplett zurück.
  private func clamped(_ sections: [CPListSection]) -> [CPListSection] {
    let maxItems = max(1, CPListTemplate.maximumItemCount)
    let maxSections = max(1, min(CPListTemplate.maximumSectionCount, Self.defaultMaximumSectionCount))
    var remaining = min(maxItems, Self.defaultMaximumItemCount)
    var out: [CPListSection] = []
    for section in sections.prefix(maxSections) {
      guard remaining > 0 else { break }
      let items = Array(section.items.prefix(remaining))
      remaining -= items.count
      out.append(CPListSection(items: items, header: section.header, sectionIndexTitle: nil))
    }
    return out
  }

  private func continueSections() -> [CPListSection] {
    guard let model = appModel else {
      return [messageSection(String(localized: "Open abstand on your iPhone."))]
    }
    guard model.isLoggedIn else {
      return [messageSection(String(localized: "Sign in on your iPhone to use abstand in the car."))]
    }
    guard let shelf = continueListeningShelf(in: model.startShelves) else {
      return [messageSection(String(localized: "Nothing in progress. Start listening on your iPhone."))]
    }
    let rows = ABSStartShelfMergedRow.merged(
      books: shelf.books,
      podcastEpisodes: shelf.podcastEpisodes,
      progress: model.progressByItemId
    )
    let items = rows.map { listItem(for: $0, model: model) }
    guard !items.isEmpty else {
      return [messageSection(String(localized: "Nothing in progress. Start listening on your iPhone."))]
    }
    return [CPListSection(items: items, header: String(localized: "Continue listening"), sectionIndexTitle: nil)]
  }

  private func downloadsSections() -> [CPListSection] {
    guard let model = appModel, model.isLoggedIn else { return [] }
    let rows = model.downloadedRowsForCarPlay()
    guard !rows.isEmpty else {
      return [messageSection(String(localized: "No downloads yet. Download on your iPhone to listen offline."))]
    }
    let items = rows.map { listItem(for: $0, model: model) }
    return [CPListSection(items: items, header: String(localized: "Downloaded"), sectionIndexTitle: nil)]
  }

  func messageSection(_ message: String) -> CPListSection {
    let item = CPListItem(text: message, detailText: nil)
    item.isEnabled = false
    return CPListSection(items: [item])
  }

  private func continueListeningShelf(in shelves: [ABSStartShelfSection]) -> ABSStartShelfSection? {
    shelves.first { shelf in
      shelf.category == "recentlyListened" || shelf.category == "itemsInProgressFallback"
    }
  }

  func listItem(for row: ABSStartShelfMergedRow, model: AppModel) -> CPListItem {
    switch row {
    case .book(let book):
      return makeItem(
        title: book.displayTitle,
        detail: book.displayAuthors,
        progressKey: book.id,
        coverItemId: book.id,
        model: model,
        play: { await model.play(book: book) }
      )
    case .podcastEpisode(let episode):
      let detail = episode.showTitle.isEmpty ? episode.authorLine : episode.showTitle
      return makeItem(
        title: episode.episodeTitle,
        detail: detail,
        progressKey: episode.progressLookupKey,
        coverItemId: episode.libraryItemId,
        model: model,
        play: { await model.playPodcastEpisode(episode) }
      )
    }
  }

  func makeItem(
    title: String,
    detail: String,
    progressKey: String,
    coverItemId: String,
    model: AppModel,
    play: @escaping () async -> Void
  ) -> CPListItem {
    let item = CPListItem(text: title, detailText: detail)
    item.userInfo = progressKey
    applyPlaybackState(to: item, progressKey: progressKey, model: model)
    item.handler = { [weak self] _, completion in
      Task { @MainActor in
        // Completion in jedem Pfad — sonst bleibt die Zeile im Ladezustand hängen.
        defer { completion() }
        await play()
        // Nur bei tatsächlich geladenem Titel (fehlgeschlagener Start → kein leerer Now-Playing-Screen).
        guard model.player.activeBook != nil else { return }
        self?.showNowPlaying()
      }
    }
    loadArtwork(for: item, itemId: coverItemId, model: model)
    return item
  }

  private func applyPlaybackState(to item: CPListItem, progressKey: String, model: AppModel) {
    if let progress = model.progressByItemId[progressKey], progress.duration > 0 {
      item.playbackProgress = CGFloat(min(1, max(0, progress.progress)))
    }
    // Über den Fortschritts-Key vergleichen — die Show-ID allein markierte jede Folge der Show.
    item.isPlaying = model.player.isPlaying && model.activePlaybackProgressLookupKey() == progressKey
  }

  /// Cover asynchron nachladen und in die Zeile hängen (CarPlay skaliert selbst nicht herunter).
  func loadArtwork(for item: CPListItem, itemId: String, model: AppModel) {
    guard let url = model.coverURL(for: itemId) else { return }
    let key = CoverImageCache.cacheKey(
      scopeId: itemId, revision: model.coverImageCacheRevision(forBookId: itemId))
    if let cached = CoverImageCache.memoryImage(itemId: key) {
      item.setImage(cached.carPlayThumbnail())
      return
    }
    // Zeile als Empfänger registrieren (derselbe Titel kann in „Continue“ und „Downloads“ stehen);
    // freigegebene Zeilen dabei ausmisten, damit die Liste nicht wächst.
    var waiting = (artworkPendingItems[key] ?? []).filter { $0.item != nil }
    waiting.append(WeakListItemBox(item))
    artworkPendingItems[key] = waiting

    // Läuft für den Key schon ein Ladevorgang, bedient er die neue Zeile mit — nicht abbrechen.
    guard artworkTasks[key] == nil else { return }

    artworkGenerationCounter &+= 1
    let generation = artworkGenerationCounter
    artworkTaskGenerations[key] = generation
    artworkTasks[key] = Task { [weak self] in
      let image = await CoverImageLoader.shared.image(
        key: key,
        account: model.coverImageCacheAccountDirectory(),
        url: url,
        token: model.token
      )
      guard let self else { return }
      // Aufräumen in jedem Ausgang (Abbruch, kein Bild, freigegebene Zeilen).
      defer { self.finishArtworkTask(key: key, generation: generation) }
      guard !Task.isCancelled, let image else { return }
      let thumbnail = image.carPlayThumbnail()
      // Zustellung bleibt auf dem MainActor — CPListItem ist nicht Sendable.
      for box in self.artworkPendingItems[key] ?? [] {
        box.item?.setImage(thumbnail)
      }
    }
  }

  /// Eintrag nur räumen, wenn er noch zum eigenen Task gehört — ein spät fertiger Alt-Task
  /// darf einen inzwischen gestarteten neueren Ladevorgang nicht aus `artworkTasks` werfen.
  private func finishArtworkTask(key: String, generation: UInt64) {
    guard artworkTaskGenerations[key] == generation else { return }
    artworkTaskGenerations.removeValue(forKey: key)
    artworkTasks.removeValue(forKey: key)
    artworkPendingItems.removeValue(forKey: key)
  }

  // MARK: - Now Playing

  private func configureNowPlayingTemplate() {
    let nowPlaying = CPNowPlayingTemplate.shared
    nowPlaying.isAlbumArtistButtonEnabled = false
    // „Up Next“ dient als Lesezeichen-Liste (Hörbücher haben keine Warteschlange).
    nowPlaying.upNextTitle = String(localized: "Bookmarks")
    nowPlaying.remove(self)
    nowPlaying.add(self)
    updateNowPlayingBookmarkControls()
  }

  /// Tempo immer; Lesezeichen (Knopf + Liste) nur bei laufendem Hörbuch — Podcast-Folgen haben keine.
  private func updateNowPlayingBookmarkControls(confirmed: Bool = false) {
    let nowPlaying = CPNowPlayingTemplate.shared
    var buttons: [CPNowPlayingButton] = [
      CPNowPlayingPlaybackRateButton { [weak self] _ in
        self?.advancePlaybackRate()
      }
    ]
    let hasAudiobook = activeAudiobookId != nil
    if hasAudiobook, let image = UIImage(systemName: confirmed ? "bookmark.fill" : "bookmark") {
      buttons.append(
        CPNowPlayingImageButton(image: image) { [weak self] _ in
          self?.addBookmarkFromCarPlay()
        })
    }
    nowPlaying.updateNowPlayingButtons(buttons)
    nowPlaying.isUpNextButtonEnabled = hasAudiobook
  }

  /// Id des laufenden Hörbuchs (keine Podcast-Folge), sonst `nil`.
  private var activeAudiobookId: String? {
    guard let player = appModel?.player, let id = player.activeBook?.id else { return nil }
    let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return ep.isEmpty ? id : nil
  }

  /// Lesezeichen an der aktuellen Position — ohne Namen (Titel = Zeit), damit im Auto keine Tastatur nötig ist.
  private func addBookmarkFromCarPlay() {
    guard let model = appModel, let id = activeAudiobookId else { return }
    let time = model.player.snapshotPlaybackTimeSeconds()
    Task { @MainActor [weak self] in
      let ok = await model.createBookmark(libraryItemId: id, time: time, title: "")
      guard let self else { return }
      if ok {
        self.flashBookmarkConfirmation()
      } else {
        self.presentCarPlayNotice(String(localized: "Bookmark not saved."))
      }
    }
  }

  private func flashBookmarkConfirmation() {
    bookmarkConfirmTask?.cancel()
    updateNowPlayingBookmarkControls(confirmed: true)
    bookmarkConfirmTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: Self.bookmarkConfirmSeconds * 1_000_000_000)
      guard !Task.isCancelled else { return }
      self?.updateNowPlayingBookmarkControls()
    }
  }

  func presentCarPlayNotice(_ message: String) {
    guard let interfaceController, interfaceController.presentedTemplate == nil else { return }
    let ok = CPAlertAction(title: String(localized: "OK"), style: .cancel) { [weak interfaceController] _ in
      interfaceController?.dismissTemplate(animated: true, completion: nil)
    }
    interfaceController.presentTemplate(
      CPAlertTemplate(titleVariants: [message], actions: [ok]), animated: true, completion: nil)
  }

  /// Lesezeichen des laufenden Hörbuchs; Antippen springt hin, spielt und kehrt zu Now Playing zurück.
  private func showBookmarks() {
    guard let interfaceController, let model = appModel, let id = activeAudiobookId else { return }
    let marks = model.bookmarks(for: id)
    let section: CPListSection
    if marks.isEmpty {
      section = messageSection(String(localized: "No bookmarks yet. Tap the bookmark button to add one."))
    } else {
      let items: [CPListItem] = marks.map { mark in
        let title = mark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let time = model.defaultBookmarkTitle(atSeconds: mark.time)
        let item = CPListItem(text: title.isEmpty ? time : title, detailText: title.isEmpty ? nil : time)
        item.handler = { [weak self] _, completion in
          Task { @MainActor [weak self] in
            await model.jumpToBookmark(mark, autoPlay: true)
            self?.interfaceController?.popTemplate(animated: true, completion: nil)
            completion()
          }
        }
        return item
      }
      section = CPListSection(items: items)
    }
    let template = CPListTemplate(title: String(localized: "Bookmarks"), sections: clamped([section]))
    interfaceController.pushTemplate(template, animated: true, completion: nil)
  }

  /// Nächstes Preset aus `PlaybackController.playbackRatePresets` (zyklisch).
  private func advancePlaybackRate() {
    guard let player = appModel?.player else { return }
    let presets = PlaybackController.playbackRatePresets
    let current = player.playbackRate
    let next =
      presets.first(where: { $0 > current + 0.01 })
      ?? presets.first
      ?? 1.0
    player.setPlaybackRate(next)
  }

  private func showNowPlaying() {
    guard let interfaceController else { return }
    let nowPlaying = CPNowPlayingTemplate.shared
    // Schon im Stack (auch während einer noch laufenden Push-Animation, zwei schnelle Taps):
    // ein zweiter Push desselben Templates wirft in CarPlay eine Exception.
    guard !interfaceController.templates.contains(where: { $0 === nowPlaying }) else { return }
    interfaceController.pushTemplate(nowPlaying, animated: true, completion: nil)
  }
}

extension CarPlayCoordinator: CPInterfaceControllerDelegate {}

extension CarPlayCoordinator: CPNowPlayingTemplateObserver {
  nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
    MainActor.assumeIsolated { showBookmarks() }
  }

  nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {}
}

/// Schwache Referenz auf eine CarPlay-Zeile; `CPListItem` ist nicht Sendable, daher MainActor.
@MainActor
private final class WeakListItemBox {
  weak var item: CPListItem?

  init(_ item: CPListItem) {
    self.item = item
  }
}

private extension UIImage {
  /// CarPlay lehnt zu große Bilder ab; auf die vom System gemeldete Maximalgröße bringen.
  func carPlayThumbnail() -> UIImage {
    let maxSize = CPListItem.maximumImageSize
    guard size.width > maxSize.width || size.height > maxSize.height else { return self }
    let scale = min(maxSize.width / size.width, maxSize.height / size.height)
    let target = CGSize(width: size.width * scale, height: size.height * scale)
    return UIGraphicsImageRenderer(size: target).image { _ in
      draw(in: CGRect(origin: .zero, size: target))
    }
  }
}
