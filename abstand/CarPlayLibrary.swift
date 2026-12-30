import CarPlay
import Foundation
import UIKit

/// Eine Seite einer CarPlay-Liste. `letter` nur bei alphabetischen Listen (Sprungleiste am Rand).
struct CarPlayListPage {
  struct Row {
    let item: CPListItem
    var letter: String?
  }

  var rows: [Row]
  var hasMore: Bool
}

/// Tab „Library“: Bibliothek durchstöbern. Tiefe höchstens Tab → Liste → Titel → Now Playing → Lesezeichen,
/// mehr als fünf Ebenen lässt CarPlay bei Audio-Apps nicht zu.
extension CarPlayCoordinator {
  typealias PageLoader = @MainActor (_ page: Int) async throws -> CarPlayListPage

  private static let maximumPageSize = 100
  /// Solange CarPlay kein brauchbares Limit meldet.
  private static let fallbackItemLimit = 48
  /// Leere Seiten (z. B. nur E-Books) werden übersprungen, aber nicht endlos.
  private static let maximumSkippedPages = 10

  /// Zwei Zeilen bleiben für „Mehr“ und „Vorherige“ frei.
  private var pageSize: Int {
    let limit = CPListTemplate.maximumItemCount
    return min(Self.maximumPageSize, limit > 2 ? limit : Self.fallbackItemLimit) - 2
  }

  // MARK: - Einstieg

  /// Nur bei geändertem Inhalt neu bauen, sonst verliert eine gerade ladende Zeile ihre Anzeige.
  func updateLibraryTemplate() {
    let model = appModel
    let signature = [
      model?.isLoggedIn == true ? "in" : "out",
      model.map(isLibraryReachable) == true ? "on" : "off",
      model?.activeAccountKey ?? "",
      model?.selectedBooksLibrary?.id ?? "",
      model?.selectedPodcastLibrary?.id ?? "",
    ].joined(separator: "|")
    guard signature != librarySignature else { return }
    librarySignature = signature
    libraryTemplate.updateSections(librarySections())
  }

  private func isLibraryReachable(_ model: AppModel) -> Bool {
    model.client != nil && model.isNetworkReachable && model.mayUseServerNetwork
  }

  private func librarySections() -> [CPListSection] {
    guard let model = appModel else {
      return [messageSection(String(localized: "Open abstand on your iPhone."))]
    }
    guard model.isLoggedIn else {
      return [messageSection(String(localized: "Sign in on your iPhone to use abstand in the car."))]
    }
    guard isLibraryReachable(model) else {
      return [messageSection(String(localized: "You’re offline. Your downloads are in the Downloads tab."))]
    }
    var sections: [CPListSection] = []
    if let library = model.selectedBooksLibrary {
      sections.append(
        CPListSection(
          items: bookCategories(libraryId: library.id, model: model),
          header: String(localized: "Audiobooks"), sectionIndexTitle: nil))
    }
    if let library = model.selectedPodcastLibrary {
      sections.append(
        CPListSection(
          items: podcastCategories(libraryId: library.id, model: model),
          header: String(localized: "Podcasts"), sectionIndexTitle: nil))
    }
    return sections.isEmpty
      ? [messageSection(String(localized: "No library yet. Open abstand on your iPhone."))] : sections
  }

  private func bookCategories(libraryId: String, model: AppModel) -> [CPListItem] {
    [
      category(String(localized: "Recently added"), icon: "clock") { [unowned self] page in
        try await booksPage(
          libraryId: libraryId, sort: "addedAt", ascending: false, page: page, model: model)
      },
      category(String(localized: "All audiobooks"), icon: "books.vertical") { [unowned self] page in
        try await booksPage(
          libraryId: libraryId, sort: "media.metadata.title", page: page, usesLetters: true, model: model)
      },
      category(String(localized: "Series.plural", defaultValue: "Series"), icon: "square.stack") {
        [unowned self] page in
        try await seriesPage(libraryId: libraryId, page: page, model: model)
      },
      category(String(localized: "Authors"), icon: "person.2") { [unowned self] page in
        try await authorsPage(libraryId: libraryId, page: page, model: model)
      },
      category(String(localized: "Collections"), icon: "rectangle.stack") { [unowned self] page in
        try await collectionsPage(libraryId: libraryId, page: page, model: model)
      },
      category(String(localized: "Playlists"), icon: "music.note.list") { [unowned self] page in
        await playlistsPage(libraryId: libraryId, page: page, model: model)
      },
    ]
  }

  private func podcastCategories(libraryId: String, model: AppModel) -> [CPListItem] {
    [
      category(String(localized: "New episodes"), icon: "sparkles") { [unowned self] page in
        try await newEpisodesPage(libraryId: libraryId, page: page, model: model)
      },
      category(String(localized: "Shows"), icon: "mic") { [unowned self] page in
        try await showsPage(libraryId: libraryId, page: page, model: model)
      },
      category(String(localized: "Playlists"), icon: "music.note.list") { [unowned self] page in
        await playlistsPage(libraryId: libraryId, page: page, model: model)
      },
    ]
  }

  // MARK: - Listen laden

  private func requireClient(_ model: AppModel) throws -> ABSAPIClient {
    guard let client = model.client, isLibraryReachable(model) else { throw URLError(.notConnectedToInternet) }
    return client
  }

  private func booksPage(
    libraryId: String, sort: String, ascending: Bool = true, filter: String? = nil, page: Int,
    usesLetters: Bool = false, model: AppModel
  ) async throws -> CarPlayListPage {
    let size = pageSize
    let (result, _) = try await requireClient(model).libraryItems(
      libraryId: libraryId, page: page, limit: size, sort: sort, ascending: ascending, filter: filter)
    return CarPlayListPage(
      rows: result.results.filter(\.isPlayableAudiobook).map {
        .init(item: listItem(for: .book($0), model: model), letter: usesLetters ? letter(of: $0.displayTitle) : nil)
      },
      hasMore: (page + 1) * size < result.total)
  }

  private func seriesPage(libraryId: String, page: Int, model: AppModel) async throws -> CarPlayListPage {
    let size = pageSize
    let result = try await requireClient(model).librarySeriesPage(
      libraryId: libraryId, page: page, limit: size, sort: "name", descending: false)
    let rows = result.results.map { series in
      let item = entry(series.name, detail: series.cardAuthorsLine) { [unowned self] page in
        let books = try await model.booksInSeries(id: series.id, libraryId: libraryId)
        return localPage(of: books.filter(\.isPlayableAudiobook), page: page) {
          listItem(for: .book($0), model: model)
        }
      }
      if let first = series.books?.first { loadArtwork(for: item, itemId: first.id, model: model) }
      return CarPlayListPage.Row(item: item, letter: letter(of: series.name))
    }
    return CarPlayListPage(rows: rows, hasMore: (page + 1) * size < result.total)
  }

  private func authorsPage(libraryId: String, page: Int, model: AppModel) async throws -> CarPlayListPage {
    let size = pageSize
    let result = try await requireClient(model).libraryAuthorsPage(
      libraryId: libraryId, page: page, limit: size, sort: "name", descending: false)
    // Ältere Server liefern auf Seite 0 alle Autoren auf einmal.
    let isUnpaged = page == 0 && result.results.count > size
    let rows = result.results.prefix(isUnpaged ? CPListTemplate.maximumItemCount : size).map { author in
      let item = entry(author.name, detail: author.numBooks.map(bookCount)) { [unowned self] page in
        try await booksPage(
          libraryId: libraryId, sort: "media.metadata.title",
          filter: AppModel.catalogFilterKey(group: "authors", value: author.id), page: page, model: model)
      }
      item.setImage(UIImage(systemName: "person.crop.circle"))
      return CarPlayListPage.Row(item: item, letter: letter(of: author.name))
    }
    return CarPlayListPage(rows: rows, hasMore: !isUnpaged && (page + 1) * size < result.total)
  }

  private func collectionsPage(libraryId: String, page: Int, model: AppModel) async throws -> CarPlayListPage {
    let collections = try await requireClient(model).libraryCollectionsAll(libraryId: libraryId).results
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return localPage(of: collections, page: page) { collection in
      let item = entry(collection.name, detail: collection.books.map { bookCount($0.count) }) {
        [unowned self] page in
        let books = try await requireClient(model).collectionDetail(collectionId: collection.id).books ?? []
        return localPage(of: books.filter(\.isPlayableAudiobook), page: page) {
          listItem(for: .book($0), model: model)
        }
      }
      if let first = collection.books?.first { loadArtwork(for: item, itemId: first.id, model: model) }
      return item
    }
  }

  private func playlistsPage(libraryId: String, page: Int, model: AppModel) async -> CarPlayListPage {
    await model.playlists.load(libraryId: libraryId, force: page == 0)
    return localPage(of: model.playlists.playlists(libraryId: libraryId), page: page) { playlist in
      let item = entry(playlist.name, detail: nil) { [unowned self] page in
        localPage(of: playlist.items.filter { model.playlists.isPlayable($0) }, page: page) { row in
          // Über den Store starten: danach geht es mit der Playlist weiter.
          makeItem(
            title: row.title, detail: row.subtitle, progressKey: row.id, coverItemId: row.libraryItemId,
            model: model, play: { await model.playlists.play(row, in: playlist) })
        }
      }
      if let first = playlist.items.first { loadArtwork(for: item, itemId: first.libraryItemId, model: model) }
      return item
    }
  }

  private func newEpisodesPage(libraryId: String, page: Int, model: AppModel) async throws -> CarPlayListPage {
    let size = pageSize
    let response = try await requireClient(model).recentPodcastEpisodes(
      libraryId: libraryId, page: page, limit: size
    ).response
    let episodes = ABSPodcastEpisodeListItem.dedupeRows(
      response.episodes.compactMap { ABSPodcastEpisodeListItem.fromDTO($0, libraryId: libraryId) })
    return CarPlayListPage(
      rows: episodes.filter { !model.isLocallyMarkedFinished(progressKey: $0.progressLookupKey) }.map {
        .init(item: listItem(for: .podcastEpisode($0), model: model))
      },
      // Manche Server melden als Gesamtzahl nur die der Seite.
      hasMore: response.episodes.count >= size)
  }

  private func showsPage(libraryId: String, page: Int, model: AppModel) async throws -> CarPlayListPage {
    let size = pageSize
    let (result, _) = try await requireClient(model).libraryItems(libraryId: libraryId, page: page, limit: size)
    let rows = result.results.map { show in
      let item = entry(show.displayTitle, detail: show.displayAuthors == "—" ? nil : show.displayAuthors) { [unowned self] page in
        let full = try await requireClient(model).item(id: show.id, expanded: true)
        let episodes = AppModel.episodes(in: full, libraryId: libraryId)
          .sorted { ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0) }
        return localPage(of: episodes, page: page) { listItem(for: .podcastEpisode($0), model: model) }
      }
      loadArtwork(for: item, itemId: show.id, model: model)
      return CarPlayListPage.Row(item: item, letter: letter(of: show.displayTitle))
    }
    return CarPlayListPage(rows: rows, hasMore: (page + 1) * size < result.total)
  }

  // MARK: - Bausteine

  /// Seite einer schon vollständig geladenen Liste; Zeilen (und Cover) entstehen nur für die Seite.
  private func localPage<T>(of all: [T], page: Int, make: (T) -> CPListItem) -> CarPlayListPage {
    let size = pageSize
    let slice = all.dropFirst(page * size).prefix(size)
    return CarPlayListPage(
      rows: slice.map { .init(item: make($0)) }, hasMore: (page + 1) * size < all.count)
  }

  private func bookCount(_ count: Int) -> String {
    count == 1 ? String(localized: "1 book") : String(localized: "\(count) books")
  }

  private func category(_ title: String, icon: String, load: @escaping PageLoader) -> CPListItem {
    let item = entry(title, detail: nil, load: load)
    item.setImage(UIImage(systemName: icon))
    return item
  }

  /// Zeile, die eine weitere Liste öffnet. Bis die Liste da ist, zeigt CarPlay an der Zeile die Ladeanzeige.
  private func entry(_ title: String, detail: String?, load: @escaping PageLoader) -> CPListItem {
    let item = CPListItem(text: title, detailText: detail)
    item.accessoryType = .disclosureIndicator
    item.handler = { [weak self] _, completion in
      Task { @MainActor in
        defer { completion() }
        await self?.openList(title: title, load: load)
      }
    }
    return item
  }

  private func openList(title: String, load: @escaping PageLoader) async {
    guard let interfaceController else { return }
    let origin = interfaceController.topTemplate
    libraryRequest += 1
    let request = libraryRequest
    do {
      let (index, page) = try await firstFilledPage(from: 0, load: load)
      // Inzwischen etwas anderes geöffnet oder getrennt: nicht mehr dazwischenschieben.
      guard request == libraryRequest, self.interfaceController === interfaceController,
        interfaceController.topTemplate === origin
      else { return }
      let template = CPListTemplate(title: title, sections: [])
      show(page, index: index, history: [], in: template, load: load)
      interfaceController.pushTemplate(template, animated: true, completion: nil)
    } catch {
      guard request == libraryRequest else { return }
      presentCarPlayNotice(String(localized: "Couldn’t load this list. Try again."))
    }
  }

  private func firstFilledPage(from start: Int, load: PageLoader) async throws -> (Int, CarPlayListPage) {
    var index = start
    var page = try await load(index)
    while page.rows.isEmpty, page.hasMore, index - start < Self.maximumSkippedPages {
      index += 1
      page = try await load(index)
    }
    return (index, page)
  }

  /// - Parameter history: Seiten davor, für „Vorherige anzeigen“.
  private func show(
    _ page: CarPlayListPage, index: Int, history: [Int], in template: CPListTemplate, load: @escaping PageLoader
  ) {
    guard !page.rows.isEmpty || !history.isEmpty else {
      template.updateSections([messageSection(String(localized: "Nothing here yet."))])
      return
    }
    var sections = letterSections(page.rows) ?? [CPListSection(items: page.rows.map(\.item))]
    if let previous = history.last {
      let item = pageItem(String(localized: "Show previous"), in: template, load: load) {
        (previous, Array(history.dropLast()))
      }
      sections.insert(CPListSection(items: [item]), at: 0)
    }
    if page.hasMore {
      let item = pageItem(String(localized: "Show more"), in: template, load: load) {
        (index + 1, history + [index])
      }
      sections.append(CPListSection(items: [item]))
    }
    template.updateSections(sections)
  }

  private func pageItem(
    _ title: String, in template: CPListTemplate, load: @escaping PageLoader,
    target: @escaping () -> (index: Int, history: [Int])
  ) -> CPListItem {
    let item = CPListItem(text: title, detailText: nil)
    item.handler = { [weak self, weak template] _, completion in
      Task { @MainActor in
        defer { completion() }
        guard let self, let template else { return }
        let (start, history) = target()
        do {
          let (index, page) = try await self.firstFilledPage(from: start, load: load)
          self.show(page, index: index, history: history, in: template, load: load)
        } catch {
          self.presentCarPlayNotice(String(localized: "Couldn’t load this list. Try again."))
        }
      }
    }
    return item
  }

  private func letter(of title: String) -> String {
    let folded = title.trimmingCharacters(in: .whitespacesAndNewlines)
      .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).uppercased()
    guard let first = folded.first, first.isLetter else { return "#" }
    return String(first)
  }

  /// Abschnitte je Anfangsbuchstabe. `nil`, wenn der Server anders sortiert (z. B. ohne Artikel) oder das
  /// Auto so viele Abschnitte nicht zulässt.
  private func letterSections(_ rows: [CarPlayListPage.Row]) -> [CPListSection]? {
    var groups: [(letter: String, items: [CPListItem])] = []
    for row in rows {
      guard let letter = row.letter else { return nil }
      if groups.last?.letter == letter {
        groups[groups.count - 1].items.append(row.item)
      } else {
        groups.append((letter, [row.item]))
      }
    }
    guard groups.count > 1, Set(groups.map(\.letter)).count == groups.count,
      groups.count + 2 <= CPListTemplate.maximumSectionCount
    else { return nil }
    return groups.map { CPListSection(items: $0.items, header: $0.letter, sectionIndexTitle: $0.letter) }
  }
}
