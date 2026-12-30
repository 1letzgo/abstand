import Combine
import Foundation

// MARK: - Modelle

/// Playlist eines Users (`/api/playlists`) — innerhalb einer Bibliothek entweder Bücher oder Folgen.
struct ABSPlaylist: Decodable, Identifiable, Hashable {
  struct Item: Decodable, Hashable, Identifiable {
    enum Content {
      case book(ABSBook)
      case episode(ABSPodcastEpisodeListItem)
    }

    let libraryItemId: String
    let episodeId: String?
    let content: Content

    /// Gleicher Schlüssel wie `progressByItemId` (Buch-ID bzw. `item-episode`).
    var id: String {
      switch content {
      case .book: return libraryItemId
      case .episode(let e): return e.progressLookupKey
      }
    }

    var title: String {
      switch content {
      case .book(let b): return b.displayTitle
      case .episode(let e): return e.episodeTitle
      }
    }

    var subtitle: String {
      switch content {
      case .book(let b): return b.displayAuthors
      case .episode(let e): return e.showTitle
      }
    }

    var upcomingTitle: UpcomingTitle {
      switch content {
      case .book(let book): return .book(book)
      case .episode(let episode): return .episode(episode)
      }
    }

    var isPlayable: Bool {
      if case .book(let book) = content { return book.isPlayableAudiobook }
      return true
    }

    // Für Listen-Vergleiche reichen Kennung und Anzeigetext; `ABSBook` selbst ist nicht vergleichbar.
    static func == (a: Item, b: Item) -> Bool {
      a.id == b.id && a.title == b.title && a.subtitle == b.subtitle
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    private enum CodingKeys: String, CodingKey { case libraryItemId, episodeId, libraryItem, episode }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      libraryItemId = try c.decode(String.self, forKey: .libraryItemId)
      let show = try? c.decode(ABSBook.self, forKey: .libraryItem)
      let eid = (try? c.decodeIfPresent(String.self, forKey: .episodeId)) ?? nil
      if let eid, !eid.isEmpty {
        let dto = try c.decode(ABSRecentPodcastEpisodeDTO.self, forKey: .episode)
        guard
          let row = ABSPodcastEpisodeListItem.fromDTO(
            dto, fallbackShow: show, libraryId: show?.libraryId, forceLibraryItemId: libraryItemId)
        else {
          throw DecodingError.dataCorruptedError(
            forKey: .episode, in: c, debugDescription: "Episode without id")
        }
        episodeId = eid
        content = .episode(row)
      } else {
        guard let show else {
          throw DecodingError.dataCorruptedError(
            forKey: .libraryItem, in: c, debugDescription: "Playlist item without library item")
        }
        episodeId = nil
        content = .book(show)
      }
    }
  }

  let id: String
  let name: String
  let libraryId: String
  let items: [Item]

  private enum CodingKeys: String, CodingKey { case id, name, libraryId, items }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = (try? c.decode(String.self, forKey: .name)) ?? "Playlist"
    libraryId = try c.decode(String.self, forKey: .libraryId)
    items = (try? c.decode(ABSLossyDecodableArray<Item>.self, forKey: .items))?.elements ?? []
  }
}

/// Ein Titel, der in Playlists bzw. Sammlungen gelegt werden kann.
struct TitleListTarget: Identifiable, Hashable {
  let libraryId: String
  let libraryItemId: String
  let episodeId: String?
  let title: String

  var id: String { episodeId.map { "\(libraryItemId)-\($0)" } ?? libraryItemId }
}

/// Ziel für Umbenennen, Umsortieren und Entfernen — Playlists und Sammlungen teilen ein Sheet.
struct TitleListEditTarget: Identifiable, Hashable {
  enum Kind: String { case playlist, collection }
  struct Row: Identifiable, Hashable {
    let id: String
    let libraryItemId: String
    let episodeId: String?
    let title: String
    let subtitle: String
  }

  let kind: Kind
  let id: String
  let libraryId: String
  let name: String
  let rows: [Row]

  init(playlist: ABSPlaylist) {
    kind = .playlist
    id = playlist.id
    libraryId = playlist.libraryId
    name = playlist.name
    rows = playlist.items.map {
      Row(
        id: $0.id, libraryItemId: $0.libraryItemId, episodeId: $0.episodeId, title: $0.title,
        subtitle: $0.subtitle)
    }
  }

  init(collectionId: String, libraryId: String, name: String, books: [ABSBook]) {
    kind = .collection
    id = collectionId
    self.libraryId = libraryId
    self.name = name
    rows = books.map {
      Row(
        id: $0.id, libraryItemId: $0.id, episodeId: nil, title: $0.displayTitle,
        subtitle: $0.displayAuthors)
    }
  }
}

// MARK: - Store

/// Playlists des aktiven Accounts, Änderungen an Playlists und Sammlungen sowie das Durchspielen.
/// Eigenes Objekt statt weiterer `@Published`-Felder in `AppModel`.
@MainActor
final class PlaylistStore: ObservableObject {
  @Published private(set) var playlistsByLibraryId: [String: [ABSPlaylist]] = [:]
  @Published private(set) var loadingLibraryIds: Set<String> = []

  private unowned let model: AppModel

  /// Playlist, die gerade offen ist: Start eines ihrer Titel macht sie zur Warteschlange.
  private var visiblePlaylist: ABSPlaylist?
  private var queue: (playlist: ABSPlaylist, currentKey: String)?
  /// Titel aus der Warteschlange, der die Playlist gerade unterbricht.
  private var interruptionKey: String?

  init(model: AppModel) {
    self.model = model
  }

  func playlists(libraryId: String) -> [ABSPlaylist] { playlistsByLibraryId[libraryId] ?? [] }

  func playlist(id: String, libraryId: String) -> ABSPlaylist? {
    playlists(libraryId: libraryId).first { $0.id == id }
  }

  func reset() {
    playlistsByLibraryId = [:]
    loadingLibraryIds = []
    visiblePlaylist = nil
    queue = nil
    interruptionKey = nil
  }

  // MARK: Laden

  func load(libraryId: String, force: Bool = false) async {
    if playlistsByLibraryId[libraryId] == nil, let cached = cachedPlaylists(libraryId: libraryId) {
      playlistsByLibraryId[libraryId] = cached
    }
    guard !model.offlineHomeUIActive, model.isNetworkReachable, let client = model.client else { return }
    guard !loadingLibraryIds.contains(libraryId) || force else { return }
    let epoch = model.accountSessionEpoch
    loadingLibraryIds.insert(libraryId)
    defer { loadingLibraryIds.remove(libraryId) }
    do {
      let result = try await client.libraryPlaylists(libraryId: libraryId)
      guard epoch == model.accountSessionEpoch, model.client === client else { return }
      playlistsByLibraryId[libraryId] = result.results
      if let url = cacheURL(libraryId: libraryId) {
        try? result.raw.write(to: url, options: .atomic)
      }
      // Laufende Warteschlange auf den neuen Stand bringen.
      if let q = queue, let fresh = result.results.first(where: { $0.id == q.playlist.id }) {
        queue = (fresh, q.currentKey)
      }
    } catch {
      guard epoch == model.accountSessionEpoch else { return }
      model.publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Zuletzt geladene Liste, damit Playlists mit Downloads auch offline spielbar sind.
  private func cacheURL(libraryId: String) -> URL? {
    let safe = libraryId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    guard !safe.isEmpty else { return nil }
    return model.cacheAccountURL()?.appendingPathComponent("playlists-\(safe).json")
  }

  private func cachedPlaylists(libraryId: String) -> [ABSPlaylist]? {
    guard let url = cacheURL(libraryId: libraryId), let data = try? Data(contentsOf: url) else { return nil }
    return try? ABSJSON.decoder()
      .decode(ABSLibraryResultsPageEnvelope<ABSPlaylist>.self, from: data).results
  }

  // MARK: Playlists ändern

  private func requireClient() throws -> ABSAPIClient {
    guard let client = model.client, model.isNetworkReachable, !model.offlineHomeUIActive else {
      throw PlaylistStoreError.offline
    }
    return client
  }

  func createPlaylist(name: String, with target: TitleListTarget) async throws {
    try await requireClient().createPlaylist(name: name, target: target)
    await load(libraryId: target.libraryId, force: true)
  }

  func setMembership(of target: TitleListTarget, in playlist: ABSPlaylist, member: Bool) async throws {
    let client = try requireClient()
    if member {
      try await client.addPlaylistItem(playlistId: playlist.id, target: target)
    } else {
      // Der Server löscht eine Playlist mit dem letzten Titel selbst.
      try await client.removePlaylistItem(
        playlistId: playlist.id, libraryItemId: target.libraryItemId, episodeId: target.episodeId)
    }
    await load(libraryId: target.libraryId, force: true)
  }

  func deletePlaylist(_ playlist: ABSPlaylist) async throws {
    try await requireClient().deletePlaylist(playlistId: playlist.id)
    if queue?.playlist.id == playlist.id { queue = nil }
    await load(libraryId: playlist.libraryId, force: true)
  }

  // MARK: Sammlungen ändern

  func createCollection(name: String, with target: TitleListTarget) async throws {
    try await requireClient().createCollection(
      name: name, libraryId: target.libraryId, libraryItemIds: [target.libraryItemId])
    await model.loadBrowseCollections(force: true)
  }

  func setCollectionMembership(
    of target: TitleListTarget, collectionId: String, member: Bool
  ) async throws {
    let client = try requireClient()
    if member {
      try await client.addCollectionBook(collectionId: collectionId, libraryItemId: target.libraryItemId)
    } else {
      try await client.removeCollectionBook(collectionId: collectionId, libraryItemId: target.libraryItemId)
    }
    await model.loadBrowseCollections(force: true)
  }

  /// Frisch vom Server: Die Liste im Detail kann aus dem lokalen Speicher stammen.
  func collectionEditTarget(id: String, fallbackLibraryId: String) async throws -> TitleListEditTarget {
    let detail = try await requireClient().collectionDetail(collectionId: id)
    let books = detail.books ?? []
    return TitleListEditTarget(
      collectionId: id, libraryId: books.first?.libraryId ?? fallbackLibraryId, name: detail.name,
      books: books)
  }

  func deleteCollection(id: String) async throws {
    try await requireClient().deleteCollection(collectionId: id)
    await model.loadBrowseCollections(force: true)
  }

  // MARK: Bearbeiten-Sheet

  /// Der Server sortiert nur um und verlangt bei Playlists die vollständige Liste —
  /// darum erst entfernen, dann Namen und Reihenfolge schreiben.
  func applyEdit(_ target: TitleListEditTarget, name: String, rows: [TitleListEditTarget.Row]) async throws {
    let client = try requireClient()
    let kept = Set(rows.map(\.id))
    let removed = target.rows.filter { !kept.contains($0.id) }
    do {
      switch target.kind {
      case .playlist:
        for row in removed {
          try await client.removePlaylistItem(
            playlistId: target.id, libraryItemId: row.libraryItemId, episodeId: row.episodeId)
        }
        if !rows.isEmpty {
          try await client.updatePlaylist(playlistId: target.id, name: name, rows: rows)
        }
      case .collection:
        for row in removed {
          try await client.removeCollectionBook(collectionId: target.id, libraryItemId: row.libraryItemId)
        }
        try await client.updateCollection(
          collectionId: target.id, name: name, libraryItemIds: rows.map(\.libraryItemId))
      }
    } catch {
      // Ein Teil kann schon geschrieben sein: echten Stand zeigen.
      await reloadAfterEdit(target)
      throw error
    }
    await reloadAfterEdit(target)
  }

  private func reloadAfterEdit(_ target: TitleListEditTarget) async {
    switch target.kind {
    case .playlist: await load(libraryId: target.libraryId, force: true)
    case .collection: await model.loadBrowseCollections(force: true)
    }
  }

  // MARK: Durchspielen

  func setVisible(_ playlist: ABSPlaylist?) { visiblePlaylist = playlist }

  func clearVisible(id: String) {
    if visiblePlaylist?.id == id { visiblePlaylist = nil }
  }

  /// Bei jedem bewussten Start eines Titels: gehört er zur offenen Playlist, läuft sie danach weiter.
  func noteStarted(key: String) {
    if key == interruptionKey { return }
    interruptionKey = nil
    if let q = queue, q.currentKey == key { return }
    if let visiblePlaylist, visiblePlaylist.items.contains(where: { $0.id == key }) {
      queue = (visiblePlaylist, key)
    } else {
      queue = nil
    }
  }

  /// Vor dem Start eines Titels aus der Warteschlange: die Playlist bleibt gemerkt und geht danach weiter.
  func beginInterruption(key: String) { interruptionKey = queue == nil ? nil : key }

  private func remainingItems(after key: String) -> [ABSPlaylist.Item] {
    guard let q = queue, q.currentKey == key || interruptionKey == key,
      let index = q.playlist.items.firstIndex(where: { $0.id == q.currentKey })
    else { return [] }
    return q.playlist.items[(index + 1)...].filter {
      isPlayable($0) && !model.isLocallyMarkedFinished(progressKey: $0.id)
    }
  }

  /// Was in der laufenden Playlist noch kommt.
  func remainingTitles(after key: String) -> [UpcomingTitle] {
    remainingItems(after: key).map(\.upcomingTitle)
  }

  func isPlayable(_ item: ABSPlaylist.Item) -> Bool {
    switch item.content {
    case .book(let book):
      guard book.isPlayableAudiobook else { return false }
      return !model.offlineHomeUIActive || model.localDownloadRoot(for: book.id) != nil
    case .episode(let episode):
      return !model.offlineHomeUIActive
        || model.localDownloadRoot(for: model.podcastEpisodeOfflineStorageId(episode)) != nil
    }
  }

  /// „Play“ über der Liste: erster nicht beendeter Titel, sonst von vorn.
  func play(_ playlist: ABSPlaylist) async {
    let playable = playlist.items.filter { isPlayable($0) }
    guard
      let item = playable.first(where: { !model.isLocallyMarkedFinished(progressKey: $0.id) })
        ?? playable.first
    else {
      model.errorMessage =
        model.offlineHomeUIActive
        ? String(localized: "Download a title from this playlist to play it offline.") : String(localized: "Nothing to play in this playlist.")
      return
    }
    await start(item, in: playlist)
  }

  /// Nächster Titel nach dem beendeten; `false`, wenn keine Playlist läuft oder sie zu Ende ist.
  @discardableResult
  func playNext(after key: String) async -> Bool {
    guard let q = queue, q.currentKey == key || interruptionKey == key else { return false }
    guard let next = remainingItems(after: key).first else {
      queue = nil
      interruptionKey = nil
      return false
    }
    await start(next, in: q.playlist)
    return true
  }

  /// Einen bestimmten Titel starten; danach läuft die Playlist ab dort weiter.
  func play(_ item: ABSPlaylist.Item, in playlist: ABSPlaylist) async { await start(item, in: playlist) }

  private func start(_ item: ABSPlaylist.Item, in playlist: ABSPlaylist) async {
    queue = (playlist, item.id)
    interruptionKey = nil
    switch item.content {
    case .book(let book): await model.play(book: book)
    case .episode(let episode): await model.playPodcastEpisode(episode)
    }
  }
}

enum PlaylistStoreError: LocalizedError {
  case offline

  var errorDescription: String? { String(localized: "Connect to the network to change playlists and collections.") }
}
