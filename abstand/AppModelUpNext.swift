import Foundation

/// Ein auflösbarer nächster Titel, egal aus welcher Quelle.
enum UpcomingTitle: Identifiable {
  case book(ABSBook)
  case episode(ABSPodcastEpisodeListItem)

  var id: String {
    switch self {
    case .book(let book): return book.id
    case .episode(let episode): return episode.progressLookupKey
    }
  }

  var title: String {
    switch self {
    case .book(let book): return book.displayTitle
    case .episode(let episode): return episode.episodeTitle
    }
  }

  var subtitle: String {
    switch self {
    case .book(let book): return book.displayAuthors
    case .episode(let episode): return episode.showTitle
    }
  }
}

/// Weiterhören am Titelende: Warteschlange, dann laufende Playlist, dann nächster Band bzw. nächste Folge.
extension AppModel {

  private static let seriesLookupLimit = 300
  /// Wiedergabezeit, nach der die nächsten Titel geladen werden (kurzes Reinhören löst nichts aus).
  private static let preloadListenThresholdSeconds: Double = 30

  // MARK: Am Titelende

  func startUpcomingTitle(after finished: UpcomingTitle) async -> Bool {
    let epoch = accountSessionEpoch
    for item in upNext.items {
      guard let title = await resolveUpNextItem(item) else { continue }
      // Während der Abfrage etwas anderes gestartet oder Account gewechselt: nicht dazwischenfunken.
      guard epoch == accountSessionEpoch, player.activeBook == nil else { return false }
      return await startUpNext(title)
    }
    guard epoch == accountSessionEpoch, player.activeBook == nil else { return false }
    if await playlists.playNext(after: finished.id) { return true }
    guard let next = await automaticSuccessors(of: finished, limit: 1).first,
      epoch == accountSessionEpoch, player.activeBook == nil
    else { return false }
    await start(next)
    return player.activeBook != nil
  }

  /// Titel aus der Warteschlange: eine laufende Playlist bleibt gemerkt und geht danach weiter.
  @discardableResult
  func startUpNext(_ title: UpcomingTitle) async -> Bool {
    playlists.beginInterruption(key: title.id)
    await start(title)
    return player.activeBook != nil
  }

  private func start(_ title: UpcomingTitle) async {
    switch title {
    case .book(let book): await play(book: book)
    case .episode(let episode): await playPodcastEpisode(episode)
    }
  }

  // MARK: Auflösen

  private var mayAskServerForUpcoming: Bool {
    client != nil && isNetworkReachable && mayUseServerNetwork
  }

  /// `nil`, wenn der Titel gerade nicht abspielbar ist (offline und nicht geladen, auf dem Server gelöscht).
  func resolveUpNextItem(_ item: UpNextItem) async -> UpcomingTitle? {
    if let episodeId = item.episodeId, !episodeId.isEmpty {
      let episode =
        podcastEpisodes.first { $0.progressLookupKey == item.id }
        ?? podcastFilteredEpisodes.first { $0.progressLookupKey == item.id }
        ?? ABSPodcastEpisodeListItem(
          libraryItemId: item.itemId, libraryId: nil, episodeId: episodeId, episodeTitle: item.title,
          showTitle: item.author, authorLine: item.author, duration: 0, publishedAt: nil)
      return isUpcomingPlayable(.episode(episode)) ? .episode(episode) : nil
    }
    if mayAskServerForUpcoming, localDownloadRoot(for: item.itemId) == nil, let client {
      do {
        return .book(try await client.item(id: item.itemId, expanded: true))
      } catch ABSAPIError.httpStatus(404, _) {
        upNext.remove(id: item.id)
        return nil
      } catch {
        // Kurzer Aussetzer: mit dem lokalen Stand versuchen.
      }
    }
    guard let book = cachedBookDetail(id: item.itemId) ?? audiobookForDownloadedStorageId(item.itemId)
    else { return nil }
    return isUpcomingPlayable(.book(book)) ? .book(book) : nil
  }

  private func isUpcomingPlayable(_ title: UpcomingTitle) -> Bool {
    let isLocal = localDownloadRoot(for: storageId(of: title)) != nil
    if case .book(let book) = title, !book.isPlayableAudiobook, !isLocal { return false }
    return isLocal || mayAskServerForUpcoming
  }

  func storageId(of title: UpcomingTitle) -> String {
    switch title {
    case .book(let book): return book.id
    case .episode(let episode): return podcastEpisodeOfflineStorageId(episode)
    }
  }

  /// Der laufende Titel als Ausgangspunkt für „was kommt danach“.
  var activeUpcomingTitle: UpcomingTitle? {
    if let episode = podcastEpisodeForActivePlayback() { return .episode(episode) }
    guard player.activePlaybackEpisodeId == nil, let book = player.activeBook else { return nil }
    return .book(book)
  }

  /// Was nach dem laufenden Titel kommt, in Spielreihenfolge.
  func upcomingTitles(limit: Int) async -> [UpcomingTitle] {
    guard limit > 0, let active = activeUpcomingTitle else { return [] }
    var titles: [UpcomingTitle] = []
    for item in upNext.items where titles.count < limit && item.id != active.id {
      if let title = await resolveUpNextItem(item) { titles.append(title) }
    }
    if titles.count < limit {
      titles += playlists.remainingTitles(after: active.id).prefix(limit - titles.count)
    }
    if titles.count < limit {
      titles += await automaticSuccessors(of: titles.last ?? active, limit: limit - titles.count)
    }
    var seen: Set<String> = [active.id]
    return titles.filter { seen.insert($0.id).inserted }
  }

  /// Vorschau unter der Warteschlange: was kommt, wenn sie abgespielt ist.
  func titleAfterQueue() async -> UpcomingTitle? {
    guard let active = activeUpcomingTitle else { return nil }
    let queued = Set(upNext.items.map(\.id))
    if let next = playlists.remainingTitles(after: active.id).first(where: { !queued.contains($0.id) }) {
      return next
    }
    var last = active
    if let item = upNext.items.last, let title = await resolveUpNextItem(item) { last = title }
    return await automaticSuccessors(of: last, limit: queued.count + 1).first { !queued.contains($0.id) }
  }

  func automaticSuccessors(of title: UpcomingTitle, limit: Int) async -> [UpcomingTitle] {
    let candidates: [UpcomingTitle]
    switch title {
    case .book(let book):
      guard continueWithNextInSeries else { return [] }
      candidates = await laterBooksInSeries(of: book).map(UpcomingTitle.book)
    case .episode(let episode):
      guard continueWithNextEpisode else { return [] }
      candidates = await newerEpisodes(than: episode).map(UpcomingTitle.episode)
    }
    return Array(
      candidates
        .filter { !isLocallyMarkedFinished(progressKey: $0.id) && isUpcomingPlayable($0) }
        .prefix(limit))
  }

  private func laterBooksInSeries(of book: ABSBook) async -> [ABSBook] {
    var source = book
    // Aus einem Download gestartet kann die Serie fehlen.
    if source.media.metadata.series?.isEmpty != false {
      if let cached = cachedBookDetail(id: book.id), cached.media.metadata.series?.isEmpty == false {
        source = cached
      } else if mayAskServerForUpcoming, let fresh = try? await client?.item(id: book.id, expanded: true) {
        source = fresh
      }
    }
    for series in source.media.metadata.series ?? [] {
      let later = Self.booksAfter(source, in: series, candidates: await booksInSeries(series, of: source))
      if !later.isEmpty { return later }
    }
    return []
  }

  private func booksInSeries(_ series: ABSSeries, of book: ABSBook) async -> [ABSBook] {
    if mayAskServerForUpcoming,
      let libraryId = book.libraryId ?? cachedBookDetail(id: book.id)?.libraryId,
      let books = try? await booksInSeries(id: series.id, libraryId: libraryId)
    {
      return books
    }
    return downloadedAudiobooksWithFullMetadata()
  }

  /// Alle Bände einer Reihe vom Server, in Bandreihenfolge.
  func booksInSeries(id: String, libraryId: String) async throws -> [ABSBook] {
    guard let client else { throw URLError(.notConnectedToInternet) }
    var books: [ABSBook] = []
    var page = 0
    while true {
      let result = try await client.libraryItems(
        libraryId: libraryId, page: page, limit: Self.seriesLookupLimit, sort: "sequence",
        filter: Self.catalogFilterKey(group: "series", value: id)
      ).0
      books += result.results
      page += 1
      if result.results.isEmpty || books.count >= result.total { return books }
    }
  }

  /// Bände mit höherer Nummer, aufsteigend. Eine zweite Ausgabe desselben Bandes zählt nicht als nächster.
  static func booksAfter(_ book: ABSBook, in series: ABSSeries, candidates: [ABSBook]) -> [ABSBook] {
    func number(_ candidate: ABSBook) -> Double? {
      let entry = candidate.media.metadata.series?.first { $0.id == series.id }
      return entry?.sequence.flatMap(parseSeriesSequenceNumber)
    }
    guard let current = series.sequence.flatMap(parseSeriesSequenceNumber) else { return [] }
    var later: [(book: ABSBook, number: Double)] = []
    for candidate in candidates where candidate.id != book.id {
      if let value = number(candidate), value > current { later.append((candidate, value)) }
    }
    later.sort { lhs, rhs in
      if lhs.number != rhs.number { return lhs.number < rhs.number }
      return lhs.book.displayTitle.localizedStandardCompare(rhs.book.displayTitle) == .orderedAscending
    }
    return later.map(\.book)
  }

  /// Ältere zuerst, also die nächstneuere Folge vorn.
  private func newerEpisodes(than episode: ABSPodcastEpisodeListItem) async -> [ABSPodcastEpisodeListItem] {
    let showId = episode.libraryItemId
    var show = cachedBookDetail(id: showId)
    if mayAskServerForUpcoming, let fresh = try? await client?.item(id: showId, expanded: true) {
      show = fresh
    }
    guard let show else { return [] }
    let rows = Self.episodes(in: show, libraryId: episode.libraryId)
    // Datum aus der Folgenliste: ein Eintrag aus Download oder Warteschlange kennt es nicht.
    guard
      let published = rows.first(where: { $0.progressLookupKey == episode.progressLookupKey })?.publishedAt
        ?? episode.publishedAt
    else { return [] }
    return
      rows
      .filter { ($0.publishedAt ?? 0) > published }
      .sorted { ($0.publishedAt ?? 0) < ($1.publishedAt ?? 0) }
  }

  static func episodes(in show: ABSBook, libraryId: String?) -> [ABSPodcastEpisodeListItem] {
    ABSPodcastEpisodeListItem.dedupeRows(
      (show.media.podcastEpisodes ?? []).compactMap {
        ABSPodcastEpisodeListItem.fromDTO(
          $0, fallbackShow: show, libraryId: show.libraryId ?? libraryId, forceLibraryItemId: show.id)
      })
  }

  // MARK: Vorab laden

  /// Aus dem Wiedergabe-Tick: einmal je laufendem Titel und Stand der Warteschlange, nur im WLAN.
  func preloadUpcomingTitlesIfNeeded() {
    guard preloadUpcomingCount > 0, player.isPlaying, networkUsesUnmeteredLAN, mayAskServerForUpcoming,
      let active = activeUpcomingTitle
    else {
      upcomingPreloadPlayingSince = nil
      return
    }
    let signature =
      ([active.id, "\(preloadUpcomingCount)"] + upNext.items.map(\.id)).joined(separator: "|")
    guard signature != upcomingPreloadSignature else { return }
    guard let since = upcomingPreloadPlayingSince else {
      upcomingPreloadPlayingSince = Date()
      return
    }
    guard Date().timeIntervalSince(since) >= Self.preloadListenThresholdSeconds else { return }
    upcomingPreloadSignature = signature
    upcomingPreloadPlayingSince = nil
    let count = preloadUpcomingCount
    let epoch = accountSessionEpoch
    Task {
      let titles = await upcomingTitles(limit: count)
      guard epoch == accountSessionEpoch, networkUsesUnmeteredLAN else { return }
      let paused = Set(pausedDownloads.map(\.storageItemId))
      for title in titles {
        let storageId = storageId(of: title)
        // Angehaltene Downloads hat jemand bewusst angehalten.
        guard !downloadedItemIds.contains(storageId), !paused.contains(storageId) else { continue }
        switch title {
        case .book(let book): startDownload(book: book, automatic: true)
        case .episode(let episode): startDownloadPodcastEpisode(episode, automatic: true)
        }
      }
    }
  }
}
