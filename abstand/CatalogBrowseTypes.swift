import Foundation

/// Sortierfeld für `GET /api/libraries/:id/items` (`sort`) bei **Bücher**-Bibliotheken.
enum CatalogSortField: String, CaseIterable, Identifiable, Hashable {
  case title
  case authorName
  case authorNameLF
  case addedAt
  case publishedYear
  case duration
  case size
  case birthtimeMs
  case mtimeMs
  case progress
  case progressCreatedAt
  case progressFinishedAt
  case random

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .title: return String(localized: "Title")
    case .authorName: return String(localized: "Author (first name first)")
    case .authorNameLF: return String(localized: "Author (last name first)")
    case .addedAt: return String(localized: "Date added")
    case .publishedYear: return String(localized: "Published year")
    case .duration: return String(localized: "Duration")
    case .size: return String(localized: "File size")
    case .birthtimeMs: return String(localized: "File created")
    case .mtimeMs: return String(localized: "File modified")
    case .progress: return String(localized: "Last progress update")
    case .progressCreatedAt: return String(localized: "Progress started")
    case .progressFinishedAt: return String(localized: "Finished")
    case .random: return String(localized: "Random")
    }
  }

  var apiSortParameter: String {
    switch self {
    case .title: return "media.metadata.title"
    case .authorName: return "media.metadata.authorName"
    case .authorNameLF: return "media.metadata.authorNameLF"
    case .addedAt: return "addedAt"
    case .publishedYear: return "media.metadata.publishedYear"
    case .duration: return "media.duration"
    case .size: return "size"
    case .birthtimeMs: return "birthtimeMs"
    case .mtimeMs: return "mtimeMs"
    case .progress: return "progress"
    case .progressCreatedAt: return "progress.createdAt"
    case .progressFinishedAt: return "progress.finishedAt"
    case .random: return "random"
    }
  }
}

/// Sortierung Podcast-Shows (`GET …/libraries/:id/items`, `mediaType=podcast`).
/// Server: `libraryItemsPodcastFilters.getOrder` — nicht dieselben Felder wie bei Büchern.
/// Verbindlich sortiert wird lokal (`PodcastShowSorting`), damit die Leiste sofort und offline umsortiert.
/// „File created/modified“ gibt es nicht mehr (für Podcasts ohne Aussage); alte gespeicherte Werte
/// `birthtimeMs`/`mtimeMs` migriert `AppModel.migratePodcastCatalogSortField` auf `.addedAt`/`.updatedAt`.
enum PodcastCatalogSortField: String, CaseIterable, Identifiable, Hashable {
  case title
  case author
  case numEpisodes
  case addedAt
  /// Zuletzt aktualisiert (`updatedAt` des Library-Items — ändert sich u. a. mit neuen Folgen).
  case updatedAt
  case size
  case random

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .title: return String(localized: "Title")
    case .author: return String(localized: "Author")
    case .numEpisodes: return String(localized: "Number of episodes")
    case .addedAt: return String(localized: "Date added")
    case .updatedAt: return String(localized: "Last updated")
    case .size: return String(localized: "Total size")
    case .random: return String(localized: "Random")
    }
  }

  /// Server-Schlüssel. `updatedAt` kennt der Server nicht — `mtimeMs` (Ordner-Änderung, also neue
  /// Folgen-Dateien) ist der nächste unterstützte; die endgültige Reihenfolge kommt ohnehin lokal.
  var apiSortParameter: String {
    switch self {
    case .title: return "media.metadata.title"
    case .author: return "media.metadata.author"
    case .numEpisodes: return "media.numTracks"
    case .addedAt: return "addedAt"
    case .updatedAt: return "mtimeMs"
    case .size: return "size"
    case .random: return "random"
    }
  }
}

/// Folgen-Sortierung einer gewählten Sendung im Podcasts-Tab (lokal, ohne Server-Reload).
enum PodcastEpisodeSortField: String, CaseIterable, Identifiable, Hashable {
  case publishedAt
  case title
  case duration

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .publishedAt: return String(localized: "Release date")
    case .title: return String(localized: "Title")
    case .duration: return String(localized: "Duration")
    }
  }
}

/// Unterbereiche im Audiobooks-Tab (horizontale Leiste wie Podcast-„Shows“).
enum BooksBrowseSection: String, CaseIterable, Identifiable, Hashable {
  case books = "Books"
  case search = "Search"
  case series = "Series"
  case collections = "Collections"
  case playlists = "Playlists"
  case genres = "Genres"
  case tags = "Tags"
  case author = "Authors"
  case narrators = "Narrators"

  var id: String { rawValue }

  /// Unterbereiche im Audiobooks-Tab. eBooks haben einen eigenen Tab (`EbooksBrowseSection`).
  static let audiobookStripOrder: [BooksBrowseSection] = [
    .books, .series, .author, .collections, .playlists, .genres, .narrators, .tags,
  ]

  /// Anzeigename in der Leiste. `rawValue` bleibt unverändert (Identität / Auswahl-ID).
  var title: String {
    switch self {
    case .books: return String(localized: "Audiobooks")
    case .search: return String(localized: "Search")
    case .series: return String(localized: "Series.plural", defaultValue: "Series", comment: "Plural: Liste mehrerer Buchreihen")
    case .collections: return String(localized: "Collections")
    case .playlists: return String(localized: "Playlists")
    case .genres: return String(localized: "Genres")
    case .tags: return String(localized: "Tags")
    case .author: return String(localized: "Authors")
    case .narrators: return String(localized: "Narrators")
    }
  }

  var systemImage: String {
    switch self {
    case .books: return "books.vertical"
    case .search: return "magnifyingglass"
    case .series: return "rectangle.stack"
    case .collections: return "folder"
    case .playlists: return "music.note.list"
    case .genres: return "sparkles"
    case .tags: return "tag"
    case .author: return "person.text.rectangle"
    case .narrators: return "waveform"
    }
  }
}

/// Leiste im eBooks-Tab: reine eBooks bzw. Hörbücher mit angehängtem eBook.
enum EbooksBrowseSection: String, CaseIterable, Identifiable, Hashable {
  case ebooks
  case withAudiobook

  var id: String { rawValue }

  var title: String {
    switch self {
    case .ebooks: return String(localized: "eBooks")
    case .withAudiobook: return String(localized: "With audiobook")
    }
  }

  var systemImage: String {
    switch self {
    case .ebooks: return "book.closed"
    case .withAudiobook: return "headphones"
    }
  }
}

/// Podcast-Tab-Streifen: Search / New / Playlists / Show-`libraryItemId`.
enum PodcastCatalogStripSection {
  static let search = "__search__"
  static let newEpisodes = "__new__"
  static let playlists = "__playlists__"
}

/// Schnellfilter im Bücher-Katalog (Toolbar neben Sort).
enum LibraryCatalogQuickFilter: String, CaseIterable, Identifiable, Hashable {
  case inProgress
  case finished
  case notStarted
  case downloaded

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .inProgress: return String(localized: "In progress")
    case .finished: return String(localized: "Finished")
    case .notStarted: return String(localized: "Not started")
    case .downloaded: return String(localized: "Downloaded")
    }
  }

  var menuSystemImage: String {
    switch self {
    case .inProgress: return "play.circle"
    case .finished: return "checkmark.circle"
    case .notStarted: return "circle"
    case .downloaded: return "arrow.down.circle"
    }
  }

  var isLocalDownloadedOnly: Bool { self == .downloaded }

  var serverFilterKey: String? {
    func key(group: String, value: String) -> String {
      let b64 = Data(value.utf8).base64EncodedString()
      return "\(group).\(b64)"
    }
    switch self {
    case .downloaded: return nil
    case .inProgress: return key(group: "progress", value: "in-progress")
    case .finished: return key(group: "progress", value: "finished")
    case .notStarted: return key(group: "progress", value: "not-started")
    }
  }

  var summaryPrefix: String {
    switch self {
    case .inProgress, .finished, .notStarted: return String(localized: "Progress")
    case .downloaded: return String(localized: "Downloaded")
    }
  }

  var summaryDetail: String? {
    switch self {
    case .inProgress: return String(localized: "In progress")
    case .finished: return String(localized: "Finished")
    case .notStarted: return String(localized: "Not started")
    case .downloaded: return nil
    }
  }
}

/// Navigation zu Autor-, Serien- oder Sprecher-Detail (eigene Liste, nicht Hauptkatalog filtern).
struct BooksEntityDetailNav: Hashable, Identifiable {
  enum Kind: String, Hashable {
    case author
    case series
    case narrator
    case collection
    case genre
    case tag
  }

  let kind: Kind
  let entityId: String
  let title: String
  let numBooks: Int?
  /// Bibliothek des Quell-Titels (eBooks vs. Hörbücher) — Entity-API/Filter sonst falsche Library.
  var libraryId: String? = nil

  var id: String {
    if let lib = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lib.isEmpty {
      return "\(kind.rawValue):\(lib):\(entityId)"
    }
    return "\(kind.rawValue):\(entityId)"
  }

  var libraryFilter: String {
    let b64 = Data(entityId.utf8).base64EncodedString()
    switch kind {
    case .author: return "authors.\(b64)"
    case .series: return "series.\(b64)"
    case .narrator: return "narrators.\(b64)"
    case .collection: return "collections.\(b64)"
    case .genre: return "genres.\(b64)"
    case .tag: return "tags.\(b64)"
    }
  }

  var filterSummaryPrefix: String {
    switch kind {
    case .author: return String(localized: "Author")
    case .series: return String(localized: "Series")
    case .narrator: return String(localized: "Narrator")
    case .collection: return String(localized: "Collection")
    case .genre: return String(localized: "Genre")
    case .tag: return String(localized: "Tag")
    }
  }
}

/// Sortierung Autorenliste (`GET …/authors`, Query `sort`).
enum BooksBrowseAuthorsSortField: String, CaseIterable, Identifiable, Hashable {
  case name
  case lastFirst
  case numBooks
  case addedAt
  case updatedAt

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .name: return String(localized: "Name (first name first)")
    case .lastFirst: return String(localized: "Name (last name first)")
    case .numBooks: return String(localized: "Number of books")
    case .addedAt: return String(localized: "Date added")
    case .updatedAt: return String(localized: "Date updated")
    }
  }

  var apiSortParameter: String { rawValue }
}

/// Sortierung Sprecherliste (lokal, Server liefert unsortierte Namensliste).
enum BooksBrowseNarratorsSortField: String, CaseIterable, Identifiable, Hashable {
  case name
  case numBooks

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .name: return String(localized: "Name")
    case .numBooks: return String(localized: "Number of books")
    }
  }
}

/// Sortierung Serienliste (`GET …/series`, Query `sort`).
enum BooksBrowseSeriesSortField: String, CaseIterable, Identifiable, Hashable {
  case name
  case numBooks
  case totalDuration
  case addedAt
  case lastBookAdded
  case lastBookUpdated
  case random

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .name: return String(localized: "Series name")
    case .numBooks: return String(localized: "Number of books")
    case .totalDuration: return String(localized: "Total duration")
    case .addedAt: return String(localized: "Date added")
    case .lastBookAdded: return String(localized: "Last book added")
    case .lastBookUpdated: return String(localized: "Last book updated")
    case .random: return String(localized: "Random")
    }
  }

  var apiSortParameter: String { rawValue }
}

/// Sortierung Genres/Tags (lokal, nach vollständiger Liste).
enum BooksBrowseFacetSortField: String, CaseIterable, Identifiable, Hashable {
  case name
  case bookCount

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .name: return String(localized: "Name")
    case .bookCount: return String(localized: "Number of books")
    }
  }
}

/// Sortierung Sammlungen (lokal nach vollständigem Abruf `limit=0`).
enum BooksBrowseCollectionsSortField: String, CaseIterable, Identifiable, Hashable {
  case name
  case createdAt
  case lastUpdate
  case bookCount

  var id: String { rawValue }

  var menuTitle: String {
    switch self {
    case .name: return String(localized: "Name")
    case .createdAt: return String(localized: "Date created")
    case .lastUpdate: return String(localized: "Last update")
    case .bookCount: return String(localized: "Number of books")
    }
  }
}

extension CatalogSortField: AbstandSortMenuField {
  var suppressesSortOrderPicker: Bool { self == .random }
}

extension PodcastCatalogSortField: AbstandSortMenuField {
  var suppressesSortOrderPicker: Bool { self == .random }
}

extension PodcastEpisodeSortField: AbstandSortMenuField {}

extension BooksBrowseAuthorsSortField: AbstandSortMenuField {}
extension BooksBrowseNarratorsSortField: AbstandSortMenuField {}
extension BooksBrowseSeriesSortField: AbstandSortMenuField {
  var suppressesSortOrderPicker: Bool { self == .random }
}
extension BooksBrowseFacetSortField: AbstandSortMenuField {}
extension BooksBrowseCollectionsSortField: AbstandSortMenuField {}


extension ABSBook {
  /// Audiobooks-Tab: reine eBooks (keine Hörspuren, aber eBook-Datei) gehören nur in den eBooks-Tab.
  /// Katalogzeilen ohne Spur- und eBook-Angaben bleiben sichtbar (wie `isUsableLibraryCatalogRow`).
  var belongsInAudiobooksCatalog: Bool {
    isPlayableAudiobook || !hasAttachedEbook
  }
}
