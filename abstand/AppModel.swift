import Combine
import Foundation
import Network
import os
import ReadiumShared
import SwiftData
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
  // MARK: - Published state

  /// Prozessweite Instanz. Wird die App **nur** von CarPlay gestartet (Head-Unit-Tap, ohne dass
  /// die Telefon-Oberfläche je erscheint), verbindet sich keine `WindowGroup`-Szene und ein
  /// `@StateObject` im App-Struct entstünde nie — die CarPlay-Szene hätte dann kein Modell.
  /// Beide Szenen greifen deshalb auf dieselbe Instanz zu.
  static let shared = AppModel()

  @Published var serverURL: String = UserDefaults.standard.string(forKey: Keys.server) ?? ""

  private static let initialCatalogSort: (field: CatalogSortField, descending: Bool) = loadCatalogSortState()
  private static let initialPodcastCatalogSort: (field: PodcastCatalogSortField, descending: Bool) =
    loadPodcastCatalogSortState()

  private static let initialBrowseAuthorsSort: (field: BooksBrowseAuthorsSortField, descending: Bool) =
    loadBrowseAuthorsSortState()
  private static let initialBrowseNarratorsSort: (field: BooksBrowseNarratorsSortField, descending: Bool) =
    loadBrowseNarratorsSortState()
  private static let initialBrowseSeriesSort: (field: BooksBrowseSeriesSortField, descending: Bool) =
    loadBrowseSeriesSortState()
  private static let initialBrowseCollectionsSort: (field: BooksBrowseCollectionsSortField, descending: Bool) =
    loadBrowseCollectionsSortState()
  private static let initialBrowseGenresSort: (field: BooksBrowseFacetSortField, descending: Bool) =
    loadBrowseGenresSortState()
  private static let initialBrowseTagsSort: (field: BooksBrowseFacetSortField, descending: Bool) =
    loadBrowseTagsSortState()

  @Published var catalogSortField: CatalogSortField = AppModel.initialCatalogSort.field {
    didSet {
      UserDefaults.standard.set(catalogSortField.rawValue, forKey: Keys.catalogSortField)
    }
  }
  @Published var catalogSortDescending: Bool = AppModel.initialCatalogSort.descending {
    didSet {
      UserDefaults.standard.set(catalogSortDescending, forKey: Keys.catalogSortDescending)
    }
  }

  @Published var podcastCatalogSortField: PodcastCatalogSortField = AppModel.initialPodcastCatalogSort.field {
    didSet {
      UserDefaults.standard.set(podcastCatalogSortField.rawValue, forKey: Keys.podcastCatalogSortField)
    }
  }
  @Published var podcastCatalogSortDescending: Bool = AppModel.initialPodcastCatalogSort.descending {
    didSet {
      UserDefaults.standard.set(podcastCatalogSortDescending, forKey: Keys.podcastCatalogSortDescending)
    }
  }
  /// Folgen einer gewählten Sendung — getrennt von der Shows-Sortierung (`podcastCatalogSort*`),
  /// die nur die Sendungs-Leiste betrifft. Standard: neueste zuerst.
  @Published var podcastEpisodeSortField: PodcastEpisodeSortField =
    PodcastEpisodeSortField(
      rawValue: UserDefaults.standard.string(forKey: Keys.podcastEpisodeSortField) ?? ""
    ) ?? .publishedAt
  {
    didSet {
      UserDefaults.standard.set(podcastEpisodeSortField.rawValue, forKey: Keys.podcastEpisodeSortField)
    }
  }
  @Published var podcastEpisodeSortDescending: Bool =
    UserDefaults.standard.object(forKey: Keys.podcastEpisodeSortDescending) as? Bool ?? true
  {
    didSet {
      UserDefaults.standard.set(podcastEpisodeSortDescending, forKey: Keys.podcastEpisodeSortDescending)
    }
  }

  /// Alle Bibliotheken vom Server (Bücher und Podcasts).
  @Published var libraries: [ABSLibrary] = []
  /// Primary Audiobook-Library (Settings „Primary audiobook library“ / Persistenz `Keys.booksLibrary`).
  @Published var selectedBooksLibrary: ABSLibrary?
  /// Primary eBook-Library (Settings „Primary eBook library“ / Persistenz `Keys.ebooksLibrary`).
  @Published var selectedEbooksLibrary: ABSLibrary?
  /// Temporärer Katalog-Fokus des eBooks-Tabs (Session; schreibt Primary nicht, unabhängig von Audiobooks).
  @Published var focusedEbooksLibrary: ABSLibrary?
  /// Primary Podcast-Library (Settings / Persistenz).
  @Published var selectedPodcastLibrary: ABSLibrary?
  /// Temporärer Katalog-Fokus Books (Session; schreibt Primary nicht).
  @Published var focusedBooksLibrary: ABSLibrary?
  /// Temporärer Katalog-Fokus Podcasts (Session; schreibt Primary nicht).
  @Published var focusedPodcastLibrary: ABSLibrary?
  /// Aktive Books-Library-IDs (inkl. Primary), account-gebunden.
  @Published private(set) var activeBooksLibraryIds: [String] = []
  /// Aktive eBook-Library-IDs (inkl. eBook-Primary), account-gebunden — unabhängig von Audiobooks.
  /// Setter intern, weil `AppModelEbooksLibrary.swift` ihn braucht (Extension ohne Stored Properties).
  @Published var activeEbooksLibraryIds: [String] = []
  /// Aktive Podcast-Library-IDs (inkl. Primary), account-gebunden.
  @Published private(set) var activePodcastLibraryIds: [String] = []
  @Published var books: [ABSBook] = []
  @Published var podcastEpisodes: [ABSPodcastEpisodeListItem] = []
  /// Set, wenn eine Podcast-Folge im gesperrten/offline Zustand beendet wurde — dann ist die
  /// Liste lokal erleichtert, aber kein Server-Reload gelaufen. Beim nächsten Vordergrund-Wechsel
  /// via `applyPendingPodcastRefreshIfNeeded()` nachladen, sonst bleibt die Liste u. U. leer.
  @Published private(set) var pendingPodcastRefreshOnResume = false
  /// Podcast-Sendungen der Bibliothek (Katalog), für die Cover-Leiste.
  @Published var podcastShows: [ABSBook] = []
  @Published private(set) var podcastShowsLoading = false
  @Published var podcastDirectorySearchHits: [ABSPodcastDirectorySearchHit] = []
  @Published private(set) var podcastDirectorySearchLoading = false
  @Published private(set) var podcastChartsHits: [ABSPodcastDirectorySearchHit] = []
  @Published private(set) var podcastChartsLoading = false
  /// `nil` = Top-Charts gesamt („All“).
  @Published var podcastChartsSelectedGenreId: Int?
  /// Nur Add-Podcast-View: manuelles Storefront; `nil` = Auto (Server-Sprache / Gerät).
  @Published var podcastDirectoryCountryOverride: String?
  @Published private(set) var podcastDirectoryEffectiveCountry: String = "us"
  private var podcastChartsLoadedCountry: String?
  private var podcastChartsLoadedGenreId: Int?
  @Published private(set) var podcastSubscribeInProgressDirectoryHitId: String?
  /// Feed-Vorschau je Verzeichnis-Treffer (Add-Podcast → Sendungsdetail), Schlüssel = normalisierte Feed-URL.
  /// Zeigt Sendungsinfos und alle Feed-Folgen, bevor die Sendung abonniert ist.
  @Published var podcastDirectoryPreviewByFeedURL: [String: ABSPodcastFeedPreview] = [:]
  @Published var podcastDirectoryPreviewLoadingFeedURLs: Set<String> = []
  @Published var podcastDirectoryPreviewErrorByFeedURL: [String: String] = [:]
  /// Einzeldownload von Feed-Folgen im „Add podcast“-Detail (`download-episodes`).
  /// Schlüssel = `<normalisierte Feed-URL>|<episode.id>`.
  @Published var podcastDirectoryEpisodeDownloadInProgressKeys: Set<String> = []
  /// Auftrag erteilt — der Server lädt asynchron, die Folge taucht erst danach in der Sendung auf.
  @Published var podcastDirectoryEpisodeDownloadRequestedKeys: Set<String> = []
  /// Normalisierte Folgentitel je Bibliotheks-Sendung. Eigener Zustand, weil
  /// `libraryEpisodeMatchingPodcastRssDraft` an `podcastSelectedShowId` hängt und den
  /// Podcast-Tab-Filter verstellen würde, nur um im Add-Flow „In library“ anzuzeigen.
  @Published var podcastDirectoryLibraryEpisodeTitlesByShowId: [String: Set<String>] = [:]
  /// `nil` = „New“-Ansicht (recent-Feed); gesetzt = nur diese Sendung (`podcastFilteredEpisodes`).
  @Published var podcastSelectedShowId: String?
  @Published var podcastFilteredEpisodes: [ABSPodcastEpisodeListItem] = []
  /// Geladene Sendungs-Folgen für Scroll-Panes im Podcast-Tab (unabhängig von `podcastSelectedShowId`).
  private var podcastFilteredEpisodesByShowId: [String: [ABSPodcastEpisodeListItem]] = [:]
  @Published private(set) var isLoadingPodcastShowEpisodes = false
  @Published private(set) var podcastRssFeedLoadInProgressShowIds: Set<String> = []
  /// Aus `POST /api/podcasts/feed` — aktive Vorschau (Podcast-Tab RSS-Toggle).
  @Published private(set) var podcastRssFeedPreviewEpisodes: [ABSPodcastRssFeedEpisodeDraft] = []
  @Published private(set) var podcastRssFeedPreviewForShowId: String?
  /// Pro Sendung gecachte RSS-Vorschau (wie Absorb: einmal laden, Tabs wechseln ohne Neu-Fetch).
  @Published private(set) var podcastRssFeedCacheByShowId: [String: [ABSPodcastRssFeedEpisodeDraft]] = [:]
  /// Inline-Hinweis statt globalem Alert, wenn kein RSS (z. B. Ordner-Import).
  @Published private(set) var podcastRssFeedUnavailableByShowId: [String: String] = [:]
  @Published private(set) var podcastRssEpisodeDownloadInProgressDraftIds: Set<UUID> = []
  /// Nach erfolgreichem `download-episodes`: Download-Button ausblenden, Karte bleibt in der RSS-Liste.
  @Published private(set) var podcastRssDraftDownloadCompletedIds: Set<UUID> = []
  @Published private(set) var podcastRssDraftCompletedIdsByShowId: [String: Set<UUID>] = [:]
  @Published var podcastAutoDownloadEnabled = false
  @Published var podcastAutoDownloadInterval = PodcastAutoDownloadInterval.default
  @Published var podcastMaxEpisodesToKeep = 0
  @Published var podcastMaxNewEpisodesToDownload = 3
  @Published private(set) var podcastAutoDownloadSettingsLoading = false
  @Published private(set) var podcastAutoDownloadSettingsSaving = false
  @Published private(set) var podcastAutoDownloadSettingsShowId: String?
  /// Server-Metadaten der Podcast-Show für den Teleprompter.
  @Published var podcastShowTranscriptionLanguage = ""
  @Published private(set) var podcastShowTranscriptionLanguageShowId: String?
  @Published private(set) var podcastShowTranscriptionLanguageSaving = false
  @Published private(set) var podcastCheckNewInProgressShowId: String?
  /// Alle Hörbücher auf dem Start-Tab (über alle sichtbaren Regale, für Detailsuche / Fallback).
  @Published var startBooks: [ABSBook] = []
  /// Personalisierte Regale (`/api/libraries/…/personalized`), gefiltert nach Einstellungen.
  @Published var startShelves: [ABSStartShelfSection] = []
  /// Kategorien für die Schalter „Regal anzeigen“ (nur `settingsCategoryOrder`; Server liefert optional schönere Titel).
  @Published var startSettingsCategoryList: [(category: String, label: String)] =
    ABSStartShelfLocalization.settingsCategoryOrder.map {
      (category: $0, label: ABSStartShelfLocalization.displayTitle(category: $0, serverLabel: ""))
    }
  /// Ausgeschaltete Start-`category`-Strings (persistiert).
  @Published var startDisabledCategories: Set<String> = Set(
    UserDefaults.standard.stringArray(forKey: Keys.startDisabledCategories) ?? []
  )
  /// Nutzer-Reihenfolge der Home-Regale (Continue listening ist immer Index 0).
  @Published private(set) var startCategoryOrder: [String] = ActiveLibraryIdsStore.decode(
    UserDefaults.standard.data(forKey: AppModel.Keys.startCategoryOrder)
  )
  /// Aktives Regal in der Home-Browse-Leiste (Kategorie-Key aus Appearance → Home).
  @Published var homeBrowseCategory: String = {
    let saved = UserDefaults.standard.string(forKey: Keys.homeBrowseCategory) ?? ""
    if ABSStartShelfLocalization.isHomeBrowseContinueCategory(saved) {
      return ABSStartShelfLocalization.homeBrowseContinueSectionID
    }
    if ABSStartShelfLocalization.isHomeBrowseRecentCategory(saved) {
      return ABSStartShelfLocalization.homeBrowseRecentSectionID
    }
    if !saved.isEmpty { return saved }
    return ABSStartShelfLocalization.homeBrowseContinueSectionID
  }()
  @Published var progressByItemId: [String: ABSUserMediaProgress] = [:]
  /// Audiobookshelf-User-ID der aktiven Session (Lesestand E-Books pro User).
  var sessionUserId: String = ""
  @Published var sessionUsername: String = ""
  @Published var sessionUserType: String = ""
  @Published private(set) var bookmarks: [ABSAudioBookmark] = []
  @Published var ebookReaderSession: EbookReaderPresentation?
  /// Vollbild-Player (UIKit-Overlay) sichtbar — der globale Fehler-Alert am Root läge darunter;
  /// Player und Reader zeigen `errorMessage` dann selbst an.
  /// Bewusst kein `@Published`: der Flip fällt genau auf den Start der Present-/Dismiss-Animation,
  /// und ein `objectWillChange` dort ließ jede Model-beobachtende View der App neu rendern (Ruckler).
  /// Nur der Fehler-Alert hängt daran — also nur bei offenem Fehler benachrichtigen.
  var isNowPlayingOverlayVisible = false {
    willSet {
      if newValue != isNowPlayingOverlayVisible, errorMessage != nil || sessionReauthRequested {
        objectWillChange.send()
      }
    }
  }

  /// Globaler Root-Alert nur, wenn kein Vollbild-Overlay (Player/Reader) darüber liegt.
  var showsRootErrorAlert: Bool {
    errorMessage != nil && !isNowPlayingOverlayVisible && ebookReaderSession == nil
  }

  /// Server lehnt die Session endgültig ab (auch `/auth/refresh`) — bis zur erneuten Anmeldung.
  @Published var isSessionExpired = false
  /// Anmelde-Sheet am Root angefordert (einmal je Ablauf; danach über Settings → Account).
  @Published var sessionReauthRequested = false
  /// Läuft, solange nach einem 401 geprüft wird, ob die Session wirklich abgelaufen ist.
  var sessionProbeTask: Task<Void, Never>?
  /// Während der Prüfung zurückgehaltene 401-Meldung — nur zeigen, wenn kein Anmelde-Sheet kommt.
  var deferredUnauthorizedMessage: String?

  /// Wie der Fehler-Alert: nicht unter Vollbild-Overlays oder dem Verbindungs-Alert präsentieren.
  var showsSessionReauthSheet: Bool {
    sessionReauthRequested && !isNowPlayingOverlayVisible && ebookReaderSession == nil
      && !showsServerConnectionConnectingOverlay
  }
  @Published var isPreparingEbook = false
  /// Debounce für `PATCH /api/me/progress` mit `ebookProgress` (Lese-Sync wie ABS-Web).
  private var ebookProgressSyncTask: Task<Void, Never>?
  private var pendingEbookProgressSync: (libraryItemId: String, fraction: Double)?
  private var lastSyncedEbookFractionByItemId: [String: Double] = [:]
  @Published var searchText: String = ""
  @Published var searchBooks: [ABSBook] = []
  @Published var podcastSearchText: String = ""
  @Published var podcastSearchBooks: [ABSBook] = []
  @Published var searchAuthors: [ABSSearchAuthorRow] = []
  @Published var searchNarrators: [ABSSearchNarratorRow] = []
  @Published var searchSeries: [ABSSearchSeriesRow] = []
  @Published var searchTags: [ABSSearchNamedCount] = []
  @Published var searchGenres: [ABSSearchNamedCount] = []
  /// Podcast-Tab Katalog-Suche (Shows + Episoden innerhalb der Podcast-Bibliothek).
  @Published var podcastLibrarySearchText: String = ""
  @Published var podcastLibrarySearchShows: [ABSBook] = []
  @Published var podcastLibrarySearchEpisodes: [ABSPodcastEpisodeListItem] = []
  /// Aktiver Streifen im Podcast-Tab (`__search__`, `__new__` oder Show-ID).
  @Published var podcastCatalogStripSectionId: String = PodcastCatalogStripSection.newEpisodes
  /// Server-Items-Filter für den Bücher-Katalog.
  @Published var activeLibraryFilter: String?
  /// Anzeige unter der Suche: wonach der Bücher-Katalog gefiltert ist.
  @Published var activeLibraryFilterSummary: String?
  @Published var libraryCatalogQuickFilter: LibraryCatalogQuickFilter?
  @Published var booksBrowseSection: BooksBrowseSection = .books
  /// Erhöhen → Bücher-Katalog-ScrollView springt nach oben (vor Sort/Filter-Reload auf Seite 0).
  @Published private(set) var libraryCatalogScrollToTopEpoch: Int = 0
  @Published private(set) var browseEbooks: [ABSBook] = []
  @Published private(set) var browseEbooksSupplementary: [ABSBook] = []
  /// Schnellfilter des eBooks-Tabs — lokal über die geladenen Listen, eigener Zustand
  /// (der Hörbuch-Filter lädt den Katalog neu).
  @Published var ebookCatalogQuickFilter: LibraryCatalogQuickFilter?
  @Published private(set) var browseEbooksLoading = false
  @Published private(set) var browseEbooksTotal = 0
  private var browseEbooksNextPage = 0
  /// Bibliothek, zu der `browseEbooks`/`browseEbooksSupplementary` gehören — Fokuswechsel verwirft die Listen.
  private var browseEbooksLibraryId: String?
  @Published private(set) var browseAuthors: [ABSLibraryAuthorListItem] = []
  @Published private(set) var browseNarrators: [ABSLibraryNarratorListItem] = []
  @Published private(set) var browseSeries: [ABSLibrarySeriesListItem] = []
  @Published private(set) var browseCollections: [ABSLibraryCollectionListItem] = []
  @Published private(set) var browseGenres: [BooksBrowseGenreListItem] = []
  private var browseGenresFetched: [BooksBrowseGenreListItem] = []
  @Published private(set) var browseTags: [BooksBrowseTagListItem] = []
  private var browseTagsFetched: [BooksBrowseTagListItem] = []
  @Published private(set) var browseTagsLoading = false
  /// Podcast-Tab: gecachte Nutzer-/Server-Präferenz (nicht erst nach `libraries`-Fetch).
  @Published var showPodcastsTab: Bool = AppModel.loadShowPodcastsTabCached() {
    didSet {
      UserDefaults.standard.set(showPodcastsTab, forKey: Keys.showPodcastsTab)
      if !showPodcastsTab, mainTab == .podcasts {
        mainTab = preferredFallbackMediaTab(excluding: .podcasts)
      }
      clampMediaCatalogKindIfNeeded()
    }
  }

  /// Audiobooks-Tab in der Tab-Leiste — aus Settings-Präferenz (nicht erst nach `libraries`-Fetch).
  @Published var showAudiobooksTab: Bool = AppModel.loadShowAudiobooksTabCached() {
    didSet {
      UserDefaults.standard.set(showAudiobooksTab, forKey: Keys.showAudiobooksTab)
      if !showAudiobooksTab, mainTab == .library {
        mainTab = preferredFallbackMediaTab(excluding: .library)
      }
      clampMediaCatalogKindIfNeeded()
    }
  }

  /// eBooks-Tab in der Tab-Leiste — aus der eigenen eBook-Primary (nicht erst nach `libraries`-Fetch).
  @Published var showEbooksTab: Bool = AppModel.loadShowEbooksTabCached() {
    didSet {
      UserDefaults.standard.set(showEbooksTab, forKey: Keys.showEbooksTab)
      if !showEbooksTab, mainTab == .ebooks {
        mainTab = preferredFallbackMediaTab(excluding: .ebooks)
      }
      clampMediaCatalogKindIfNeeded()
    }
  }
  @Published private(set) var browseCollectionBooksById: [String: [ABSBook]] = [:]
  @Published private(set) var browseAuthorsLoading = false
  @Published private(set) var browseNarratorsLoading = false
  @Published private(set) var browseSeriesLoading = false
  @Published private(set) var browseCollectionsLoading = false
  @Published private(set) var browseGenresLoading = false
  @Published private(set) var browseSeriesTotal = 0
  @Published private(set) var browseAuthorsTotal = 0
  @Published private(set) var browseCollectionsTotal = 0
  @Published private(set) var browseNarratorCoverItemIdByNarratorName: [String: String] = [:]
  /// Pro Tab eigener Navigationszustand (sonst zeigt z. B. Settings den Library-Autor).
  @Published var libraryEntityDetailNav: BooksEntityDetailNav?
  @Published var ebooksEntityDetailNav: BooksEntityDetailNav?
  @Published var homeEntityDetailNav: BooksEntityDetailNav?
  @Published var searchEntityDetailNav: BooksEntityDetailNav?
  @Published private(set) var entityDetailBooks: [ABSBook] = []
  @Published private(set) var entityDetailLoading = false
  @Published private(set) var entityDetailTotal = 0
  @Published private(set) var entityDetailDescription: String?
  @Published private(set) var entityDetailMetaReady = false
  @Published private(set) var entityDetailAuthorSeriesSections: [EntityDetailAuthorSeriesSection] = []
  @Published private(set) var entityDetailAuthorStandaloneBooks: [ABSBook] = []
  private var entityDetailNavKey: String?
  private var entityDetailPage = 0
  private var entityDetailUsesLibraryItemFilter = false

  @Published var browseAuthorsSortField: BooksBrowseAuthorsSortField = AppModel.initialBrowseAuthorsSort.field {
    didSet { UserDefaults.standard.set(browseAuthorsSortField.rawValue, forKey: Keys.browseAuthorsSortField) }
  }
  @Published var browseAuthorsSortDescending: Bool = AppModel.initialBrowseAuthorsSort.descending {
    didSet { UserDefaults.standard.set(browseAuthorsSortDescending, forKey: Keys.browseAuthorsSortDescending) }
  }
  @Published var browseNarratorsSortField: BooksBrowseNarratorsSortField = AppModel.initialBrowseNarratorsSort.field {
    didSet { UserDefaults.standard.set(browseNarratorsSortField.rawValue, forKey: Keys.browseNarratorsSortField) }
  }
  @Published var browseNarratorsSortDescending: Bool = AppModel.initialBrowseNarratorsSort.descending {
    didSet { UserDefaults.standard.set(browseNarratorsSortDescending, forKey: Keys.browseNarratorsSortDescending) }
  }
  @Published var browseSeriesSortField: BooksBrowseSeriesSortField = AppModel.initialBrowseSeriesSort.field {
    didSet { UserDefaults.standard.set(browseSeriesSortField.rawValue, forKey: Keys.browseSeriesSortField) }
  }
  @Published var browseSeriesSortDescending: Bool = AppModel.initialBrowseSeriesSort.descending {
    didSet { UserDefaults.standard.set(browseSeriesSortDescending, forKey: Keys.browseSeriesSortDescending) }
  }
  @Published var browseCollectionsSortField: BooksBrowseCollectionsSortField =
    AppModel.initialBrowseCollectionsSort.field
  {
    didSet {
      UserDefaults.standard.set(browseCollectionsSortField.rawValue, forKey: Keys.browseCollectionsSortField)
    }
  }
  @Published var browseCollectionsSortDescending: Bool = AppModel.initialBrowseCollectionsSort.descending {
    didSet {
      UserDefaults.standard.set(browseCollectionsSortDescending, forKey: Keys.browseCollectionsSortDescending)
    }
  }
  @Published var browseGenresSortField: BooksBrowseFacetSortField = AppModel.initialBrowseGenresSort.field {
    didSet { UserDefaults.standard.set(browseGenresSortField.rawValue, forKey: Keys.browseGenresSortField) }
  }
  @Published var browseGenresSortDescending: Bool = AppModel.initialBrowseGenresSort.descending {
    didSet { UserDefaults.standard.set(browseGenresSortDescending, forKey: Keys.browseGenresSortDescending) }
  }
  @Published var browseTagsSortField: BooksBrowseFacetSortField = AppModel.initialBrowseTagsSort.field {
    didSet { UserDefaults.standard.set(browseTagsSortField.rawValue, forKey: Keys.browseTagsSortField) }
  }
  @Published var browseTagsSortDescending: Bool = AppModel.initialBrowseTagsSort.descending {
    didSet { UserDefaults.standard.set(browseTagsSortDescending, forKey: Keys.browseTagsSortDescending) }
  }

  @Published var mainTab: MainTab = .start
  @Published var mediaCatalogKind: MediaCatalogKind = .audiobooks
  /// Öffnen (`true`) / Schließen (`false`) des Vollbild-Players. Bewusst Subject statt `@Published`-
  /// Zähler: ein `objectWillChange` genau zum Animationsstart ließ jede Model-beobachtende View der App
  /// neu rendern — das Ein-/Ausfahren ruckelte.
  let nowPlayingSheetRequests = PassthroughSubject<Bool, Never>()
  /// Am Titelende: Der große Player bleibt offen, bis feststeht, ob ein nächster Titel startet.
  private var continuesAfterTitleEnd = false
  /// Feuert, **nachdem** die UIKit-Dismiss-Animation durch ist. Aufräumarbeiten an den
  /// Katalog-ScrollViews hängen hieran — während der Animation kosten sie Frames und
  /// lassen die Inhalte dahinter sichtbar springen. Subject statt `@Published`: sonst rendert
  /// jede Model-beobachtende View (Home-Regale samt SwiftData-Lookups) neu (~150 ms Main-Thread).
  let nowPlayingSheetDismissCompleted = PassthroughSubject<Void, Never>()
  @Published var isLoadingLibrary = false
  /// Eigener Lade-Status der Suche — `isLoadingLibrary` gehört dem Katalog-Reload (sonst setzt eine
  /// abgebrochene Suche den Katalog-Spinner mitten im Laden zurück).
  @Published private(set) var isSearchingBooks = false
  /// Podcast-Suche im Search-Tab — getrennt von `isLoadingPodcasts` (Katalog-Ladeflag).
  @Published private(set) var isSearchingPodcasts = false
  @Published var isLoadingPodcasts = false
  @Published var errorMessage: String? {
    didSet {
      guard let message = errorMessage, AbstandErrorFilter.isBenignCancellationMessage(message) else {
        return
      }
      errorMessage = nil
    }
  }
  @Published private(set) var isServerAdmin = false
  /// Sammlungen bearbeiten bzw. löschen (Server-Rechte `update`/`delete`).
  @Published private(set) var canUpdateLibrary = false
  @Published private(set) var canDeleteLibrary = false
  /// Dateien in vorhandene Titelordner legen (Server-Rechte `upload` und `update`).
  @Published private(set) var canUploadToLibrary = false
  @Published private(set) var isServerRoot = false
  @Published private(set) var serverSettings: ABSServerSettings?
  /// Aktive/kürzliche M4B-Konvertierungen (Settings → Server → Convert to M4B).
  @Published private(set) var m4bEncodeJobs: [ServerM4BEncodeJob] = []
  /// Live-% nur hier — Book Detail beobachtet das nicht und flackert nicht.
  let m4bEncodeProgressStore = M4BEncodeProgressStore()
  private var m4bEncodePollTask: Task<Void, Never>?
  private let m4bAdminSocket = ABSAdminSocketClient()
  private var m4bSocketBound = false
  /// Anzeige-Stand: `serverListeningStats` plus Hörzeit, die der Server noch nicht hat (`AppModelOffline`).
  @Published var listeningStats: ABSListeningStatsResponse?
  var serverListeningStats: ABSListeningStatsResponse? { didSet { refreshDisplayedListeningStats() } }
  /// Gehörte, noch nicht übertragene Sekunden.
  @Published var unsentListeningSeconds = 0
  var lastOfflineAchievementsRebuild: Date?
  @Published private(set) var listeningStatsFetchedAt: Date?
  @Published private(set) var listeningStatsLoading = false
  /// Stats-Level-Achievements: zuerst leer/Cache, danach asynchron aus Stats + Fortschritt.
  @Published private(set) var listeningAchievementsSnapshot: ListeningAchievementsSnapshot = .empty
  private var listeningAchievementsRebuildTask: Task<Void, Never>?
  /// Drosselung der stillen Stats-Auffrischung beim Erscheinen der Startseite.
  private var lastHomeListeningStatsRefreshAttempt: Date?

  /// Erhöhen nach `clearCoverImageCache()`, damit `CoverImageView` neu lädt.
  @Published var coverImageCacheRevision = 0
  @Published var downloadedItemIds: Set<String> = []
  /// Anzeige-Metadaten für laufende/wartende Downloads — wird beim Download-Start gefüllt,
  /// damit der Download-Manager (Settings) Titel/Show zeigt, BEVOR das Manifest geschrieben ist.
  /// Besonders wichtig für Podcast-Folgen, deren In-Memory-Katalog oft leer ist (Relaunch, BG-Download).
  @Published var pendingDownloadCatalog: [String: DownloadCatalogEntry] = [:]
  /// Begonnene, noch nicht fertige Downloads aller Accounts (siehe `AppModelDownloads`).
  @Published var unfinishedDownloads: [UnfinishedDownload] = UnfinishedDownload.load()
  /// Letzter automatischer Fortsetzungsversuch je Titel — verhindert Schleifen bei Serverfehlern.
  var lastAutomaticDownloadAttempt: [String: Date] = [:]
  /// Aus `download.json` gebaute Stubs für Offline-Katalog und Download-UI.
  @Published private(set) var downloadedShelfBooks: [ABSBook] = []
  /// Re-Entry-Guard für `refreshDownloadedShelfFromManifests` — verhindert redundante Manifest-Scans
  /// beim Start (Pfadmonitor + Deferred-Restore + `loadStartDashboard` feuern oft gleichzeitig).
  private var isRefreshingDownloadedShelves = false
  /// O(1)-Lookup: Library-Item-ID → Storage-ID (inkl. Podcast `li-ep`).
  private var downloadStorageIdByLibraryItemId: [String: String] = [:]
  /// Cache für Offline-/Downloaded-Library-Liste (vermeidet Merge+Disk je Body-Pass).
  private var cachedDownloadedAudiobooksFullMetadata: [ABSBook]?
  private var cachedDownloadedAudiobooksFullMetadataToken: Int = 0
  private var downloadedAudiobooksFullMetadataGeneration: Int = 0
  @Published private(set) var isNetworkReachable = true
  /// `true`, wenn die aktive Route Wi‑Fi (oder Ethernet) nutzt und erreichbar ist — für Smart-Download nur im WLAN.
  @Published private(set) var networkUsesUnmeteredLAN: Bool = false
  /// Nach 3 Minuten Wiedergabe im WLAN: aktuellen Titel (Hörbuch oder Podcast) automatisch herunterladen.
  /// Akzentfarbe der App (Tabs, Buttons, Highlights) — Einstellungen → Appearance.
  @Published private(set) var appearanceAccentColor: Color = AppTheme.defaultAccent

  /// Akzent aus ColorPicker / Settings — Side-Effects zentral (nicht in `@Published`-`didSet`).
  func setAppearanceAccentColor(_ color: Color) {
    guard !suppressAppearanceAccentSideEffects else {
      appearanceAccentColor = color
      AppTheme.applyAccent(color)
      return
    }
    guard !AppearanceStore.accentColorsEqual(color, appearanceAccentColor) else { return }
    appearanceAccentColor = color
    AppearanceStore.persistAccentColor(
      color,
      slot: AppearanceStore.currentAccentSlot(
        mode: appearanceMode, system: lastSystemColorScheme))
    AppTheme.applyAccent(color)
    applyResolvedPalette()
    player.refreshMiniPlayerBarFillForAppearance()
    appearanceThemeRevision += 1
  }

  /// Dark / Sepia-Light / System — Standard Dark.
  @Published var appearanceMode: AppearanceMode = AppearanceMode.load() {
    didSet {
      guard appearanceMode != oldValue else { return }
      guard !suppressAppearanceAccentSideEffects else { return }
      appearanceMode.persist()
      reapplyAppearance(systemColorScheme: lastSystemColorScheme, previousMode: oldValue)
    }
  }

  /// Library-Zeilen: kompakte Zeile oder große Cover-Karte (Continue-Hero-Stil ohne Play-Pille).
  @Published var libraryBookCardStyle: LibraryBookCardStyle = LibraryBookCardStyle.load() {
    didSet {
      guard libraryBookCardStyle != oldValue else { return }
      libraryBookCardStyle.persist()
    }
  }

  /// Podcast-Episoden: kompakte Zeile oder Cover-Karte (eigenes Setting, unabhängig von Büchern).
  @Published var libraryPodcastCardStyle: LibraryPodcastCardStyle = LibraryPodcastCardStyle.load() {
    didSet {
      guard libraryPodcastCardStyle != oldValue else { return }
      libraryPodcastCardStyle.persist()
    }
  }

  /// Standard-Zielsprache für Teleprompter-Übersetzung (Quelle = Buch-/Transkriptsprache).
  @Published var translationTargetLanguageCode: String = TranslationTargetLanguage.load() {
    didSet {
      let normalized = TranslationTargetLanguage.normalized(translationTargetLanguageCode)
      if normalized != translationTargetLanguageCode {
        translationTargetLanguageCode = normalized
        return
      }
      guard translationTargetLanguageCode != oldValue else { return }
      TranslationTargetLanguage.persist(translationTargetLanguageCode)
    }
  }

  /// Einmal hochzählen nach Paletten- + Akzent-Wechsel — SwiftUI/`.tint` hängen daran (kein Full-UI-Reset).
  @Published private(set) var appearanceThemeRevision = 0

  /// Aktuelle UI-Palette für SwiftUI (`AppTheme.*` allein triggert keine Updates in NavigationLink-Labels).
  @Published private(set) var appearancePalette: AppColorPalette = AppColorPalette.derived(
    from: AppTheme.defaultAccent, isDarkLike: true)

  private var lastSystemColorScheme: ColorScheme = .dark
  private var suppressAppearanceAccentSideEffects = false

  var appearanceAccentMatchesDefault: Bool {
    let slot = AppearanceStore.currentAccentSlot(
      mode: appearanceMode, system: lastSystemColorScheme)
    return AppearanceStore.accentColorsEqual(appearanceAccentColor, slot.defaultAccent)
  }

  /// Für `.preferredColorScheme` am Root; bei `.system` → `nil`.
  var preferredSwiftUIColorScheme: ColorScheme? {
    switch appearanceMode {
    case .dark: return .dark
    case .light: return .light
    case .system: return nil
    }
  }

  /// Toolbar / Sheets: aufgelöstes Hell-Dunkel (Sepia zählt als `.light`).
  var resolvedInterfaceColorScheme: ColorScheme {
    switch appearanceMode {
    case .dark: return .dark
    case .light: return .light
    case .system: return lastSystemColorScheme
    }
  }

  func resetAppearanceAccentToDefault() {
    let slot = AppearanceStore.currentAccentSlot(
      mode: appearanceMode, system: lastSystemColorScheme)
    setAppearanceAccentColor(slot.defaultAccent)
  }

  /// Palette, Akzent pro Slot und UIKit-Chrome — ein Einstieg statt verstreuter Listener.
  func reapplyAppearance(systemColorScheme: ColorScheme, previousMode: AppearanceMode? = nil) {
    if let previousMode {
      let slot = AppearanceStore.currentAccentSlot(mode: previousMode, system: lastSystemColorScheme)
      AppearanceStore.persistAccentColor(appearanceAccentColor, slot: slot)
    } else if appearanceMode == .system {
      let oldSlot = AppearanceStore.currentAccentSlot(mode: .system, system: lastSystemColorScheme)
      let newSlot = AppearanceStore.currentAccentSlot(mode: .system, system: systemColorScheme)
      if oldSlot != newSlot {
        AppearanceStore.persistAccentColor(appearanceAccentColor, slot: oldSlot)
      }
    }

    lastSystemColorScheme = systemColorScheme

    applyAppearanceAccentForCurrentSlot()
    applyResolvedPalette()
    player.refreshMiniPlayerBarFillForAppearance()
    appearanceThemeRevision += 1
  }

  /// Palette aus Modus + aktueller Akzentfarbe (Hintergrund leicht getönt).
  private func applyResolvedPalette() {
    let palette = AppColorPalette.palette(
      for: appearanceMode,
      system: lastSystemColorScheme,
      accent: appearanceAccentColor
    )
    if AppTheme.palette != palette {
      AppTheme.applyPalette(palette)
    }
    appearancePalette = palette
  }

  private func applyAppearanceAccentForCurrentSlot() {
    let slot = AppearanceStore.currentAccentSlot(
      mode: appearanceMode, system: lastSystemColorScheme)
    let loaded = AppearanceStore.loadAccentColor(slot: slot)
    suppressAppearanceAccentSideEffects = true
    appearanceAccentColor = loaded
    suppressAppearanceAccentSideEffects = false
    AppTheme.applyAccent(loaded)
  }

  @Published var smartDownloadOnWiFi: Bool = AppModel.initialSmartDownloadOnWiFi() {
    didSet { UserDefaults.standard.set(smartDownloadOnWiFi, forKey: Keys.smartDlAutoWifi) }
  }
  @Published var preloadUpcomingCount: Int = UserDefaults.standard.integer(forKey: Keys.preloadUpcomingCount) {
    didSet { UserDefaults.standard.set(preloadUpcomingCount, forKey: Keys.preloadUpcomingCount) }
  }
  @Published var continueWithNextInSeries: Bool =
    UserDefaults.standard.object(forKey: Keys.continueNextInSeries) as? Bool ?? true
  {
    didSet { UserDefaults.standard.set(continueWithNextInSeries, forKey: Keys.continueNextInSeries) }
  }
  @Published var continueWithNextEpisode: Bool =
    UserDefaults.standard.object(forKey: Keys.continueNextEpisode) as? Bool ?? true
  {
    didSet { UserDefaults.standard.set(continueWithNextEpisode, forKey: Keys.continueNextEpisode) }
  }
  /// Read-Along-Transkripte für heruntergeladene Bücher im Vordergrund vorproduzieren.
  /// Standard an: ohne Vorproduktion finden Read Along und Teleprompter meist kein Transkript.
  @Published var readAlongPrefetchEnabled: Bool =
    UserDefaults.standard.object(forKey: Keys.readAlongPrefetch) as? Bool ?? true
  {
    didSet {
      UserDefaults.standard.set(readAlongPrefetchEnabled, forKey: Keys.readAlongPrefetch)
      guard oldValue != readAlongPrefetchEnabled else { return }
      transcriptPrefetcher.setEnabled(readAlongPrefetchEnabled)
    }
  }
  /// Fertige Transkripte als Untertitel-Datei in die Hörbuchordner auf dem Server legen.
  /// Standard aus: Die App schreibt nur nach ausdrücklicher Zustimmung in fremde Ordner.
  @Published var shareTranscriptsEnabled: Bool = UserDefaults.standard.bool(forKey: Keys.shareTranscripts) {
    didSet {
      UserDefaults.standard.set(shareTranscriptsEnabled, forKey: Keys.shareTranscripts)
      guard oldValue != shareTranscriptsEnabled else { return }
      transcriptPrefetcher.sharing.reset()
      if shareTranscriptsEnabled { transcriptPrefetcher.restart() }
    }
  }
  let transcriptPrefetcher = PlayerTranscriptPrefetcher()
  private let continueWidgetPublisher = ContinueWidgetPublisher()
  /// Lokale Downloads entfernen, sobald Hörbuch oder Podcast-Folge als fertig markiert ist.
  @Published var smartDownloadRemoveWhenFinished: Bool = AppModel.initialSmartDownloadRemoveWhenFinished() {
    didSet {
      UserDefaults.standard.set(smartDownloadRemoveWhenFinished, forKey: Keys.smartDlRemoveWhenFinished)
    }
  }
  /// Normale Tab-Struktur bleibt erhalten (persistiert), nur Inhalte auf Downloads eingeschränkt.
  /// Fortschritt beim Deaktivieren an den Server senden.
  @Published var offlineHomeMode: Bool = AppModel.initialOfflineHomeMode() {
    didSet {
      UserDefaults.standard.set(offlineHomeMode, forKey: Keys.offlineHomeMode)
      guard !suppressOfflineModeSideEffects else { return }
      guard oldValue != offlineHomeMode else { return }
      if offlineHomeMode {
        offlineHomeModeAuto = false
        scheduleOfflineModeTransition(entering: true)
      } else {
        offlineHomeModeAuto = false
        scheduleOfflineModeTransition(entering: false)
      }
    }
  }
  /// Nach fehlgeschlagenem Start-`bootstrap`: gleiche Oberfläche wie manueller Offline-Modus, ohne UserDefaults.
  @Published var offlineHomeModeAuto = false
  /// Leave läuft — Settings/Home sollen keine parallelen Reloads starten.
  @Published private(set) var isLeavingOfflineMode = false

  @Published var openPlayerWhenStartPlaying: Bool = AppModel.initialOpenPlayerWhenStartPlaying() {
    didSet {
      UserDefaults.standard.set(openPlayerWhenStartPlaying, forKey: Keys.openPlayerWhenStartPlaying)
    }
  }

  /// Normale Tab-Struktur, aber alle Inhalte auf heruntergeladene Titel eingeschränkt
  /// (manuell oder automatisch nach Start ohne Server).
  var offlineHomeUIActive: Bool { offlineHomeMode || offlineHomeModeAuto }

  /// Kein `/authorize`, PATCH, Katalog-Reload o. Ä. — nur lokaler Cache und Downloads.
  var mayUseServerNetwork: Bool { !offlineHomeUIActive }

  /// Fortschritt und „Fertig“ nur lokal; Server beim Verlassen des Offline-Modus (`syncOfflineProgressToServer`).
  private var defersProgressSyncToServer: Bool {
    !mayUseServerNetwork || !isNetworkReachable
  }

  @Published var isServerReachable = false {
    didSet { serverReachabilityDidChange(from: oldValue) }
  }
  /// Server hat mehrfach nicht geantwortet (anders als z. B. eine abgelaufene Anmeldung).
  @Published var isServerSilent = false
  @Published var isCheckingServer = false
  var serverWatch = ServerWatch()
  var serverWatchTask: Task<Void, Never>?
  var serverWatchGeneration = 0
  var isCheckingServerAfterFailure = false
  @Published private(set) var isServerConnectionProbeInProgress = false
  /// App-Start (Bootstrap): Verbindungs-Alert bis Floating Bar bereit (oder kein Resume).
  @Published var isAppBootstrapInProgress = false
  /// Lokaler Home-Snapshot, Fortschritt und beide Continue-Regale werden gemeinsam zusammengeführt.
  @Published private(set) var isHomeContinueRestoreInProgress = false
  /// Nutzer hat „Go offline“ während Bootstrap — laufenden Server-Sync abbrechen.
  var bootstrapSupersededByOffline = false
  /// Nach Bootstrap: Tab-Inhalte im Hintergrund vorbauen (kein Erstaufbau beim Tab-Wechsel).
  @Published var shouldPrewarmSecondaryTabs = false
  /// Erhöht nach Account-Wechsel — Tab-Views und Toolbars invalidieren.
  @Published var accountSessionEpoch: UInt = 0
  /// Account-Wechsel: gestaffelte Katalog-Reloads überspringen (sofortiger Reload folgt).
  var suppressDeferredWorkAfterBootstrap = false

  /// System-Alert während App-Bootstrap (Server-Verbindung + Launch-UI).
  /// Nur ohne verwendbaren Cache: mit gecachten Regalen ist Home bereits bedienbar — ein modaler
  /// „Connecting“-Alert bis zur fertigen Floating Bar würde den Cache-First-Start wieder zunichtemachen.
  /// „Go offline“ bleibt in dem Fall über den Home-Toolbar-Button erreichbar.
  var showsServerConnectionConnectingOverlay: Bool {
    isLoggedIn && !offlineHomeUIActive && isAppBootstrapInProgress
      && startShelves.isEmpty && !hasCachedBootstrapContent
  }

  @Published var showOfflineModeConfirmation = false

  /// Offline-Modus nur nach Bestätigung (Toolbar / Einstellungen).
  func requestEnterOfflineHomeMode() {
    guard !offlineHomeUIActive else { return }
    showOfflineModeConfirmation = true
  }

  func confirmEnterOfflineHomeMode() {
    showOfflineModeConfirmation = false
    guard !offlineHomeMode else { return }
    offlineHomeMode = true
  }

  func cancelEnterOfflineHomeModeConfirmation() {
    showOfflineModeConfirmation = false
  }

  /// Verbindungs-Alert / Toolbar: Bootstrap abbrechen und manuell offline starten.
  func goOfflineDuringBootstrap() {
    guard !offlineHomeUIActive else { return }
    guard isAppBootstrapInProgress || isServerConnectionProbeInProgress else {
      requestEnterOfflineHomeMode()
      return
    }
    bootstrapSupersededByOffline = true
    isAppBootstrapInProgress = false
    isServerConnectionProbeInProgress = false
    cancelDeferredBootstrapWork()
    isServerReachable = false
    // `offlineHomeMode = true` → `scheduleOfflineModeTransition(entering:)` (Cancel + Prepare + Home).
    offlineHomeMode = true
  }

  /// Home-Toolbar: statischer Offline-/Online-Schalter.
  func homeGoOfflineToolbarTapped() {
    if offlineHomeUIActive {
      exitOfflineHomeUI()
      return
    }
    if isAppBootstrapInProgress || isServerConnectionProbeInProgress {
      goOfflineDuringBootstrap()
      return
    }
    requestEnterOfflineHomeMode()
  }

  var visibleMediaCatalogKinds: [MediaCatalogKind] {
    var kinds: [MediaCatalogKind] = []
    if showAudiobooksTab, selectedBooksLibrary != nil {
      kinds.append(.audiobooks)
    }
    if showPodcastsTab, selectedPodcastLibrary != nil {
      kinds.append(.podcasts)
    }
    return kinds
  }

  func clampMediaCatalogKindIfNeeded() {
    if mainTab == .library, !showAudiobooksTab {
      mainTab = preferredFallbackMediaTab(excluding: .library)
      return
    }
    // eBooks-Tab hat eine eigene Primary — Sichtbarkeit nur über `showEbooksTab`.
    if mainTab == .ebooks, !showEbooksTab {
      mainTab = preferredFallbackMediaTab(excluding: .ebooks)
      return
    }
    if mainTab == .podcasts, !showPodcastsTab {
      mainTab = preferredFallbackMediaTab(excluding: .podcasts)
      return
    }
    let visibleKinds = visibleMediaCatalogKinds
    guard !visibleKinds.contains(mediaCatalogKind) else { return }
    mediaCatalogKind = visibleKinds.first ?? .audiobooks
    if visibleKinds.isEmpty, mainTab == .library || mainTab == .podcasts {
      mainTab = .start
    }
  }

  private func preferredFallbackMediaTab(excluding tab: MainTab) -> MainTab {
    if tab != .library, showAudiobooksTab {
      mediaCatalogKind = .audiobooks
      return .library
    }
    // Reihenfolge wie in der Tab-Leiste: Audiobooks, eBooks, Podcasts.
    if tab != .ebooks, showEbooksTab {
      mediaCatalogKind = .audiobooks
      return .ebooks
    }
    if tab != .podcasts, showPodcastsTab {
      mediaCatalogKind = .podcasts
      return .podcasts
    }
    return .start
  }

  func navigateToMedia(_ kind: MediaCatalogKind) {
    guard visibleMediaCatalogKinds.contains(kind) else {
      clampMediaCatalogKindIfNeeded()
      return
    }
    mediaCatalogKind = kind
    switch kind {
    case .audiobooks:
      mainTab = .library
    case .podcasts:
      mainTab = .podcasts
    }
  }

  func probeServerConnectionIfNeeded() async {
    guard !isAppBootstrapInProgress, !isDeferredBootstrapNetworkRefreshInProgress else { return }
    guard mayUseServerNetwork, isNetworkReachable else { return }
    if isServerReachable, client != nil { return }
    await probeServerConnection()
  }

  /// Kurzer `/authorize`, ob der Audiobookshelf-Server erreichbar ist.
  func probeServerConnection() async {
    guard mayUseServerNetwork else {
      isServerReachable = false
      return
    }
    guard isNetworkReachable,
      ABSAPIClient.normalizeServerURL(serverURL) != nil,
      !token.isEmpty
    else {
      isServerReachable = false
      return
    }
    isServerConnectionProbeInProgress = true
    defer { isServerConnectionProbeInProgress = false }
    restoreServerClientIfNeeded()
    guard let c = client else {
      isServerReachable = false
      return
    }
    let epoch = accountSessionEpoch
    authorizeApplyGeneration &+= 1
    let authorizeGeneration = authorizeApplyGeneration
    do {
      let auth = try await c.authorize()
      guard accountSessionEpoch == epoch,
        authorizeApplyGeneration == authorizeGeneration,
        mayUseServerNetwork
      else { return }
      applyAuthorizeSession(auth)
      let t = auth.user.token
      if refreshToken.isEmpty, !t.isEmpty {
        token = t
        UserDefaults.standard.set(t, forKey: Keys.token)
        await c.setToken(t)
      }
      isServerReachable = true
    } catch {
      isServerReachable = false
    }
  }

  /// Offline-Home beenden (Navbar auf Home); synchronisiert Fortschritt, wenn manuell aktiv war.
  func exitOfflineHomeUI() {
    if offlineHomeMode {
      offlineHomeMode = false
    } else if offlineHomeModeAuto {
      offlineHomeModeAuto = false
      scheduleOfflineModeTransition(entering: false)
    }
  }

  /// Serialisiert Offline↔Online: eine laufende Transition, Generation nach jedem `await`.
  func scheduleOfflineModeTransition(entering: Bool) {
    offlineModeGeneration &+= 1
    let generation = offlineModeGeneration
    modeTransitionTask?.cancel()
    if entering {
      cancelDeferredBootstrapWork()
      isLeavingOfflineMode = false
      shouldPrewarmSecondaryTabs = false
      modeTransitionTask = Task { @MainActor [weak self] in
        guard let self, !Task.isCancelled else { return }
        await self.prepareForOfflineHomeMode()
        guard self.offlineModeGeneration == generation, self.offlineHomeUIActive else { return }
        await self.loadStartDashboard(force: true)
        guard self.offlineModeGeneration == generation, self.offlineHomeUIActive else { return }
        await self.reloadLibraryViewsForModeTransition()
      }
    } else {
      isLeavingOfflineMode = true
      modeTransitionTask = Task { @MainActor [weak self] in
        defer {
          if self?.offlineModeGeneration == generation {
            self?.isLeavingOfflineMode = false
            // Reachable-Edge während Leave wurde übersprungen — Pending Flags nachziehen.
            self?.schedulePendingPostOfflineModeRetriesIfNeeded()
          }
        }
        guard let self, !Task.isCancelled else { return }
        await self.finishLeavingOfflineHomeMode(generation: generation)
      }
    }
  }

  /// Nach Offline-Modus: Client, Fortschritt, Bibliotheken für Settings, Home.
  /// Katalog + Continue Listening nicht hinter dem Progress-Sync blockieren — sonst bleiben
  /// Library/Continue auf dem Offline-Stand, bis alle PATCHes durch sind (oder hängen).
  private func finishLeavingOfflineHomeMode(generation: UInt) async {
    guard offlineModeGeneration == generation, !offlineHomeUIActive else { return }
    restoreServerClientIfNeeded()
    ensureLocalProgressLoaded()
    await probeServerConnection()
    guard offlineModeGeneration == generation, !offlineHomeUIActive, mayUseServerNetwork else { return }
    persistHomeShelvesSnapshot()

    // Progress-Sync fire-and-forget: Leave/UI-Refresh darf nicht auf PATCHes warten.
    Task { @MainActor [weak self] in
      guard let self else { return }
      let progressOk = await self.syncOfflineProgressToServer()
      guard self.offlineModeGeneration == generation, !self.offlineHomeUIActive else { return }
      if !progressOk { self.pendingPostOfflineModeProgressSync = true }
    }
    schedulePendingBookmarkFlushIfNeeded()

    let catalogOk = await reloadSettingsTab(reloadCatalogs: true)
    guard offlineModeGeneration == generation, !offlineHomeUIActive else { return }
    if !catalogOk { pendingPostOfflineModeCatalogReload = true }

    // Offline-Continue (nur Downloads) muss ersetzt werden — Merge behält den Offline-Stand.
    await loadStartDashboard(force: true, replaceContinueShelves: true)
    guard offlineModeGeneration == generation, !offlineHomeUIActive else { return }
    await reloadLibraryViewsForModeTransition()
  }

  /// Pending Offline→Online-Retries, wenn der Path-Monitor-Edge während `isLeavingOfflineMode` verpasst wurde.
  private func schedulePendingPostOfflineModeRetriesIfNeeded() {
    guard !offlineHomeUIActive, !isLeavingOfflineMode, isNetworkReachable, mayUseServerNetwork else { return }
    schedulePendingBookmarkFlushIfNeeded()
    guard pendingPostOfflineModeProgressSync || pendingPostOfflineModeCatalogReload else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      guard !self.offlineHomeUIActive, !self.isLeavingOfflineMode, self.isNetworkReachable else { return }
      if self.pendingPostOfflineModeProgressSync {
        let ok = await self.syncOfflineProgressToServer()
        if ok { self.pendingPostOfflineModeProgressSync = false }
      }
      if self.pendingPostOfflineModeCatalogReload {
        let ok = await self.reloadSettingsTab(reloadCatalogs: true)
        if ok {
          self.pendingPostOfflineModeCatalogReload = false
          await self.reloadLibraryViewsForModeTransition()
        }
      }
      await self.loadStartDashboard(force: true, replaceContinueShelves: true)
    }
  }

  /// Nach Online-/Offline-Wechsel: Browse-Listen + eBooks einmal neu laden — sonst zeigen sie per Guard in
  /// `loadBrowseX(force:)` weiter den Stand des vorherigen Modus (Arrays werden beim Moduswechsel nicht
  /// geleert, `!force, !array.isEmpty` überspringt den Reload). Bücher/Podcast-Katalog laufen bereits über
  /// `reloadSettingsTab(reloadCatalogs:)` beim Verlassen des Offline-Modus — hier nicht doppeln.
  func reloadLibraryViewsForModeTransition() async {
    async let authors: Void = loadBrowseAuthors(force: true)
    async let narrators: Void = loadBrowseNarrators(force: true)
    async let series: Void = loadBrowseSeries(force: true)
    async let collections: Void = loadBrowseCollections(force: true)
    async let genres: Void = loadBrowseGenres(force: true)
    async let tags: Void = loadBrowseTags(force: true)
    _ = await (authors, narrators, series, collections, genres, tags)
  }

  /// Mini-Player: Session aus Server-Fortschritt / `item`-Laden; UI kann sofort Skelett zeigen.
  @Published var isRestoringLaunchPlayback = false
  /// `play` / `playPodcastEpisode`: Item- oder Stream-Session wird aufgebaut, noch kein `activeBook`.
  @Published private(set) var isPreparingPlayback = false

  /// Verbindung prüfen / Wiedergabe vorbereiten — Now Playing und Floating Bar zeigen „Loading…“ bis `activeBook`.
  var isPlayerConnectionLoading: Bool {
    isRestoringLaunchPlayback || isPreparingPlayback
  }

  var token: String = UserDefaults.standard.string(forKey: Keys.token) ?? ""
  /// Refresh-Token der aktiven Session; leer = Legacy-Session ohne Ablauf/Refresh.
  var refreshToken: String = UserDefaults.standard.string(forKey: Keys.refreshToken) ?? ""

  /// Gespeicherte Accounts für schnellen Wechsel ohne erneute Passwort-Eingabe.
  var lastNetworkSignature: String?
  @Published var storedAccounts: [ABSStoredAccount] = []
  @Published var activeAccountKey: String?
  @Published var isSwitchingAccount = false

  let player = PlaybackController()
  let downloads = DownloadManager()
  /// Playlists samt Durchspielen — eigenes Objekt, damit Änderungen nicht die ganze App neu zeichnen.
  private(set) lazy var playlists = PlaylistStore(model: self)
  private(set) lazy var upNext = UpNextStore(model: self)
  private(set) lazy var sleepAutomation = SleepTimerAutomation(model: self)
  /// Stand, für den die nächsten Titel schon vorab geladen wurden.
  var upcomingPreloadSignature: String?
  var upcomingPreloadPlayingSince: Date?
  /// Nur Player-Chrome — entkoppelt `tabViewBottomAccessory` von übrigen `@Published`-Feldern in `AppModel`.
  let floatingChrome = FloatingPlayerChromeController()

  /// Zusatz für `ScrollView`-Inhalt, damit `tabViewBottomAccessory` die letzten Zeilen nicht verdeckt.
  /// Auch offline sichtbar — der Mini-Player bleibt im Offline-Modus wie online erhalten.
  var nowPlayingAccessoryScrollBottomInset: CGFloat {
    guard floatingChrome.gate.chromeVisible else { return 0 }
    return 56
  }

  var cancellables = Set<AnyCancellable>()

  var client: ABSAPIClient?
  static let libraryCatalogPageLimit = 80

  /// Temporäre Debug-Logger für White-View-Diagnose (In-Memory, exportierbar).
  private static let debugLog = DebugLogCollector.shared
  /// Tag-Buchzähler: begrenzte Parallelität — `ABSAPIClient` ist ein Actor.
  private static let browseFacetNetworkConcurrency = 4
  var libraryPage = 0
  var libraryTotal = 0
  private var browseAuthorsNextPage = 0
  private var browseSeriesNextPage = 0
  private var browseNarratorsFetched: [ABSLibraryNarratorListItem] = []
  private var browseCollectionsFetched: [ABSLibraryCollectionListItem] = []
  private var podcastLibraryPage = 0
  private var podcastLibraryTotal = 0
  /// Solange `true`, lädt „Mehr“ über `/recent-episodes`. Nach Fallback über Podcast-Shows ist Pagination aus.
  private var podcastEpisodesPagingFromRecentAPI = true
  /// Verhindert, dass ein verzögertes `item(id:expanded:)` eine neue Sendungswahl überschreibt.
  private var podcastShowEpisodesLoadSerial = 0
  /// Entkoppelt Sort-Menü von schnellen `@Published`-Updates während des Reloads.
  var podcastCatalogSortReloadTask: Task<Void, Never>?
  var booksToolbarSortReloadTask: Task<Void, Never>?
  var searchTask: Task<Void, Never>?
  var podcastSearchTask: Task<Void, Never>?
  var podcastDirectorySearchTask: Task<Void, Never>?
  var podcastLibrarySearchTask: Task<Void, Never>?
  var startDashboardPostProcessingTask: Task<Void, Never>?
  /// Kaltstart: Home-Regale-Restore off-MainActor — bei Logout/Account-Wechsel während Bootstrap abbrechen.
  var homeLaunchLocalRestoreTask: Task<Void, Never>?
  /// Verhindert, dass ein abgebrochener, älterer Restore den Aufbauzustand vorzeitig beendet.
  private var homeContinueRestoreGeneration: UInt = 0
  var launchLocalRestoreTask: Task<Void, Never>?
  var bootstrapCatalogReloadTask: Task<Void, Never>?
  var deferredCatalogLocalRestoreTask: Task<Void, Never>?
  /// Lazy-Bootstrap: Continue/Bibliotheken im Hintergrund — kein paralleles `/authorize`.
  var deferredBootstrapNetworkTask: Task<Void, Never>?
  var isDeferredBootstrapNetworkRefreshInProgress = false
  /// Deferred `/authorize` und Bibliotheks-Refresh nach Lazy-Bootstrap — bei Logout/Account-Wechsel abbrechen.
  var deferredBootstrapAuthorizeTask: Task<Void, Never>?
  var deferredLibrariesFetchTask: Task<Void, Never>?
  var storedCredentialsBootstrapTask: Task<Void, Never>?
  /// Erhöht bei jeder neuen Podcast-Verzeichnissuche; verhindert, dass abgebrochene Requests Treffer löschen oder Fehler setzen.
  private var podcastDirectorySearchGeneration: Int = 0
  /// Serialisiert Offline↔Online-Übergänge; stale Tasks nach Toggle abbrechen.
  private var offlineModeGeneration: UInt = 0
  private var modeTransitionTask: Task<Void, Never>?
  /// Verhindert parallele `loadStartDashboard`-Applies (Leave + Home-onChange + pathMonitor).
  var startDashboardGeneration: UInt = 0
  /// Serialisiert `reloadLibrary`-Applies (Sort/Filter/Focus/Bootstrap).
  var libraryReloadSerial: UInt = 0
  /// Wie `libraryReloadSerial` für `reloadPodcastLibrary` — veraltete Antworten nach jedem `await` verwerfen.
  private var podcastLibraryReloadSerial: UInt = 0
  /// Jeder Shows-Abruf zählt hoch — eine ältere, langsamere Antwort überschreibt die Leiste nicht.
  private var podcastShowsReloadSerial: UInt = 0
  /// LocalStore-Persists: ältere fire-and-forget Writes dürfen nicht gewinnen.
  private var librariesPersistGeneration: UInt64 = 0
  private var homeShelvesPersistGeneration: UInt64 = 0
  private var bookmarksPersistGeneration: UInt64 = 0
  private let pathMonitor = NWPathMonitor()
  /// 401-Beobachter aus `init` — in `deinit` abmelden (nicht isoliert erreichbar).
  nonisolated(unsafe) private var sessionUnauthorizedObserver: NSObjectProtocol?
  /// Token-Refresh-Beobachter aus `init` — wie oben in `deinit` abmelden.
  nonisolated(unsafe) private var sessionTokensRefreshedObserver: NSObjectProtocol?
  private let pathMonitorQueue = DispatchQueue(label: "de.letzgo.abstand.network")

  private static let smartDownloadWiFiListenThresholdSeconds: Double = 180
  /// Nächste Katalog-Seite laden, sobald eine Zeile in den letzten N Einträgen per `.task` erscheint.
  private static let catalogPrefetchItemsFromEnd = 12
  private var smartDlPlaybackKey: String?
  private var smartDlAccumulatedSeconds: Double = 0
  private var smartDlLastTickAt: Date?
  private var smartDlFiredForCurrentKey = false
  private var downloadBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var playbackCompletionBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  /// `logout` / init: kein Tab-Wechsel oder Sync bei programmatischer Änderung von `offlineHomeMode`.
  private var suppressOfflineModeSideEffects = false
  /// Nach Abschalten des Offline-Modus ohne Netz: erneuter Sync, sobald `NWPathMonitor` wieder „satisfied“ meldet.
  private var pendingPostOfflineModeProgressSync = false
  /// Wie oben, aber für Katalog/Bibliotheken: `reloadSettingsTab` beim Verlassen des Offline-Modus fehlgeschlagen
  /// (z. B. Server noch nicht bereit direkt nach Reconnect) — sonst bleiben Bücher/Episoden ohne Retry leer.
  private var pendingPostOfflineModeCatalogReload = false
  /// Lokale Fortschritts-Schreibungen, die noch nicht am Server sind (vgl. Absorb `pending_syncs`).
  /// Persistiert je Server + Benutzer — sonst wüsste der Offline-Sync nach einem Neustart nicht mehr,
  /// welche Einträge wirklich lokal geändert wurden.
  /// Während `clearInMemorySessionState` — lokale Sync-Callbacks aus dem Player-Abriss ignorieren.
  var isClearingSessionState = false
  var pendingLocalProgressSyncKeys: Set<String> = [] {
    didSet {
      guard persistsPendingLocalProgressSyncKeys, oldValue != pendingLocalProgressSyncKeys else { return }
      UserDefaults.standard.set(
        Array(pendingLocalProgressSyncKeys),
        forKey: progressGuardStorageKey(base: Keys.pendingLocalProgressSyncKeys)
      )
    }
  }
  /// Aus beim Laden und beim Leeren des Speichers (Account-Wechsel) — die persistierten Keys bleiben dann erhalten.
  private var persistsPendingLocalProgressSyncKeys = true
  /// Lesezeichen-Änderungen, die noch nicht am Server sind (Schlüssel: `ABSAudioBookmark.id`).
  /// Synchron je Server + Benutzer persistiert, damit sie jeden Neustart überleben.
  private var pendingBookmarkChanges: [String: PendingBookmarkChange] = [:] {
    didSet {
      guard persistsPendingBookmarkChanges, oldValue != pendingBookmarkChanges else { return }
      persistPendingBookmarkChanges()
    }
  }
  /// Aus beim Laden und beim Leeren des Speichers (Account-Wechsel) — der persistierte Stand bleibt dann erhalten.
  private var persistsPendingBookmarkChanges = true
  private var isFlushingPendingBookmarkChanges = false
  /// Re-Entrancy-Schutz für `flushPendingOfflineListeningTime` (Path-Monitor + Offline-Sync parallel).
  var isFlushingPendingOfflineListeningTime = false
  private var isSyncingOfflineProgress = false
  /// „Fertig“ lokal gesetzt — schützt vor veraltetem `mediaProgress` nach Offline-Sync.
  private var localFinishedProgressKeys: Set<String> = []
  /// Reset Progress: Keys gegen Wiedereinspeisung aus SwiftData/`authorize`, mit Zeitpunkt des Resets (ms).
  /// Server-Zeilen, die danach aktualisiert wurden (z. B. im Web weitergehört), sind echter neuer Fortschritt.
  private var discardedProgressAtMs: [String: Int64] = [:]
  /// Serialisiert asynchrone Progress-Persists — ältere `replaceAllProgress`-Tasks dürfen nicht gewinnen.
  private var progressPersistGeneration: UInt64 = 0
  /// Zählt Einzel-Zeilen-Writes (Wiedergabe). Getrennt von `progressPersistGeneration`, damit ein
  /// Zeilen-Write einen anstehenden Voll-Persist nicht ausfallen lässt — der Voll-Persist schreibt nur
  /// danach erneut, falls während seines Writes Zeilen-Writes liefen (sonst überschriebe er sie).
  private var progressRowWriteGeneration: UInt64 = 0
  /// Serialisiert `/authorize`-Applies — älteres Authorize darf Discard nicht wieder einspielen.
  var authorizeApplyGeneration: UInt64 = 0
  /// eBook Mark-as-read / Reset: lokal gewünschter `ebookProgress`, bis der Server nachzieht
  /// (sonst überschreibt `max(local, server)` aus `authorize` den Reset wieder mit 100 %).
  private var pendingEbookProgressOverrideByItemId: [String: Double] = [:]
  /// Nach Fortschritt-Reset: kurz blockieren, damit veraltetes `authorize` / Cache nicht wieder in „Continue listening“ landet.
  private var suppressedContinueListeningKeys: Set<String> = []
  private var lastPeriodicPlaybackProgressSaveAt: Date?
  private static let periodicPlaybackProgressSaveInterval: TimeInterval = 5

  /// Settings ist kein Tab mehr — erreichbar über den Zahnrad-Knopf in der Home-Navigationsleiste.
  enum MainTab: String, CaseIterable, Hashable {
    case start = "Home"
    case search = "Search"
    case library = "Audiobooks"
    case ebooks = "eBooks"
    case podcasts = "Podcasts"

    var title: String {
      switch self {
      case .start: String(localized: "Home")
      case .search: String(localized: "Search")
      case .library: String(localized: "Audiobooks")
      case .ebooks: String(localized: "eBooks")
      case .podcasts: String(localized: "Podcasts")
      }
    }
  }

  enum MediaCatalogKind: String, CaseIterable, Identifiable, Hashable {
    case audiobooks = "Audiobooks"
    case podcasts = "Podcasts"

    var id: Self { self }

    var systemImage: String {
      switch self {
      case .audiobooks: return "books.vertical"
      case .podcasts: return "mic.fill"
      }
    }
  }

  /// Einziges Home-Regal für „Continue listening“ (kein separates Fallback-Regal).
  private static let homeContinueCategory = "recentlyListened"
  private static let newestEpisodesCategory = "newestEpisodes"
  private static let listeningSummaryCategory = ABSStartShelfLocalization.homeListeningSummaryCategory

  init() {
    let sp = AppLog.launchSignposter.beginInterval("appModelInit")
    defer { AppLog.launchSignposter.endInterval("appModelInit", sp) }
    Self.migrateLibraryKeysIfNeeded()
    AppearanceStore.migrateAccentKeysIfNeeded()
    migrateStartDisabledCategoriesIfNeeded()
    loadLocalFinishedProgressKeys()
    loadDiscardedProgressKeys()
    loadPendingLocalProgressSyncKeys()
    loadPendingBookmarkChanges()
    loadM4BEncodeJobs()
    reapplyAppearance(systemColorScheme: .dark)
    CarPlayCoordinator.shared.bind(appModel: self)
    // Zentrale 401-Erkennung (ABSAPIClient wirft `.unauthorized` und postet hierher) —
    // statt stiller Auth-Fails in einzelnen Call-Sites. Reaktion: loggen und prüfen, ob die Session
    // endgültig abgelaufen ist — dann Anmelde-Sheet (`handleSessionUnauthorized`).
    sessionUnauthorizedObserver = NotificationCenter.default.addObserver(
      forName: .abstandSessionUnauthorized, object: nil, queue: .main
    ) { [weak self] _ in
      // Der Block läuft auf `.main`, ist für den Compiler aber ein `@Sendable`-Closure —
      // MainActor-Zustand deshalb explizit über `MainActor.assumeIsolated` lesen.
      MainActor.assumeIsolated {
        guard let self else { return }
        AppLog.bootstrap.fault(
          "401 from server — token rejected (serverURL=\(self.serverURL, privacy: .private))")
        self.objectWillChange.send()
        self.handleSessionUnauthorized()
      }
    }
    // `/auth/refresh` im Client hat Tokens rotiert → Session, UserDefaults und Account-Liste nachziehen.
    sessionTokensRefreshedObserver = NotificationCenter.default.addObserver(
      forName: .abstandSessionTokensRefreshed, object: nil, queue: .main
    ) { [weak self] note in
      let server = note.userInfo?["serverURL"] as? String ?? ""
      let access = note.userInfo?["accessToken"] as? String ?? ""
      let refresh = note.userInfo?["refreshToken"] as? String ?? ""
      let previous = note.userInfo?["previousRefreshToken"] as? String ?? ""
      MainActor.assumeIsolated {
        self?.adoptRefreshedSessionTokens(
          serverURL: server, accessToken: access, refreshToken: refresh, previousRefreshToken: previous)
      }
    }
    bindServerAddressRouter()
    continueWidgetPublisher.bind(model: self)
    // Player-Ticks nicht pauschal an `AppModel` — Floating-Bar hat `FloatingPlayerChromeController`.
    // Nur Mini-Player-Einblendung (Scroll-Inset) bei aktivem Titel.
    player.$activeBook
      .map { $0?.id }
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
    // Detail-Play-Button (Play ↔ Pause) — kein CurrentTime-Tick, nur Zustand.
    player.$isPlaying
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
    player.$activePlaybackEpisodeId
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)

    // Download-Fortschritt nur gedrosselt — Karten nutzen `LibraryRowLiveState` direkt.
    downloads.$activeItemId
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
    downloads.$queuedItemIds
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
    downloads.$progress
      .throttle(for: .milliseconds(450), scheduler: RunLoop.main, latest: true)
      .removeDuplicates()
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)

    pathMonitor.pathUpdateHandler = { [weak self] path in
      let reachable = path.status == .satisfied
      let onWiFiOrEthernet =
        path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
      let signature = AppModel.networkSignature(of: path)
      Task { @MainActor [weak self] in
        guard let model = self else { return }
        let wasReachable = model.isNetworkReachable
        model.noteNetworkSignature(signature)
        // Nur bei Änderung zuweisen — der Monitor feuert auch bei Interface-/Pfad-Details ohne
        // Erreichbarkeitswechsel, und jede `@Published`-Zuweisung invalidiert alle Views.
        if wasReachable != reachable {
          model.isNetworkReachable = reachable
        }
        let unmetered = reachable && onWiFiOrEthernet
        if model.networkUsesUnmeteredLAN != unmetered {
          model.networkUsesUnmeteredLAN = unmetered
        }
        // Disk-Scan aller Manifeste nur bei echtem Erreichbarkeitswechsel (Offline-Regal/Continue-Reparatur).
        if wasReachable != reachable {
          model.refreshDownloadedShelfFromManifests()
        }
        // Netz (oder WLAN) ist da: unterbrochene Downloads fortsetzen.
        if reachable { model.resumeUnfinishedDownloads(ignoringCooldown: !wasReachable) }
        if !reachable {
          model.isServerReachable = false
          if !model.offlineHomeUIActive {
            model.handleNetworkBecameUnreachable()
          }
        } else if !model.offlineHomeUIActive, !model.isAppBootstrapInProgress,
          !model.isDeferredBootstrapNetworkRefreshInProgress
        {
          Task { await model.probeServerConnectionIfNeeded() }
        }
        if reachable, !wasReachable, !model.offlineHomeUIActive,
          !model.isLeavingOfflineMode,
          !model.isDeferredBootstrapNetworkRefreshInProgress
        {
          model.schedulePendingBookmarkFlushIfNeeded()
          Task {
            if model.pendingPostOfflineModeProgressSync {
              let ok = await model.syncOfflineProgressToServer()
              if ok {
                model.pendingPostOfflineModeProgressSync = false
              }
            }
            if model.pendingPostOfflineModeCatalogReload {
              let ok = await model.reloadSettingsTab(reloadCatalogs: true)
              if ok {
                model.pendingPostOfflineModeCatalogReload = false
                await model.reloadLibraryViewsForModeTransition()
              }
            }
            model.ensureLocalProgressLoaded()
            await model.flushPendingOfflineListeningTime()
            await model.loadStartDashboard(force: true, replaceContinueShelves: true)
          }
        }
        // Netz weg oder wieder da: nicht die Wartezeit der Server-Beobachtung abwarten.
        if wasReachable != reachable { model.checkServerNow() }
      }
    }
    pathMonitor.start(queue: pathMonitorQueue)
    let initialPath = pathMonitor.currentPath
    isNetworkReachable = initialPath.status == .satisfied
    networkUsesUnmeteredLAN =
      initialPath.status == .satisfied
      && (initialPath.usesInterfaceType(.wifi) || initialPath.usesInterfaceType(.wiredEthernet))
    player.onPlaybackTick = { [weak self] in
      self?.handleSmartDownloadPlaybackTick()
      self?.maybeRecordActivePlaybackProgressPeriodically()
      self?.preloadUpcomingTitlesIfNeeded()
      self?.sleepAutomation.handlePlaybackTick()
    }
    player.onCastError = { [weak self] in self?.errorMessage = $0 }
    player.onSleepTimerExpired = { [weak self] mode in self?.sleepAutomation.timerExpired(mode: mode) }
    player.onSleepTimerTurnedOff = { [weak self] in self?.sleepAutomation.timerTurnedOffByUser() }
    player.onLocalPlaybackWithoutSessionSync = { [weak self] snapshot in
      await self?.syncLocalDownloadedPlaybackToServer(snapshot)
    }
    player.listeningScope = { [weak self] in self?.offlineListeningStorageKey() ?? "" }
    player.onUndeliveredListening = { [weak self] snapshot, scope in
      guard let self, !scope.isEmpty else { return }
      self.logOfflineListening(
        seconds: snapshot.timeListened, libraryItemId: snapshot.libraryItemId, episodeId: snapshot.episodeId,
        position: snapshot.position, duration: snapshot.duration, storageKey: scope)
    }
    player.onStreamLost = { [weak self] in
      guard let self else { return }
      self.errorMessage = String(localized: "The connection to the server was lost. Tap play to continue listening.")
      self.verifyServerReachable()
    }
    player.onServerRequestFailed = { [weak self] in self?.verifyServerReachable() }
    player.serverAnswers = { [weak self] in await self?.serverAnswers() ?? false }
    player.resolveStartPosition = { [weak self] itemId, episodeId, local, session in
      await self?.resolvedStartPosition(
        libraryItemId: itemId, episodeId: episodeId, local: local, session: session) ?? max(local, session)
    }
    player.newerServerPosition = { [weak self] itemId, episodeId, position, since, lastSent in
      await self?.newerServerPosition(
        libraryItemId: itemId, episodeId: episodeId, position: position, since: since, lastSent: lastSent)
    }
    player.onAudiobookPlaybackCompleted = { [weak self] in
      Task { @MainActor [weak self] in
        await self?.handleAudiobookPlaybackCompleted()
      }
    }
    player.onPodcastEpisodePlaybackCompleted = { [weak self] in
      Task { @MainActor [weak self] in
        await self?.handlePodcastEpisodePlaybackCompleted()
      }
    }
    floatingChrome.bind(model: self)
    transcriptPrefetcher.configure(player: player) { [weak self] in
      self?.downloadedTranscriptJobs() ?? []
    }
    transcriptPrefetcher.sharing.connection = { [weak self] in
      guard let self, let client = self.client, self.mayUseServerNetwork, self.isNetworkReachable else { return nil }
      return .init(
        client: client, mayUpload: self.shareTranscriptsEnabled && self.canUploadToLibrary, isAdmin: self.isServerAdmin)
    }
    transcriptPrefetcher.sharing.onFetched = { [weak self] in self?.player.subtitleFilesArrived(storageId: $0) }
    transcriptPrefetcher.setEnabled(readAlongPrefetchEnabled)
    player.onActiveMediaPrepared = { [weak self] in
      guard let self, self.readAlongPrefetchEnabled else { return }
      // Neues Buch: Vorproduktion am neuen Titel neu aufsetzen.
      self.transcriptPrefetcher.restart()
    }
    let accountBootstrap = Self.bootstrapStoredAccountsState()
    storedAccounts = accountBootstrap.accounts
    activeAccountKey = accountBootstrap.activeKey
    hydrateSessionUserIdForLocalStore()
    loadDownloadedItemIdsForActiveAccount()
    loadActiveLibraryIdsFromUserDefaults()
    // Home-Regale off-MainActor laden (SwiftData blockiert nicht den ersten Frame); Katalog/Podcasts/Downloads deferred.
    scheduleHomeLaunchRestoreFromLocalStore()
    if offlineHomeUIActive {
      mainTab = .start
      // Nicht nur gecachte Online-Regale zeigen — Continue strikt aus Downloads aufbauen.
      Task { @MainActor in
        await loadStartDashboard(force: true)
      }
    } else if isLoggedIn {
      // Overlay bis Floating Bar / Resume-Restore fertig; Bootstrap sofort (nicht auf SwiftUI-.task warten).
      isAppBootstrapInProgress = true
      homeBrowseCategory = ABSStartShelfLocalization.homeBrowseContinueSectionID
      UserDefaults.standard.set(homeBrowseCategory, forKey: Keys.homeBrowseCategory)
      scheduleBootstrapFromStoredCredentials()
      // Kataloge (Bücher/Podcasts/Browse) sofort aus der lokalen DB aufbauen — nicht erst nach
      // dem Server-Connect. Der Guard-Flag verhindert die Doppel-Ausführung nach Bootstrap;
      // der Server-Reload (`scheduleDeferredCatalogReloadAfterBootstrap`) aktualisiert später nur noch.
      scheduleDeferredCatalogLocalRestoreAfterBootstrap()
    }
  }

  deinit {
    pathMonitor.cancel()
    if let sessionUnauthorizedObserver {
      NotificationCenter.default.removeObserver(sessionUnauthorizedObserver)
    }
    if let sessionTokensRefreshedObserver {
      NotificationCenter.default.removeObserver(sessionTokensRefreshedObserver)
    }
  }

  /// Abgleich `downloadedItemIds` mit Disk: ungültige IDs entfernen **und** vorhandene Ordner
  /// des aktiven Accounts entdecken (sonst bleibt Continue offline leer, wenn UserDefaults veraltet ist).
  /// - Returns: die dabei gelesenen Manifeste des aktiven Accounts je Storage-ID — damit der Aufrufer
  ///   sie nicht ein zweites Mal von Disk lädt.
  @discardableResult
  private func reconcileDownloadedItemIdsWithDisk() -> [String: ABSDownloadManifest] {
    let downloadsRoot = URL.documentsDirectory.appendingPathComponent("Downloads", isDirectory: true)
    guard FileManager.default.fileExists(atPath: downloadsRoot.path) else {
      if !downloadedItemIds.isEmpty {
        downloadedItemIds = []
        downloadStorageIdByLibraryItemId = [:]
        downloadedShelfBooks = []
        invalidateDownloadedAudiobooksFullMetadataCache()
        persistDownloads()
      }
      return [:]
    }
    var discovered = Set<String>()
    var manifests: [String: ABSDownloadManifest] = [:]
    if let dirs = try? FileManager.default.contentsOfDirectory(
      at: downloadsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
    ) {
      for dir in dirs {
        let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isDir else { continue }
        let id = dir.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty,
          let manifest = ABSDownloadManifest.load(from: dir),
          downloadManifestBelongsToActiveAccount(manifest)
        else { continue }
        discovered.insert(id)
        manifests[id] = manifest
      }
    }
    // Nur bei echter Änderung zuweisen — jede Zuweisung invalidiert alle Views am `AppModel`.
    // Download-Badges nach Manifest-/Index-Rebuild evaluieren trotzdem neu: `syncDownloadedShelfBooksFromDisk`
    // setzt `downloadedShelfBooks` (ebenfalls `@Published`) bei jedem Durchlauf.
    if discovered != downloadedItemIds {
      downloadedItemIds = discovered
      persistDownloads(skipRefresh: true)
    }
    return manifests
  }

  /// Disk → `downloadedItemIds` + `downloadedShelfBooks` + Lookup-Index (ohne Continue-Regal-Mutation).
  private func syncDownloadedShelfBooksFromDisk() {
    // Manifeste nur einmal pro Durchlauf lesen (früher: Reconcile und Regal-Aufbau je einmal).
    let manifests = reconcileDownloadedItemIdsWithDisk()
    var list: [ABSBook] = []
    var storageByLibraryItem: [String: String] = [:]
    list.reserveCapacity(downloadedItemIds.count)
    storageByLibraryItem.reserveCapacity(downloadedItemIds.count)
    for id in downloadedItemIds.sorted() {
      guard let manifest = manifests[id] else { continue }
      list.append(ABSBook.fromDownloadManifest(manifest))
      let lid = manifest.libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
      if !lid.isEmpty {
        storageByLibraryItem[lid] = id
      }
      // Hörbuch-Storage-ID = Library-Item-ID.
      storageByLibraryItem[id] = id
    }
    downloadStorageIdByLibraryItemId = storageByLibraryItem
    downloadedShelfBooks = list
    invalidateDownloadedAudiobooksFullMetadataCache()
  }

  /// Transkript-Aufträge für alle heruntergeladenen Titel (Hörbücher und Folgen) — unabhängig davon,
  /// ob sie gerade im Player laufen. Quellen und Versatz wie im Player (`rebuildTrackStarts`).
  func downloadedTranscriptJobs() -> [PlayerTranscriptJob] {
    var jobs: [PlayerTranscriptJob] = []
    for id in downloadedItemIds.sorted() {
      guard let root = try? downloads.downloadFolder(for: id),
        let manifest = ABSDownloadManifest.load(from: root),
        downloadManifestBelongsToActiveAccount(manifest)
      else { continue }
      let tracks = manifest.tracks.sorted { $0.index < $1.index }
      guard !tracks.isEmpty else { continue }
      let offsets = tracks.map(\.startOffset)
      let usesCumulative =
        tracks.count > 1
        && (offsets.allSatisfy { $0 == 0 } || !zip(offsets, offsets.dropFirst()).allSatisfy { $0.1 + 0.001 >= $0.0 })
      var cursor = 0.0
      var sources: [PlayerTranscriptTrackSource] = []
      for (position, track) in tracks.enumerated() {
        let offset = usesCumulative ? cursor : track.startOffset
        cursor += track.duration
        guard
          let url = PlaybackController.resolvedLocalTrackURL(
            root: root, trackIndex: track.index, manifest: manifest)
        else { continue }
        sources.append(
          PlayerTranscriptTrackSource(
            trackIndex: position, assetURL: url, globalOffset: offset, duration: track.duration))
      }
      guard sources.count == tracks.count else { continue }
      let ep = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let languageTag: String? =
        ep.isEmpty
        ? (cachedBookDetail(id: manifest.libraryItemId)?.media.metadata.language
          ?? bookFromLocalStore(libraryItemId: manifest.libraryItemId)?.media.metadata.language)
        : podcastShowTranscriptionLanguage(for: manifest.libraryItemId)
      jobs.append(
        PlayerTranscriptJob(
          storageId: id,
          title: manifest.displayTitle ?? "",
          languageTag: languageTag,
          sources: sources,
          share: ep.isEmpty
            ? .init(itemId: manifest.libraryItemId, folder: root, serverTrackIndices: tracks.map(\.index)) : nil
        ))
    }
    return jobs
  }

  /// CarPlay „Downloaded“: je Download eine Zeile. Podcast-Folgen als eigene Folgen-Zeilen — als
  /// `ABSBook`-Stub trügen sie nur die Show-ID und spielten eine beliebige geladene Folge dieser Show.
  func downloadedRowsForCarPlay() -> [ABSStartShelfMergedRow] {
    var rows: [ABSStartShelfMergedRow] = []
    for id in downloadedItemIds.sorted() {
      guard let root = try? downloads.downloadFolder(for: id),
        let manifest = ABSDownloadManifest.load(from: root),
        downloadManifestBelongsToActiveAccount(manifest)
      else { continue }
      let ep = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty {
        rows.append(.book(ABSBook.fromDownloadManifest(manifest)))
      } else {
        let title = manifest.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let show = manifest.displayAuthor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        rows.append(.podcastEpisode(ABSPodcastEpisodeListItem(
          libraryItemId: manifest.libraryItemId,
          libraryId: manifest.libraryId,
          episodeId: ep,
          episodeTitle: title.isEmpty ? String(localized: "Episode") : title,
          showTitle: show,
          authorLine: show,
          duration: manifest.totalDuration ?? 0,
          publishedAt: nil
        )))
      }
    }
    return rows
  }

  private func invalidateDownloadedAudiobooksFullMetadataCache() {
    cachedDownloadedAudiobooksFullMetadata = nil
    downloadedAudiobooksFullMetadataGeneration &+= 1
  }

  /// Liest alle `Downloads/*/download.json` und baut Stubs für UI / Offline-Wiedergabe.
  /// Re-Entry-Guard: Mehrfache Trigger beim Start (Pfadmonitor, Deferred-Restore, Home-Reload) werden koalesziert.
  func refreshDownloadedShelfFromManifests() {
    guard !isRefreshingDownloadedShelves else { return }
    isRefreshingDownloadedShelves = true
    defer { isRefreshingDownloadedShelves = false }
    let sp = AppLog.launchSignposter.beginInterval("refreshDownloadedShelves")
    defer { AppLog.launchSignposter.endInterval("refreshDownloadedShelves", sp) }
    syncDownloadedShelfBooksFromDisk()
    // Offline-Home: Continue ausschließlich aus Downloads neu aufbauen — sonst bleiben
    // gecachte Online-Continue-Titel stehen oder das Regal bleibt nach spätem Disk-Scan leer.
    if offlineHomeUIActive {
      rebuildOfflineStartDashboardShelvesOnly()
      return
    }
    if !startShelves.isEmpty {
      purgeForeignContinueListeningItems()
    }
    if !startShelves.isEmpty, !isNetworkReachable {
      repairContinueListeningShelfFromLocalProgressOnly()
    }
  }

  private func currentSmartDownloadPlaybackKey() -> String? {
    guard let bookId = player.activeBook?.id else { return nil }
    let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ep.isEmpty { return "audiobook:\(bookId)" }
    return "podcast:\(bookId):\(ep)"
  }

  /// Folge der aktuellen Wiedergabe (Listen, Manifest-Stub oder synthetisch).
  func podcastEpisodeForActivePlayback() -> ABSPodcastEpisodeListItem? {
    podcastEpisodeForSmartDownloadFromActivePlayback()
  }

  /// Folge für `startDownloadPodcastEpisode` aus aktueller Wiedergabe; sonst synthetische Zeile.
  private func podcastEpisodeForSmartDownloadFromActivePlayback() -> ABSPodcastEpisodeListItem? {
    guard let book = player.activeBook else { return nil }
    let epRaw = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !epRaw.isEmpty else { return nil }
    let lookup = "\(book.id)-\(epRaw)"
    if let e = podcastEpisodes.first(where: { $0.progressLookupKey == lookup }) { return e }
    if let e = podcastFilteredEpisodes.first(where: { $0.progressLookupKey == lookup }) { return e }
    let showTitle =
      podcastShows.first(where: { $0.id == book.id })?.displayTitle.trimmingCharacters(
        in: .whitespacesAndNewlines) ?? String(localized: "Podcast")
    let libId = selectedPodcastLibrary?.id
    let epTitle = book.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let authors = book.displayAuthors.trimmingCharacters(in: .whitespacesAndNewlines)
    return ABSPodcastEpisodeListItem(
      libraryItemId: book.id,
      libraryId: libId,
      episodeId: epRaw,
      episodeTitle: epTitle.isEmpty ? String(localized: "Episode") : epTitle,
      showTitle: showTitle,
      authorLine: authors.isEmpty ? showTitle : authors,
      duration: book.media.duration ?? 0,
      publishedAt: nil
    )
  }

  private func offlineStorageIdForActivePlayback() -> String? {
    guard let book = player.activeBook else { return nil }
    let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ep.isEmpty { return book.id }
    guard let episode = podcastEpisodeForSmartDownloadFromActivePlayback() else {
      return "\(book.id)-\(ep)".replacingOccurrences(of: "/", with: "_")
    }
    return podcastEpisodeOfflineStorageId(episode)
  }

  /// Nach ≥3 Minuten **Wiedergabe** im WLAN: einmaliger Auto-Download des aktuellen Titels.
  private func handleSmartDownloadPlaybackTick() {
    guard client != nil else {
      smartDlPlaybackKey = nil
      smartDlLastTickAt = nil
      return
    }

    guard let key = currentSmartDownloadPlaybackKey() else {
      smartDlPlaybackKey = nil
      smartDlLastTickAt = nil
      return
    }

    if smartDlPlaybackKey != key {
      smartDlPlaybackKey = key
      smartDlAccumulatedSeconds = 0
      smartDlLastTickAt = nil
      smartDlFiredForCurrentKey = false
    }

    guard player.isPlaying, isNetworkReachable, networkUsesUnmeteredLAN,
      !player.isPlaybackFromOfflineDownload
    else {
      smartDlLastTickAt = nil
      return
    }

    guard smartDownloadOnWiFi else { return }

    let now = Date()
    let dt: Double
    if let t = smartDlLastTickAt {
      dt = now.timeIntervalSince(t)
    } else {
      dt = 0
    }
    smartDlLastTickAt = now

    smartDlAccumulatedSeconds += max(0, dt)
    guard smartDlAccumulatedSeconds >= Self.smartDownloadWiFiListenThresholdSeconds else { return }
    guard !smartDlFiredForCurrentKey else { return }

    guard let storageId = offlineStorageIdForActivePlayback() else { return }
    if downloadedItemIds.contains(storageId) {
      smartDlFiredForCurrentKey = true
      return
    }
    if downloads.activeItemId == storageId {
      smartDlFiredForCurrentKey = true
      return
    }

    smartDlFiredForCurrentKey = true
    let isPodcast = !(player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
      .isEmpty
    if isPodcast {
      guard let episode = podcastEpisodeForSmartDownloadFromActivePlayback() else { return }
      startDownloadPodcastEpisode(episode, automatic: true)
    } else if let book = player.activeBook {
      startDownload(book: book, automatic: true)
    }
  }

  var isLoggedIn: Bool {
    ABSAPIClient.normalizeServerURL(serverURL) != nil && !token.isEmpty
  }

  func booksForDisplay() -> [ABSBook] {
    switch mainTab {
    case .library:
      if offlineHomeUIActive || libraryCatalogQuickFilter == .downloaded {
        // Offline bzw. Downloads-Filter: volle Katalog-Metadaten statt schlanker Manifest-Stubs.
        let libId = selectedBooksLibrary?.id
        return downloadedAudiobooksWithFullMetadata().filter { book in
          guard let libId else { return true }
          return book.libraryId == nil || book.libraryId == libId
        }
      }
      // Reine eBooks stehen im eigenen eBooks-Tab — hier nur Titel mit Audio.
      if !isNetworkReachable, !books.isEmpty { return books.filter(\.belongsInAudiobooksCatalog) }
      if !isNetworkReachable { return downloadedShelfBooks }
      return books.filter(\.belongsInAudiobooksCatalog)
    default:
      return []
    }
  }

  /// ABS erwartet `gruppe.<base64(wert)>` (vgl. Tags/Autoren / Audiobookshelf-Web-UI).
  static func catalogFilterKey(group: String, value: String) -> String {
    let b64 = Data(value.utf8).base64EncodedString()
    return "\(group).\(b64)"
  }

  /// Schnellfilter aus der Library-Toolbar.
  func applyLibraryCatalogQuickFilter(_ filter: LibraryCatalogQuickFilter?) {
    searchTask?.cancel()
    searchText = ""
    clearSearchResults()
    guard let filter else {
      clearCatalogFilter()
      return
    }
    requestLibraryCatalogScrollToTop()
    libraryCatalogQuickFilter = filter
    booksBrowseSection = .books
    navigateToMedia(.audiobooks)
    if filter.isLocalDownloadedOnly {
      activeLibraryFilter = nil
      setBooksLibraryFilterSummary(prefix: filter.summaryPrefix, detail: filter.summaryDetail)
      refreshDownloadedShelfFromManifests()
      return
    }
    guard let key = filter.serverFilterKey else {
      clearCatalogFilter()
      return
    }
    activeLibraryFilter = key
    setBooksLibraryFilterSummary(prefix: filter.summaryPrefix, detail: filter.summaryDetail)
    Task { await reloadLibrary(reset: true) }
  }

  /// Katalog-Filter setzen (z. B. aus Suche) und Liste neu laden.
  func applyCatalogFilter(_ filter: String?, summaryPrefix: String, summaryDetail: String?) {
    searchTask?.cancel()
    searchText = ""
    clearSearchResults()
    let trimmed = filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty || trimmed == "all" {
      clearCatalogFilter()
      return
    }
    requestLibraryCatalogScrollToTop()
    libraryCatalogQuickFilter = nil
    activeLibraryFilter = trimmed
    setBooksLibraryFilterSummary(prefix: summaryPrefix, detail: summaryDetail)
    booksBrowseSection = .books
    navigateToMedia(.audiobooks)
    Task { await reloadLibrary(reset: true) }
  }

  /// Podcast-Folge aus lokalem `download.json` (Offline/Downloads) — Auflösungsreihenfolge
  /// wie `audiobookForDownloadedStorageId`: Manifest-Stub → gemergter In-Memory-Katalog → persistenter
  /// SwiftData-Store → Show-Titel-Anreicherung → roher Stub.
  func podcastEpisodeForDownloadedStorageId(_ storageId: String) -> ABSPodcastEpisodeListItem? {
    guard let root = try? downloads.downloadFolder(for: storageId),
      let manifest = ABSDownloadManifest.load(from: root)
    else { return nil }
    let libId = selectedPodcastLibrary?.id ?? manifest.libraryId
    guard var row = Self.podcastEpisodeListItem(from: manifest, libraryId: libId) else { return nil }
    let key = row.canonicalDedupeKey
    if let cached = mergedLocalPodcastEpisodes().first(where: { $0.canonicalDedupeKey == key }) {
      row = cached.preferringRicherMetadata(than: row)
    } else if let context = currentLocalLibraryMainContext(),
      let cached = LocalLibraryQueries.podcastEpisode(context: context, progressLookupKey: row.progressLookupKey)
    {
      row = cached.preferringRicherMetadata(than: row)
    } else if let show = podcastShows.first(where: { $0.id == row.libraryItemId }) {
      let showTitle = show.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      if !showTitle.isEmpty, row.showTitle == "—" || row.showTitle == row.authorLine {
        row = ABSPodcastEpisodeListItem(
          libraryItemId: row.libraryItemId,
          libraryId: row.libraryId,
          episodeId: row.episodeId,
          episodeTitle: row.episodeTitle,
          showTitle: showTitle,
          authorLine: row.authorLine == "—" ? showTitle : row.authorLine,
          duration: row.duration,
          publishedAt: row.publishedAt
        )
      }
    }
    return row
  }

  /// Hörbuch aus dem lokalen Katalog (volle Metadaten) oder `download.json`-Stub (`nil` bei Podcast-Folge).
  func audiobookForDownloadedStorageId(_ storageId: String) -> ABSBook? {
    guard let root = try? downloads.downloadFolder(for: storageId),
      let manifest = ABSDownloadManifest.load(from: root)
    else { return nil }
    let eid = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard eid.isEmpty else { return nil }
    if let cached = mergedLocalCatalogBooks().first(where: { $0.id == storageId }) {
      return cached
    }
    return ABSBook.fromDownloadManifest(manifest)
  }

  /// Ob ein Hörbuch oder eine Podcast-Folge (Manifest) lokal vorliegt.
  func isLibraryItemDownloaded(libraryItemId: String) -> Bool {
    downloadStorageIdForLibraryItem(libraryItemId) != nil
  }

  /// Speicherordner-ID für Download-Badge / aktiven Download (Folge: `li_…-ep_…`).
  func downloadStorageIdForLibraryItem(_ libraryItemId: String) -> String? {
    let lid = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { return nil }
    if let mapped = downloadStorageIdByLibraryItemId[lid] { return mapped }
    if downloadedItemIds.contains(lid) { return lid }
    // Index noch kalt (z. B. vor erstem Sync) — einmalig aus Storage-IDs ableiten, ohne Manifest-I/O.
    for storageId in downloadedItemIds where storageId.hasPrefix("\(lid)-") {
      return storageId
    }
    return nil
  }

  /// Anzeige-Metadaten für eine Storage-ID — zuerst aus dem Katalog (auch während des Downloads,
  /// bevor das Manifest geschrieben wird), dann als Fallback aus dem Manifest. `nil`, wenn beides fehlt.
  func downloadCatalogEntry(forStorageId storageId: String) -> DownloadCatalogEntry? {
    let trimmed = storageId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    // In-Memory-Cache für laufende/wartende Downloads (gefüllt beim Download-Start).
    // Wichtig für Podcast-Folgen, deren In-Memory-Katalog oft leer ist (Relaunch, BG-Download),
    // und für ALLE Downloads, bevor das Manifest geschrieben ist.
    if let cached = pendingDownloadCatalog[trimmed] {
      return cached
    }
    // Podcast-Folge: Storage-ID = „<libraryItemId>-<episodeId>".
    if trimmed.contains("-") {
      let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
      if parts.count == 2 {
        let lid = String(parts[0])
        let eid = String(parts[1])
        if let ep = (mergedLocalPodcastEpisodes() + podcastEpisodes).first(where: {
          $0.libraryItemId == lid && $0.episodeId == eid
        }) {
          return DownloadCatalogEntry(
            libraryItemId: lid,
            title: ep.episodeTitle,
            subtitle: ep.showTitle,
            isPodcastEpisode: true
          )
        }
      }
    }
    // Hörbuch: Storage-ID == libraryItemId.
    if let book = mergedLocalCatalogBooks().first(where: { $0.id == trimmed }) {
      return DownloadCatalogEntry(
        libraryItemId: book.id,
        title: book.displayTitle,
        subtitle: book.displayAuthors,
        isPodcastEpisode: false
      )
    }
    // Fallback: Manifest von der Platte (falls bereits vorhanden).
    if let root = try? downloads.downloadFolder(for: trimmed),
      let manifest = ABSDownloadManifest.load(from: root)
    {
      return DownloadCatalogEntry(
        libraryItemId: manifest.libraryItemId,
        title: manifest.displayTitle,
        subtitle: manifest.displayAuthor,
        isPodcastEpisode: manifest.episodeId != nil
      )
    }
    return nil
  }

  /// Lokaler Download-Ordner und ggf. Podcast-`episodeId` (Speicherordner kann von `book.id` abweichen).
  func resolvedLocalDownloadForPlayback(book: ABSBook)
    -> (root: URL, libraryItemId: String, episodeId: String?)?
  {
    if downloadedItemIds.contains(book.id),
      let root = try? downloads.downloadFolder(for: book.id)
    {
      let manifest = ABSDownloadManifest.load(from: root)
      let lid = manifest?.libraryItemId ?? book.id
      let ep = manifest?.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return (root, lid, ep.isEmpty ? nil : ep)
    }
    for storageId in downloadedItemIds {
      guard let root = try? downloads.downloadFolder(for: storageId),
        let manifest = ABSDownloadManifest.load(from: root),
        manifest.libraryItemId == book.id
      else { continue }
      let ep = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return (root, manifest.libraryItemId, ep.isEmpty ? nil : ep)
    }
    return nil
  }

  /// Migriert `abstand_library_id` → `abstand_books_library_id` (einmalig).
  private static func migrateLibraryKeysIfNeeded() {
    let d = UserDefaults.standard
    if d.string(forKey: Keys.booksLibrary) == nil,
      let legacy = d.string(forKey: Keys.library)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !legacy.isEmpty
    {
      d.set(legacy, forKey: Keys.booksLibrary)
    }
    dropLegacyEbooksLibraryKeyIfNeeded()
  }

  /// Entfernt alte eBooks-Sortier-/Kartenstil-Einstellungen (Migration).
  private static func dropLegacyEbooksLibraryKeyIfNeeded() {
    let d = UserDefaults.standard
    // `Keys.ebooksLibrary` und `Keys.showEbooksTab` sind wieder aktiv (eigene eBook-Primary) — nicht mehr löschen.
    d.removeObject(forKey: "abstand_ebooks_catalog_sort_field")
    d.removeObject(forKey: "abstand_ebooks_catalog_sort_desc")
    d.removeObject(forKey: "abstand_ebooks_tab_card_style")
  }

  private static var smartDownloadDefaultsMigrationDone = false

  /// V4 getrennte Smart-Download-Keys → gemeinsame Keys (einmalig).
  private static func migrateSmartDownloadKeysIfNeeded() {
    if smartDownloadDefaultsMigrationDone { return }
    smartDownloadDefaultsMigrationDone = true
    let d = UserDefaults.standard
    guard d.object(forKey: Keys.smartDlAutoWifi) == nil else { return }
    let legacyAuto =
      d.bool(forKey: "abstand_smart_dl_audiobooks_wifi") || d.bool(forKey: "abstand_smart_dl_podcasts_wifi")
    let legacyRemove =
      d.bool(forKey: "abstand_smart_dl_audiobooks_remove_finished")
      || d.bool(forKey: "abstand_smart_dl_podcasts_remove_finished")
    d.set(legacyAuto, forKey: Keys.smartDlAutoWifi)
    d.set(legacyRemove, forKey: Keys.smartDlRemoveWhenFinished)
  }

  private static func initialSmartDownloadOnWiFi() -> Bool {
    migrateSmartDownloadKeysIfNeeded()
    return UserDefaults.standard.bool(forKey: Keys.smartDlAutoWifi)
  }

  private static func initialSmartDownloadRemoveWhenFinished() -> Bool {
    migrateSmartDownloadKeysIfNeeded()
    return UserDefaults.standard.bool(forKey: Keys.smartDlRemoveWhenFinished)
  }

  private static func initialOfflineHomeMode() -> Bool {
    UserDefaults.standard.bool(forKey: Keys.offlineHomeMode)
  }

  private static func initialOpenPlayerWhenStartPlaying() -> Bool {
    let d = UserDefaults.standard
    if d.object(forKey: Keys.openPlayerWhenStartPlaying) == nil { return true }
    return d.bool(forKey: Keys.openPlayerWhenStartPlaying)
  }


  var sortedBookLibraries: [ABSLibrary] {
    libraries.filter(\.isBookLibrary).sorted {
      if $0.displayOrderOrZero != $1.displayOrderOrZero {
        return $0.displayOrderOrZero < $1.displayOrderOrZero
      }
      return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
  }

  var sortedPodcastLibraries: [ABSLibrary] {
    libraries.filter(\.isPodcastLibrary).sorted {
      if $0.displayOrderOrZero != $1.displayOrderOrZero {
        return $0.displayOrderOrZero < $1.displayOrderOrZero
      }
      return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
  }

  var booksLibraryPreferenceIsNone: Bool {
    normalizedLibraryPreferenceKey(Keys.booksLibrary) == Keys.librarySelectionNone
  }

  var podcastsLibraryPreferenceIsNone: Bool {
    normalizedLibraryPreferenceKey(Keys.podcastsLibrary) == Keys.librarySelectionNone
  }

  /// Browse/Reload: Fokus, sonst Primary.
  var booksCatalogLibrary: ABSLibrary? { focusedBooksLibrary ?? selectedBooksLibrary }
  /// Browse/Reload: Fokus, sonst Primary.
  var podcastCatalogLibrary: ABSLibrary? { focusedPodcastLibrary ?? selectedPodcastLibrary }

  var activeBookLibraries: [ABSLibrary] {
    let order = Dictionary(uniqueKeysWithValues: activeBooksLibraryIds.enumerated().map { ($1, $0) })
    return sortedBookLibraries
      .filter { activeBooksLibraryIds.contains($0.id) }
      .sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
  }

  var activePodcastLibraries: [ABSLibrary] {
    let order = Dictionary(uniqueKeysWithValues: activePodcastLibraryIds.enumerated().map { ($1, $0) })
    return sortedPodcastLibraries
      .filter { activePodcastLibraryIds.contains($0.id) }
      .sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
  }

  var activeBooksLibraryIdSet: Set<String> {
    Set(activeBooksLibraryIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
  }

  var activePodcastLibraryIdSet: Set<String> {
    Set(activePodcastLibraryIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
  }

  func isBooksLibraryActive(_ libraryId: String) -> Bool {
    let id = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return false }
    return activeBooksLibraryIdSet.contains(id)
  }

  func isPodcastLibraryActive(_ libraryId: String) -> Bool {
    let id = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return false }
    return activePodcastLibraryIdSet.contains(id)
  }

  /// Settings: Library aktivieren/deaktivieren (Books). Primary bleibt in der aktiven Menge.
  func setBooksLibraryActive(_ libraryId: String, enabled: Bool) {
    let id = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, sortedBookLibraries.contains(where: { $0.id == id }) else { return }
    var next = activeBooksLibraryIds
    if enabled {
      if !next.contains(id) { next.append(id) }
      applyActiveBooksLibraryIds(next)
      Task { await loadStartDashboard(force: true) }
      return
    }
    next.removeAll { $0 == id }
    let primaryId = selectedBooksLibrary?.id
    if primaryId == id {
      if let replacement = next.first.flatMap({ rid in sortedBookLibraries.first(where: { $0.id == rid }) }) {
        applyActiveBooksLibraryIds(next)
        selectBooksLibrary(replacement, navigateToCatalog: false)
        Task { await reloadLibrary(reset: true) }
      } else {
        applyActiveBooksLibraryIds([])
        clearBooksLibrarySelection()
      }
      return
    }
    applyActiveBooksLibraryIds(next)
    if focusedBooksLibrary?.id == id {
      resetFocusedBooksLibraryToPrimaryOrFirstActive()
      Task { await reloadLibrary(reset: true) }
    }
    Task { await loadStartDashboard(force: true) }
  }

  /// Settings: Library aktivieren/deaktivieren (Podcasts).
  func setPodcastLibraryActive(_ libraryId: String, enabled: Bool) {
    let id = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, sortedPodcastLibraries.contains(where: { $0.id == id }) else { return }
    var next = activePodcastLibraryIds
    if enabled {
      if !next.contains(id) { next.append(id) }
      applyActivePodcastLibraryIds(next)
      Task { await loadStartDashboard(force: true) }
      return
    }
    next.removeAll { $0 == id }
    let primaryId = selectedPodcastLibrary?.id
    if primaryId == id {
      if let replacement = next.first.flatMap({ rid in sortedPodcastLibraries.first(where: { $0.id == rid }) }) {
        applyActivePodcastLibraryIds(next)
        selectPodcastLibrary(replacement, navigateToCatalog: false)
        Task { await reloadPodcastLibrary(reset: true) }
      } else {
        applyActivePodcastLibraryIds([])
        clearPodcastLibrarySelection()
      }
      return
    }
    applyActivePodcastLibraryIds(next)
    if focusedPodcastLibrary?.id == id {
      resetFocusedPodcastLibraryToPrimaryOrFirstActive()
      Task { await reloadPodcastLibrary(reset: true) }
    }
    Task { await loadStartDashboard(force: true) }
  }

  /// Nav-Dropdown: nur Katalog-Fokus wechseln — Primary bleibt unverändert.
  func focusBooksLibrary(_ lib: ABSLibrary) {
    guard lib.isBookLibrary, activeBooksLibraryIdSet.contains(lib.id) else { return }
    if focusedBooksLibrary?.id == lib.id {
      if focusedBooksLibrary?.name != lib.name { focusedBooksLibrary = lib }
      return
    }
    focusedBooksLibrary = lib
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    libraryCatalogQuickFilter = nil
    booksBrowseSection = .books
    resetBooksBrowseLists()
    restoreBooksCatalogAndHomeFromLocalStore(libraryIdOverride: lib.id)
    restoreAllBrowseListsFromLocalStore()
    Task { await reloadLibrary(reset: true) }
  }

  /// Nav-Dropdown: nur Katalog-Fokus wechseln — Primary bleibt unverändert.
  func focusPodcastLibrary(_ lib: ABSLibrary) {
    guard lib.isPodcastLibrary, activePodcastLibraryIdSet.contains(lib.id) else { return }
    if focusedPodcastLibrary?.id == lib.id {
      if focusedPodcastLibrary?.name != lib.name { focusedPodcastLibrary = lib }
      return
    }
    focusedPodcastLibrary = lib
    podcastSelectedShowId = nil
    podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    podcastFilteredEpisodes = []
    restorePodcastCatalogFromLocalStore(libraryIdOverride: lib.id)
    Task { await reloadPodcastLibrary(reset: true) }
  }

  private func activeBooksLibraryIdsDefaultsKey() -> String {
    if let key = activeAccountKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
      return "\(Keys.activeBooksLibraryIds).\(key)"
    }
    return Keys.activeBooksLibraryIds
  }

  private func activePodcastLibraryIdsDefaultsKey() -> String {
    if let key = activeAccountKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
      return "\(Keys.activePodcastLibraryIds).\(key)"
    }
    return Keys.activePodcastLibraryIds
  }

  private func applyActiveBooksLibraryIds(_ ids: [String]) {
    let normalized = ids
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var unique: [String] = []
    for id in normalized where !unique.contains(id) { unique.append(id) }
    activeBooksLibraryIds = unique
    if let data = ActiveLibraryIdsStore.encode(unique) {
      UserDefaults.standard.set(data, forKey: activeBooksLibraryIdsDefaultsKey())
    } else {
      UserDefaults.standard.removeObject(forKey: activeBooksLibraryIdsDefaultsKey())
    }
    syncStoredAccountFromSession(markActive: false)
  }

  private func applyActivePodcastLibraryIds(_ ids: [String]) {
    let normalized = ids
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    var unique: [String] = []
    for id in normalized where !unique.contains(id) { unique.append(id) }
    activePodcastLibraryIds = unique
    if let data = ActiveLibraryIdsStore.encode(unique) {
      UserDefaults.standard.set(data, forKey: activePodcastLibraryIdsDefaultsKey())
    } else {
      UserDefaults.standard.removeObject(forKey: activePodcastLibraryIdsDefaultsKey())
    }
    syncStoredAccountFromSession(markActive: false)
  }

  private func loadActiveLibraryIdsFromUserDefaults() {
    activeBooksLibraryIds = ActiveLibraryIdsStore.decode(
      UserDefaults.standard.data(forKey: activeBooksLibraryIdsDefaultsKey()))
    activePodcastLibraryIds = ActiveLibraryIdsStore.decode(
      UserDefaults.standard.data(forKey: activePodcastLibraryIdsDefaultsKey()))
    loadActiveEbooksLibraryIdsFromUserDefaults()
  }

  /// Nach Server-Libraries: Active-Sets migrieren/bereinigen und Fokus auf Primary setzen.
  private func reconcileActiveLibraryIdsWithServerLibraries() {
    loadActiveLibraryIdsFromUserDefaults()

    // Ohne Serverliste nicht bereinigen — sonst filtert `valid*` alles weg und die Migration
    // persistiert nur noch die Primary (typisch nach Offline→Online-Race mit leerem/stalem Cache).
    guard !libraries.isEmpty else { return }

    let validBooks = Set(sortedBookLibraries.map(\.id))
    if !validBooks.isEmpty {
      var booksIds = activeBooksLibraryIds.filter { validBooks.contains($0) }
      if booksLibraryPreferenceIsNone {
        booksIds = []
      } else if booksIds.isEmpty {
        // Migration: nur Primary aktiv, alle übrigen default inaktiv.
        if let primary = selectedBooksLibrary?.id, validBooks.contains(primary) {
          booksIds = [primary]
        }
      } else if let primary = selectedBooksLibrary?.id, validBooks.contains(primary),
        !booksIds.contains(primary)
      {
        booksIds.insert(primary, at: 0)
      }
      if booksIds != activeBooksLibraryIds {
        applyActiveBooksLibraryIds(booksIds)
      } else {
        activeBooksLibraryIds = booksIds
      }
    }

    let validPods = Set(sortedPodcastLibraries.map(\.id))
    if !validPods.isEmpty {
      var podIds = activePodcastLibraryIds.filter { validPods.contains($0) }
      if podcastsLibraryPreferenceIsNone {
        podIds = []
      } else if podIds.isEmpty {
        if let primary = selectedPodcastLibrary?.id, validPods.contains(primary) {
          podIds = [primary]
        }
      } else if let primary = selectedPodcastLibrary?.id, validPods.contains(primary),
        !podIds.contains(primary)
      {
        podIds.insert(primary, at: 0)
      }
      if podIds != activePodcastLibraryIds {
        applyActivePodcastLibraryIds(podIds)
      } else {
        activePodcastLibraryIds = podIds
      }
    }

    resetFocusedBooksLibraryToPrimaryOrFirstActive()
    resetFocusedPodcastLibraryToPrimaryOrFirstActive()
    reconcileActiveEbooksLibraryIdsWithServerLibraries()
  }

  func resetFocusedBooksLibraryToPrimaryOrFirstActive() {
    if let primary = selectedBooksLibrary, activeBooksLibraryIdSet.contains(primary.id) {
      focusedBooksLibrary = primary
    } else if let first = activeBookLibraries.first {
      focusedBooksLibrary = first
    } else {
      focusedBooksLibrary = nil
    }
  }

  func resetFocusedPodcastLibraryToPrimaryOrFirstActive() {
    if let primary = selectedPodcastLibrary, activePodcastLibraryIdSet.contains(primary.id) {
      focusedPodcastLibrary = primary
    } else if let first = activePodcastLibraries.first {
      focusedPodcastLibrary = first
    } else {
      focusedPodcastLibrary = nil
    }
  }

  private static func loadShowPodcastsTabCached() -> Bool {
    if let cached = UserDefaults.standard.object(forKey: Keys.showPodcastsTab) as? Bool {
      return cached
    }
    let podKey =
      UserDefaults.standard.string(forKey: Keys.podcastsLibrary)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return podKey != Keys.librarySelectionNone
  }

  private static func loadShowAudiobooksTabCached() -> Bool {
    if let cached = UserDefaults.standard.object(forKey: Keys.showAudiobooksTab) as? Bool {
      return cached
    }
    let booksKey =
      UserDefaults.standard.string(forKey: Keys.booksLibrary)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return booksKey != Keys.librarySelectionNone
  }

  private func setShowPodcastsTab(_ visible: Bool) {
    if isAppBootstrapInProgress { return }
    if showPodcastsTab != visible {
      showPodcastsTab = visible
    }
  }

  private func setShowAudiobooksTab(_ visible: Bool) {
    if isAppBootstrapInProgress { return }
    if showAudiobooksTab != visible {
      showAudiobooksTab = visible
    }
  }

  /// Tab-Bar-Struktur erst nach Bootstrap aktualisieren (Offline-Button auf Home bleibt sichtbar).
  func flushTabVisibilityAfterBootstrap() {
    syncAudiobooksTabVisibilityFromLibraries()
    syncEbooksTabVisibilityFromLibraries()
    syncPodcastsTabVisibilityFromLibraries()
  }

  /// Nach Server-Fetch: Tab-Sichtbarkeit mit Bibliotheksliste abgleichen und cachen.
  private func syncPodcastsTabVisibilityFromLibraries() {
    if isAppBootstrapInProgress { return }
    // Ohne geladene Bibliotheksliste (z. B. Offline-Kaltstart ohne Cache) gecachten Zustand behalten.
    if libraries.isEmpty { return }
    if podcastsLibraryPreferenceIsNone {
      setShowPodcastsTab(false)
    } else {
      setShowPodcastsTab(!sortedPodcastLibraries.isEmpty)
    }
  }

  private func syncAudiobooksTabVisibilityFromLibraries() {
    if isAppBootstrapInProgress { return }
    // Ohne geladene Bibliotheksliste (z. B. Offline-Kaltstart ohne Cache) gecachten Zustand behalten.
    if libraries.isEmpty { return }
    if booksLibraryPreferenceIsNone {
      setShowAudiobooksTab(false)
    } else {
      setShowAudiobooksTab(!sortedBookLibraries.isEmpty)
    }
  }

  private func normalizedLibraryPreferenceKey(_ key: String) -> String {
    UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// Einmalige Migration von `abstand_catalog_items_sort` → Feld + absteigend-Flag.
  private static func loadCatalogSortState() -> (field: CatalogSortField, descending: Bool) {
    let legacy = UserDefaults.standard.string(forKey: Keys.legacyCatalogItemsSort) ?? ""
    if !legacy.isEmpty {
      UserDefaults.standard.removeObject(forKey: Keys.legacyCatalogItemsSort)
      let migrated: (CatalogSortField, Bool)? = {
        switch legacy {
        case "titleAsc": return (.title, false)
        case "titleDesc": return (.title, true)
        case "authorNameAsc": return (.authorName, false)
        case "authorNameDesc": return (.authorName, true)
        case "authorNameLFAsc": return (.authorNameLF, false)
        case "authorNameLFDesc": return (.authorNameLF, true)
        case "addedAtNewest": return (.addedAt, true)
        case "addedAtOldest": return (.addedAt, false)
        case "publishedYearNewest": return (.publishedYear, true)
        case "publishedYearOldest": return (.publishedYear, false)
        case "durationLongest": return (.duration, true)
        case "durationShortest": return (.duration, false)
        case "sizeLargest": return (.size, true)
        case "sizeSmallest": return (.size, false)
        case "birthtimeNewest": return (.birthtimeMs, true)
        case "birthtimeOldest": return (.birthtimeMs, false)
        case "mtimeNewest": return (.mtimeMs, true)
        case "mtimeOldest": return (.mtimeMs, false)
        case "progressUpdated": return (.progress, true)
        case "progressCreated": return (.progressCreatedAt, true)
        case "progressFinished": return (.progressFinishedAt, true)
        case "randomOrder": return (.random, false)
        default: return nil
        }
      }()
      if let migrated {
        UserDefaults.standard.set(migrated.0.rawValue, forKey: Keys.catalogSortField)
        UserDefaults.standard.set(migrated.1, forKey: Keys.catalogSortDescending)
        return (field: migrated.0, descending: migrated.1)
      }
    }
    let raw = UserDefaults.standard.string(forKey: Keys.catalogSortField) ?? ""
    let field = CatalogSortField(rawValue: raw) ?? .title
    let descending = UserDefaults.standard.bool(forKey: Keys.catalogSortDescending)
    return (field: field, descending: descending)
  }

  /// Podcast-Sort aus UserDefaults; alte Buch-`CatalogSortField`-Werte werden auf gültige Podcast-API-Keys gemappt.
  private static func loadPodcastCatalogSortState() -> (field: PodcastCatalogSortField, descending: Bool) {
    if UserDefaults.standard.object(forKey: Keys.podcastCatalogSortField) != nil {
      let raw = UserDefaults.standard.string(forKey: Keys.podcastCatalogSortField) ?? ""
      let field = migratePodcastCatalogSortField(raw: raw)
      let descending = UserDefaults.standard.bool(forKey: Keys.podcastCatalogSortDescending)
      return (field: field, descending: descending)
    }
    let bookRaw = UserDefaults.standard.string(forKey: Keys.catalogSortField) ?? ""
    let field = migratePodcastCatalogSortFromBookCatalog(CatalogSortField(rawValue: bookRaw) ?? .title)
    let descending = UserDefaults.standard.bool(forKey: Keys.catalogSortDescending)
    UserDefaults.standard.set(field.rawValue, forKey: Keys.podcastCatalogSortField)
    UserDefaults.standard.set(descending, forKey: Keys.podcastCatalogSortDescending)
    return (field: field, descending: descending)
  }

  private static func migratePodcastCatalogSortField(raw: String) -> PodcastCatalogSortField {
    if let field = PodcastCatalogSortField(rawValue: raw) { return field }
    if let book = CatalogSortField(rawValue: raw) {
      return migratePodcastCatalogSortFromBookCatalog(book)
    }
    switch raw {
    case "media.metadata.title": return .title
    case "media.metadata.author", "media.metadata.authorName", "media.metadata.authorNameLF": return .author
    case "media.numTracks", "media.duration": return .numEpisodes
    case "addedAt": return .addedAt
    case "size": return .size
    // „File created/modified“ gibt es für Podcasts nicht mehr (siehe `PodcastCatalogSortField`).
    case "birthtimeMs": return .addedAt
    case "mtimeMs": return .updatedAt
    case "random": return .random
    default: return .title
    }
  }

  /// Entspricht `checkUpdateLibrarySortFilter` in der Audiobookshelf-Web-UI.
  private static func migratePodcastCatalogSortFromBookCatalog(_ book: CatalogSortField)
    -> PodcastCatalogSortField
  {
    switch book {
    case .authorName, .authorNameLF: return .author
    case .addedAt: return .addedAt
    case .size: return .size
    case .birthtimeMs: return .addedAt
    case .mtimeMs: return .updatedAt
    case .duration: return .numEpisodes
    case .random: return .random
    case .title, .publishedYear, .progress, .progressCreatedAt, .progressFinishedAt: return .title
    }
  }

  private static func loadBrowseAuthorsSortState() -> (field: BooksBrowseAuthorsSortField, descending: Bool) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseAuthorsSortField) ?? ""
    let field = BooksBrowseAuthorsSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseAuthorsSortDescending)
    return (field, descending)
  }

  private static func loadBrowseNarratorsSortState() -> (field: BooksBrowseNarratorsSortField, descending: Bool) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseNarratorsSortField) ?? ""
    let field = BooksBrowseNarratorsSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseNarratorsSortDescending)
    return (field, descending)
  }

  private static func loadBrowseSeriesSortState() -> (field: BooksBrowseSeriesSortField, descending: Bool) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseSeriesSortField) ?? ""
    let field = BooksBrowseSeriesSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseSeriesSortDescending)
    return (field, descending)
  }

  private static func loadBrowseCollectionsSortState() -> (
    field: BooksBrowseCollectionsSortField, descending: Bool
  ) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseCollectionsSortField) ?? ""
    let field = BooksBrowseCollectionsSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseCollectionsSortDescending)
    return (field, descending)
  }

  private static func loadBrowseGenresSortState() -> (field: BooksBrowseFacetSortField, descending: Bool) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseGenresSortField) ?? ""
    let field = BooksBrowseFacetSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseGenresSortDescending)
    return (field, descending)
  }

  private static func loadBrowseTagsSortState() -> (field: BooksBrowseFacetSortField, descending: Bool) {
    let raw = UserDefaults.standard.string(forKey: Keys.browseTagsSortField) ?? ""
    let field = BooksBrowseFacetSortField(rawValue: raw) ?? .name
    let descending = UserDefaults.standard.bool(forKey: Keys.browseTagsSortDescending)
    return (field, descending)
  }

  /// Aktualisiert Fortschritt und Lesezeichen vom Server (`POST /api/authorize`).
  func refreshProgressFromServer() async {
    guard mayUseServerNetwork, let c = client else { return }
    let epoch = accountSessionEpoch
    authorizeApplyGeneration &+= 1
    let authorizeGeneration = authorizeApplyGeneration
    ensureLocalProgressLoaded()
    do {
      let auth = try await c.authorize()
      guard accountSessionEpoch == epoch,
        authorizeApplyGeneration == authorizeGeneration,
        mayUseServerNetwork
      else { return }
      isServerReachable = true
      applyAuthorizeSession(auth)
      let t = auth.user.token
      if refreshToken.isEmpty, !t.isEmpty {
        token = t
        UserDefaults.standard.set(t, forKey: Keys.token)
        await c.setToken(t)
      }
    } catch {
      // 401/403 und abgebrochene Requests sind kein Erreichbarkeits-Signal.
      if !isAuthHTTPStatus(error), !AbstandErrorFilter.isBenignCancellation(error) {
        isServerReachable = false
      }
    }
  }

  /// Settings: Bibliotheken vom Server; Kataloge nur bei `reloadCatalogs` oder nach Offline.
  /// Rückgabewert: `true` bei Erfolg — Aufrufer können damit einen Retry einplanen (z. B. nach Offline-Wechsel).
  @discardableResult
  func reloadSettingsTab(reloadCatalogs: Bool = false) async -> Bool {
    guard let c = client else { return false }
    do {
      applyLibrariesFromServer(try await c.libraries())
      // Gleiche Auswahl-/Active-Set-Bindung wie nach Login/Bootstrap — sonst bleiben nach
      // Offline→Online Fokus/Active-Sets auf einem veralteten Stand (nur Primary sichtbar).
      let defaultLibId = UserDefaults.standard.string(forKey: Keys.userDefaultLibraryId)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      await resolveLibrariesAfterServerFetch(
        userDefaultLibraryId: (defaultLibId?.isEmpty == false) ? defaultLibId : nil
      )

      guard reloadCatalogs else { return true }
      async let pod: Void = reloadPodcastLibrary(reset: true)
      async let lib: Void = reloadLibrary(reset: true)
      _ = await (pod, lib)
      return true
    } catch {
      publishErrorUnlessBenignCancellation(error)
      return false
    }
  }

  /// Kurz nach Netzverlust: Position lokal sichern und Continue-Regal reparieren (ohne Server).
  func handleNetworkBecameUnreachable() {
    recordActivePlaybackProgressLocally(markPendingServerSync: true)
    ensureLocalProgressLoaded()
    if !startShelves.isEmpty {
      repairContinueListeningShelfFromLocalProgressOnly()
    }
    // Persist nicht blockierend im Path-Handler — Generation schützt vor veraltetem Write.
    persistProgressToLocalStore()
  }

  /// Lädt Home-Regale: online `/personalized` + `items-in-progress`; offline nur Cache + lokaler Fortschritt.
  /// `skipAuthorizeRefresh`: nach frischem `authorize` in Bootstrap/Login — kein zweites `/authorize`.
  /// `force`: Netzwerk-Refresh auch wenn Regale schon da sind (Pull-to-Refresh, Bootstrap, Settings).
  /// `forPullToRefresh`: expliziter Pull — Netz trotz PathMonitor versuchen, Fehler anzeigen.
  /// `replaceContinueShelves`: Continue Listening neu aus Server aufbauen (Offline→Online, Pull-to-Refresh).
  @discardableResult
  func loadStartDashboard(
    skipAuthorizeRefresh: Bool = false,
    force: Bool = false,
    forPullToRefresh: Bool = false,
    replaceContinueShelves: Bool = false
  ) async -> ContinueRefreshAttemptResult {
    await awaitHomeLaunchLocalRestore()
    ensureLocalProgressLoaded()

    // Tab-Wechsel / erneutes onAppear: `startShelves` aus init/Cache behalten, kein Reload.
    if !force, !offlineHomeUIActive, !startShelves.isEmpty {
      return ContinueRefreshAttemptResult()
    }

    startDashboardGeneration &+= 1
    let dashboardGeneration = startDashboardGeneration
    let shouldReplaceContinue = forPullToRefresh || replaceContinueShelves

    var result = ContinueRefreshAttemptResult()
    var didApplyOnlineStartDashboard = false
    defer {
      // Nur die aktuellste Dashboard-Ladung darf Post-Processing anstoßen.
      if startDashboardGeneration == dashboardGeneration {
        scheduleStartDashboardPostProcessing(
          includeEbookShelfRefresh: !didApplyOnlineStartDashboard,
          skipContinueSync: didApplyOnlineStartDashboard
        )
      }
    }
    if offlineHomeUIActive {
      ensureLocalProgressLoaded()
      guard startDashboardGeneration == dashboardGeneration else { return result }
      applyOfflineStartDashboard()
      return result
    }
    if forPullToRefresh {
      restoreServerClientIfNeeded()
    }
    guard let c = client else {
      applyCachedStartDashboard()
      if forPullToRefresh {
        errorMessage = String(localized: "Not connected to the server.")
      }
      return result
    }
    if !forPullToRefresh, !isNetworkReachable {
      applyCachedStartDashboard()
      return result
    }
    if startShelves.isEmpty {
      applyCachedStartDashboard()
    }
    result.attemptedNetwork = true
    do {
      let bookLibraryIds: [String] = {
        let active = activeBooksLibraryIds.filter {
          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !active.isEmpty { return active }
        if let id = selectedBooksLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
          return [id]
        }
        return []
      }()
      if !bookLibraryIds.isEmpty {
        async let inProgressTask = c.itemsInProgressWithRawData(limit: 80)
        let progressSync: Task<Void, Never>? =
          skipAuthorizeRefresh
          ? nil
          : Task { await refreshProgressFromServer() }
        var mergedParsed: [ABSStartShelfSection] = []
        for libraryId in bookLibraryIds {
          let data = try await c.personalizedShelves(libraryId: libraryId, limit: 14)
          let parsed = await Task.detached {
            ABSAPIClient.parsePersonalizedStartShelves(data: data)
          }.value
          mergedParsed = mergePersonalizedStartShelves(mergedParsed, with: parsed)
        }
        let inProgressPacked = try await inProgressTask
        if let progressSync { await progressSync.value }
        guard startDashboardGeneration == dashboardGeneration, !offlineHomeUIActive else { return result }
        updateStartSettingsCategoryList(parsed: mergedParsed)
        // `force` nur: Early-Exit umgehen. Continue-Replace bei Pull-to-Refresh oder
        // Offline→Online — Hintergrund-Refresh bleibt sonst local-first.
        applyOnlineStartDashboard(
          parsed: mergedParsed,
          itemsInProgress: inProgressPacked.payload,
          replaceContinueShelves: shouldReplaceContinue
        )
        didApplyOnlineStartDashboard = true
        result.appliedOnline = true
        isServerReachable = true
        await Task.yield()
      } else {
        let progressSync: Task<Void, Never>? =
          skipAuthorizeRefresh
          ? nil
          : Task { await refreshProgressFromServer() }
        let inProgressPacked = try await c.itemsInProgressWithRawData(limit: 80)
        if let progressSync { await progressSync.value }
        guard startDashboardGeneration == dashboardGeneration, !offlineHomeUIActive else { return result }
        applyStartDashboardFromItemsInProgressOnly(inProgressPacked.payload)
        didApplyOnlineStartDashboard = true
        result.appliedOnline = true
        isServerReachable = true
        await Task.yield()
      }
    } catch {
      result.error = error
      // 401/403: Server hat geantwortet, nur Credentials falsch — Erreichbarkeit unberührt lassen.
      if !isAuthHTTPStatus(error), !AbstandErrorFilter.isBenignCancellation(error) {
        isServerReachable = false
      }
      if !skipAuthorizeRefresh {
        await refreshProgressFromServer()
      }
      guard startDashboardGeneration == dashboardGeneration else { return result }
      if !forPullToRefresh {
        applyCachedStartDashboard()
      }
      publishErrorUnlessBenignCancellation(error, forceDisplay: forPullToRefresh)
    }
    return result
  }

  /// Kaltstart: Der LocalStore-Restore ist alleiniger Erst-Schreiber von `startShelves`.
  /// Ohne dieses Warten laufen Restore und Netz-Apply parallel auf dieselbe Property — der später
  /// fertige Restore überschreibt dann frische Server-Regale mit dem alten Snapshot, und
  /// `loadStartDashboard` liest den Cache ein zweites Mal synchron auf dem MainActor.
  private func awaitHomeLaunchLocalRestore() async {
    guard let task = homeLaunchLocalRestoreTask else { return }
    await task.value
  }

  /// Personalisierte Regale mehrerer aktiver Books-Libraries zusammenführen (Dedup per Item-ID).
  private func mergePersonalizedStartShelves(
    _ base: [ABSStartShelfSection],
    with extra: [ABSStartShelfSection]
  ) -> [ABSStartShelfSection] {
    guard !base.isEmpty else { return extra }
    guard !extra.isEmpty else { return base }
    var byCategory: [String: ABSStartShelfSection] = [:]
    var order: [String] = []
    func ingest(_ shelves: [ABSStartShelfSection]) {
      for shelf in shelves {
        let key = shelf.category
        if var existing = byCategory[key] {
          let books = mergedShelfBooks(existing.books + shelf.books, category: key)
          let episodes = dedupePodcastEpisodesForHomeContinueList(
            existing.podcastEpisodes + shelf.podcastEpisodes)
          var authorsById: [String: ABSAuthorShelfEntity] = [:]
          for author in existing.authors + shelf.authors {
            authorsById[author.id] = author
          }
          var seriesById: [String: ABSLibrarySeriesListItem] = [:]
          for series in existing.series + shelf.series {
            seriesById[series.id] = series
          }
          existing = ABSStartShelfSection(
            id: existing.id,
            category: existing.category,
            displayTitle: existing.displayTitle.isEmpty ? shelf.displayTitle : existing.displayTitle,
            books: books,
            podcastEpisodes: episodes,
            authors: Array(authorsById.values),
            series: Array(seriesById.values)
          )
          byCategory[key] = existing
        } else {
          byCategory[key] = shelf
          order.append(key)
        }
      }
    }
    ingest(base)
    ingest(extra)
    return order.compactMap { byCategory[$0] }
  }

  /// Bücher eines Regals aus mehreren Bibliotheken zusammenführen — Reihenfolge je Regaltyp:
  /// nur Continue listening sortiert nach „zuletzt gehört“; „Recently added“ nach Hinzufügedatum.
  /// Vorher liefen alle Regale durch die Continue-Sortierung — gerade beendete Bücher rutschten
  /// dadurch in „Recently added“ vor soeben hinzugefügte.
  private func mergedShelfBooks(_ books: [ABSBook], category: String) -> [ABSBook] {
    if category == Self.homeContinueCategory || category == "itemsInProgressFallback" {
      return dedupeContinueListeningBooks(books)
    }
    var seen = Set<String>()
    var out = books.filter { seen.insert($0.id).inserted }
    if category == "newestItems" {
      // Stabil: ohne Datum bleiben Einträge in Server-Reihenfolge hinter den datierten.
      out = out.enumerated().sorted { lhs, rhs in
        switch (lhs.element.addedAt, rhs.element.addedAt) {
        case let (l?, r?) where l != r: return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.offset < rhs.offset
        }
      }.map(\.element)
    }
    return out
  }

  /// Schwere Home-Nacharbeit (Downloads, Continue, eBooks) — nicht synchron blockieren (Pull-to-Refresh / UI).
  private func scheduleStartDashboardPostProcessing(
    includeEbookShelfRefresh: Bool = true,
    skipContinueSync: Bool = false
  ) {
    startDashboardPostProcessingTask?.cancel()
    startDashboardPostProcessingTask = Task(priority: .utility) { @MainActor [weak self] in
      await Task.yield()
      guard let self, !Task.isCancelled else { return }
      self.refreshDownloadedShelfFromManifests()
      guard !self.offlineHomeUIActive else { return }
      await Task.yield()
      guard !Task.isCancelled else { return }
      self.repairContinueListeningShelfFromLocalProgressOnly()
      self.purgeForeignContinueListeningItems()
      if !skipContinueSync {
        self.syncContinueListeningShelvesWithProgress()
      }
      self.normalizeHomeContinueListeningShelves()
      guard includeEbookShelfRefresh else { return }
      await Task.yield()
      guard !Task.isCancelled else { return }
      self.refreshEbookContinueReadingShelf()
      await Task.yield()
      guard !Task.isCancelled else { return }
      await self.refreshNewestEpisodesShelf()
    }
  }

  private static func normalizedStartSettingsCategory(_ category: String) -> String {
    category == "itemsInProgressFallback" ? homeContinueCategory : category
  }

  private func migrateStartDisabledCategoriesIfNeeded() {
    guard startDisabledCategories.contains("itemsInProgressFallback") else { return }
    var next = startDisabledCategories
    next.insert(Self.homeContinueCategory)
    next.remove("itemsInProgressFallback")
    startDisabledCategories = next
    UserDefaults.standard.set(Array(next), forKey: Keys.startDisabledCategories)
  }

  func isStartCategoryEnabled(_ category: String) -> Bool {
    !startDisabledCategories.contains(Self.normalizedStartSettingsCategory(category))
  }

  /// Home-Browse-Leiste: nur Dashboard (alle Regale). Stats liegt in Settings.
  /// Offline: nur Dashboard (Continue aus Downloads).
  var homeBrowseStripRows: [(category: String, label: String)] {
    if offlineHomeUIActive {
      return [
        (
          ABSStartShelfLocalization.homeBrowseContinueSectionID,
          ABSStartShelfLocalization.homeBrowseContinueStripLabel
        )
      ]
    }
    guard isAnyHomeBrowseContinueShelfEnabled else { return [] }
    return [
      (
        ABSStartShelfLocalization.homeBrowseContinueSectionID,
        ABSStartShelfLocalization.homeBrowseContinueStripLabel
      )
    ]
  }

  var homeBrowseStripCategoryIDs: [String] {
    homeBrowseStripRows.map(\.category)
  }

  /// Mindestens ein Home-Regal (Settings → Appearance → Home) ist eingeschaltet.
  var isAnyHomeBrowseContinueShelfEnabled: Bool {
    startSettingsCategoryList.contains { isStartCategoryEnabled($0.category) }
  }

  func startShelf(forCategory category: String) -> ABSStartShelfSection? {
    guard let shelf = startShelves.first(where: { $0.category == category }) else { return nil }
    guard category == "newestItems" else { return shelf }
    // „Recently added“: beendete Titel ausblenden (Render-Zeit → reagiert auf `progressByItemId`, gilt auch offline).
    // Podcast-Shows haben keinen Fortschrittseintrag und bleiben; Episoden-Zeilen werden einzeln geprüft.
    let books = shelf.books.filter { !isStartShelfItemFinished(progressKey: $0.id) }
    let episodes = shelf.podcastEpisodes.filter { !isStartShelfItemFinished(progressKey: $0.progressLookupKey) }
    guard books.count != shelf.books.count || episodes.count != shelf.podcastEpisodes.count else { return shelf }
    return ABSStartShelfSection(
      id: shelf.id, category: shelf.category, displayTitle: shelf.displayTitle,
      books: books, podcastEpisodes: episodes, authors: shelf.authors, series: shelf.series)
  }

  /// Beendet = `isFinished` bzw. lokal als beendet markiert (wie Continue listening); bei eBooks zusätzlich Server-Lesefortschritt ≥ 99,5 %.
  private func isStartShelfItemFinished(progressKey: String) -> Bool {
    if isLocallyMarkedFinished(progressKey: progressKey) { return true }
    if let f = progressByItemId[progressKey]?.ebookProgress, f.isFinite, f >= 0.995 { return true }
    return false
  }

  /// Regale für einen Home-Menüpunkt.
  /// `continue` = alle eingeschalteten Settings-Regale (Reihenfolge wie Appearance → Home).
  func startShelves(forHomeBrowseSection sectionID: String) -> [ABSStartShelfSection] {
    if sectionID == ABSStartShelfLocalization.homeBrowseContinueSectionID {
      return startSettingsCategoryList.compactMap { row in
        guard isStartCategoryEnabled(row.category) else { return nil }
        return startShelf(forCategory: row.category)
      }
    }
    // Legacy: früherer „Recent“-Pill — Inhalte liegen jetzt unter Continue.
    if sectionID == ABSStartShelfLocalization.homeBrowseRecentSectionID {
      return ABSStartShelfLocalization.homeBrowseRecentCategories.compactMap { cat in
        guard isStartCategoryEnabled(cat) else { return nil }
        return startShelf(forCategory: cat)
      }
    }
    if let shelf = startShelf(forCategory: sectionID) { return [shelf] }
    return []
  }

  func selectHomeBrowseSection(_ category: String) {
    guard homeBrowseStripCategoryIDs.contains(category) else { return }
    homeBrowseCategory = category
    UserDefaults.standard.set(category, forKey: Keys.homeBrowseCategory)
  }

  func clampHomeBrowseSectionIfNeeded() {
    // Frühere eigene Pills (Continue-Unterregale, Recent, Recommended, Stats, …) → Dashboard.
    let mapsIntoContinue =
      ABSStartShelfLocalization.isHomeBrowseContinueCategory(homeBrowseCategory)
      || ABSStartShelfLocalization.isHomeBrowseRecentCategory(homeBrowseCategory)
      || ABSStartShelfLocalization.isHomeBrowseStatsCategory(homeBrowseCategory)
      || homeBrowseCategory == ABSStartShelfLocalization.homeBrowseRecentSectionID
      || startSettingsCategoryList.contains(where: { $0.category == homeBrowseCategory })
    if mapsIntoContinue {
      homeBrowseCategory = ABSStartShelfLocalization.homeBrowseContinueSectionID
      UserDefaults.standard.set(homeBrowseCategory, forKey: Keys.homeBrowseCategory)
    }
    let ids = homeBrowseStripCategoryIDs
    guard !ids.isEmpty else { return }
    guard !ids.contains(homeBrowseCategory) else { return }
    let fallback =
      ids.contains(ABSStartShelfLocalization.homeBrowseContinueSectionID)
      ? ABSStartShelfLocalization.homeBrowseContinueSectionID
      : ids[0]
    homeBrowseCategory = fallback
    UserDefaults.standard.set(fallback, forKey: Keys.homeBrowseCategory)
  }

  func setStartCategoryEnabled(_ category: String, enabled: Bool) {
    var next = startDisabledCategories
    if enabled {
      next.remove(category)
    } else {
      next.insert(category)
    }
    startDisabledCategories = next
    UserDefaults.standard.set(Array(startDisabledCategories), forKey: Keys.startDisabledCategories)
    clampHomeBrowseSectionIfNeeded()
    // „Your Listening“ ist kein Server-Regal — Umschalten braucht keinen Dashboard-Reload.
    guard category != Self.listeningSummaryCategory else { return }
    Task { await loadStartDashboard(force: true) }
  }

  /// Home-Settings: Zeilen umsortieren — Continue listening bleibt immer erste Zeile.
  func moveStartSettingsCategory(fromOffsets source: IndexSet, toOffset destination: Int) {
    var cats = startSettingsCategoryList.map(\.category)
    guard !cats.isEmpty else { return }
    if source.contains(0) { return }
    var dest = destination
    if dest == 0 { dest = 1 }
    cats.move(fromOffsets: source, toOffset: dest)
    applyStartCategoryOrderKeepingContinueFirst(cats)
  }

  /// Drag-and-Drop innerhalb der Settings-Cards: `from` vor `onto` schieben.
  func moveStartSettingsCategory(dragging fromId: String, onto toId: String) {
    var cats = startSettingsCategoryList.map(\.category)
    guard fromId != Self.homeContinueCategory,
      toId != Self.homeContinueCategory,
      let from = cats.firstIndex(of: fromId),
      let to = cats.firstIndex(of: toId),
      from != to
    else { return }
    cats.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    applyStartCategoryOrderKeepingContinueFirst(cats)
  }

  private func applyStartCategoryOrderKeepingContinueFirst(_ order: [String]) {
    var cats = order.filter { $0 != Self.homeContinueCategory }
    cats.insert(Self.homeContinueCategory, at: 0)
    persistStartCategoryOrder(cats)
    refreshStartSettingsCategoryListLabels()
  }

  private func persistStartCategoryOrder(_ order: [String]) {
    startCategoryOrder = order
    if let data = ActiveLibraryIdsStore.encode(order) {
      UserDefaults.standard.set(data, forKey: Keys.startCategoryOrder)
    } else {
      UserDefaults.standard.removeObject(forKey: Keys.startCategoryOrder)
    }
  }

  /// Schalter-Reihenfolge: Continue listening zuerst, dann Nutzer-Order, Podcast-„New episodes“ nur mit Primary.
  private func effectiveStartSettingsCategoryOrder() -> [String] {
    var available = ABSStartShelfLocalization.settingsCategoryOrder
    if !available.contains("continueEbooks") {
      // „Continue reading“ hinter „Your Listening“ — die Karte stand schon immer direkt unter Continue listening.
      if let idx = available.firstIndex(of: Self.listeningSummaryCategory) {
        available.insert("continueEbooks", at: idx + 1)
      } else if let idx = available.firstIndex(of: Self.homeContinueCategory) {
        available.insert("continueEbooks", at: idx + 1)
      } else {
        available.insert("continueEbooks", at: 0)
      }
    }
    let showNewestEpisodes =
      selectedPodcastLibrary != nil
      && !podcastsLibraryPreferenceIsNone
    if showNewestEpisodes {
      if !available.contains(Self.newestEpisodesCategory) {
        if let idx = available.firstIndex(of: "continueEbooks") {
          available.insert(Self.newestEpisodesCategory, at: idx + 1)
        } else if let idx = available.firstIndex(of: Self.homeContinueCategory) {
          available.insert(Self.newestEpisodesCategory, at: idx + 1)
        } else {
          available.append(Self.newestEpisodesCategory)
        }
      }
    } else {
      available.removeAll { $0 == Self.newestEpisodesCategory }
    }

    let savedTail = startCategoryOrder.filter {
      $0 != Self.homeContinueCategory && available.contains($0)
    }
    var remaining = available.filter { $0 != Self.homeContinueCategory }
    var result = [Self.homeContinueCategory]
    // Gespeicherte Reihenfolge aus der Zeit vor der „Your Listening“-Zeile: Karte bleibt direkt unter
    // Continue listening (wie bisher auf Home) statt neu ans Ende zu rutschen.
    if !startCategoryOrder.isEmpty, !startCategoryOrder.contains(Self.listeningSummaryCategory),
      remaining.contains(Self.listeningSummaryCategory)
    {
      result.append(Self.listeningSummaryCategory)
      remaining.removeAll { $0 == Self.listeningSummaryCategory }
    }
    for id in savedTail {
      guard remaining.contains(id) else { continue }
      result.append(id)
      remaining.removeAll { $0 == id }
    }
    result.append(contentsOf: remaining)
    return result
  }

  private func updateStartSettingsCategoryList(parsed: [ABSStartShelfSection]) {
    var fromServer: [String: String] = [:]
    for s in parsed {
      fromServer[s.category] = s.displayTitle
    }
    startSettingsCategoryList = effectiveStartSettingsCategoryOrder().map { cat in
      let label = ABSStartShelfLocalization.displayTitle(
        category: cat,
        serverLabel: fromServer[cat] ?? ""
      )
      return (category: cat, label: label)
    }
    clampHomeBrowseSectionIfNeeded()
  }

  func refreshStartSettingsCategoryListLabels() {
    let labels = Dictionary(uniqueKeysWithValues: startSettingsCategoryList.map { ($0.category, $0.label) })
    startSettingsCategoryList = effectiveStartSettingsCategoryOrder().map { cat in
      (
        category: cat,
        label: labels[cat]
          ?? ABSStartShelfLocalization.displayTitle(category: cat, serverLabel: "")
      )
    }
    clampHomeBrowseSectionIfNeeded()
  }

  /// Home-Regale „Continue reading“ / „Continue series“ aus lokalem Readium-Fortschritt.
  /// Offline: `applyOfflineStartDashboard()` ist alleiniger Eigentümer von `startShelves` (nur Downloads) —
  /// diese Regale würden sonst auch nicht heruntergeladene eBooks mit Fortschritt einschleusen.
  func refreshEbookContinueReadingShelf() {
    guard !offlineHomeUIActive else { return }
    ensureEbookLocalSessionIfNeeded()
    injectEbookContinueReadingShelfIfNeeded()
  }

  /// Item-IDs mit Lesefortschritt (Server-Progress + lokale Readium-Dateien).
  private func inProgressEbookLibraryItemIds() -> [String] {
    var seen = Set<String>()
    var ids: [String] = []
    func absorb(_ raw: String) {
      let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !id.isEmpty, seen.insert(id).inserted else { return }
      guard let fraction = ebookDisplayProgressFraction(libraryItemId: id),
        fraction > 0.005, fraction < 0.995
      else { return }
      ids.append(id)
    }
    for progress in progressByItemId.values where progress.episodeId == nil {
      absorb(progress.libraryItemId)
    }
    for id in EbookLocalStore.inProgressLibraryItemIds() {
      absorb(id)
    }
    return ids
  }

  /// Kaltstart: Beide Continue-Regale live aus dem lokalen Fortschritt aufbauen.
  /// Dadurch ist „Continue reading“ nicht mehr von einem separaten Rank-Snapshot abhängig.
  private func applyHomeContinueCacheFromLocalStore() {
    // Offline-Home: keine Online-/Cache-Continue-Merges (sonst nicht-heruntergeladene Titel).
    guard !offlineHomeUIActive else { return }
    if let context = currentLocalLibraryMainContext(),
      let payload = LocalLibraryQueries.itemsInProgressPayload(context: context, limit: 80)
    {
      ensureContinueListeningShelfIfMissing(itemsInProgress: payload)
      mergeServerAudiobooksIntoContinueShelves(payload)
      mergeServerPodcastEpisodesIntoContinueShelves(payload)
    }
    refreshEbookContinueReadingShelf()
  }

  /// Home-Regale (inkl. gemergter Continue-Zeilen) — ein SwiftData-Snapshot je Bibliothek,
  /// 1:1-Ersatz für `homeContinue.json`/`personalized/<libraryId>.json` (Migrationsplan Etappe 8).
  private func persistHomeShelvesToLocalStore() {
    // Offline-Home: `startShelves` ist eine reine Downloads-Sicht (oft leer). Würde sie hier persistiert
    // (z. B. „Fertig markieren“ offline → `persistHomeShelvesSnapshot()`), überschreibt sie den
    // gecachten Server-Snapshot und der nächste Online-Kaltstart hat keinen Cache mehr.
    guard !offlineHomeUIActive else { return }
    guard let store = currentLocalLibraryStore() else { return }
    let libraryId = selectedBooksLibrary?.id ?? Keys.librarySelectionNone
    let sections = startShelves
    if !sections.isEmpty {
      setHasCachedLaunchArtifacts(true)
    }
    homeShelvesPersistGeneration &+= 1
    let generation = homeShelvesPersistGeneration
    Task.detached(priority: .utility) { [weak self] in
      // `self` einmal in ein `let` binden — eine `var`-Capture in nebenläufigem Code ist unter
      // Strict Concurrency nicht prüfbar (Swift 6: Fehler).
      let model = self
      let stillCurrent = await MainActor.run { model?.homeShelvesPersistGeneration == generation }
      guard stillCurrent == true else { return }
      do { try await store.replaceHomeShelves(libraryId: libraryId, sections: sections) } catch {
        AppLog.library.warning("LocalStore replaceHomeShelves failed: \(error.localizedDescription, privacy: .public)")
      }
      let stillCurrentAfter = await MainActor.run { model?.homeShelvesPersistGeneration == generation }
      if stillCurrentAfter != true {
        await MainActor.run { model?.persistHomeShelvesToLocalStore() }
      }
    }
  }

  /// Nach erstem Frame: Fortschritt aus `ebook_fraction.json` einlesen und Regale aktualisieren.
  private func scheduleDeferredEbookContinueShelfRefresh() {
    Task { @MainActor [weak self] in
      self?.refreshEbookContinueReadingShelf()
    }
  }

  private func stripContinueEbooks(from shelves: [ABSStartShelfSection]) -> [ABSStartShelfSection] {
    shelves.filter { $0.category != "continueEbooks" }
  }

  private func applyEbookContinueReadingInjection(_ books: [ABSBook]) {
    // „Continue reading“ gehört zur eBook-Primary — sichtbar auch bei Audiobooks = None.
    guard selectedEbooksLibrary != nil, isStartCategoryEnabled("continueEbooks"), !books.isEmpty else { return }
    if let existing = startShelves.first(where: { $0.category == "continueEbooks" }),
      existing.books.map(\.id) == books.map(\.id)
    { return }
    let section = ABSStartShelfSection(
      id: "continue-ebooks-local",
      category: "continueEbooks",
      displayTitle: ABSStartShelfLocalization.displayTitle(category: "continueEbooks", serverLabel: ""),
      books: books
    )
    let shelves = upsertLocalOnlyHomeShelf(section, into: startShelves)
    startShelves = shelves
    recomputeStartBooksUnion(from: shelves)
    // Wenn Continue Reading das erste lokal rekonstruierte Regal ist, existiert noch kein
    // Server-/Snapshot-Regal, das die Browse-Strip-Konfiguration initialisiert. Ohne dieses
    // Update wird die Continue-Ansicht erst sichtbar, sobald ein anderes Regal geladen ist.
    updateStartSettingsCategoryList(parsed: shelves)
    persistHomeShelvesToLocalStore()
  }

  private func injectEbookContinueReadingShelfIfNeeded() {
    guard selectedEbooksLibrary != nil, isStartCategoryEnabled("continueEbooks") else {
      guard startShelves.contains(where: { $0.category == "continueEbooks" }) else { return }
      let shelves = stripContinueEbooks(from: startShelves)
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
      persistHomeShelvesToLocalStore()
      return
    }
    let books = buildEbookContinueReadingBooks()
    guard !books.isEmpty else {
      guard startShelves.contains(where: { $0.category == "continueEbooks" }) else { return }
      let shelves = stripContinueEbooks(from: startShelves)
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
      persistHomeShelvesToLocalStore()
      return
    }
    applyEbookContinueReadingInjection(books)
  }

  /// Home-Regal „New episodes“ aus `recent-episodes` (Primary Podcast-Library).
  func refreshNewestEpisodesShelf() async {
    guard !offlineHomeUIActive else { return }
    refreshStartSettingsCategoryListLabels()
    guard selectedPodcastLibrary != nil, isStartCategoryEnabled(Self.newestEpisodesCategory) else {
      removeNewestEpisodesShelfIfNeeded()
      return
    }
    let episodes = await loadNewestEpisodesForHomeShelf()
    guard !episodes.isEmpty else {
      removeNewestEpisodesShelfIfNeeded()
      return
    }
    applyNewestEpisodesInjection(episodes)
  }

  private func removeNewestEpisodesShelfIfNeeded() {
    guard startShelves.contains(where: { $0.category == Self.newestEpisodesCategory }) else { return }
    let shelves = stripNewestEpisodes(from: startShelves)
    startShelves = shelves
    recomputeStartBooksUnion(from: shelves)
    persistHomeShelvesToLocalStore()
  }

  private func applyNewestEpisodesInjection(_ episodes: [ABSPodcastEpisodeListItem]) {
    guard selectedPodcastLibrary != nil, isStartCategoryEnabled(Self.newestEpisodesCategory),
      !episodes.isEmpty
    else { return }
    if let existing = startShelves.first(where: { $0.category == Self.newestEpisodesCategory }),
      existing.podcastEpisodes.map(\.id) == episodes.map(\.id)
    { return }
    let section = ABSStartShelfSection(
      id: "newest-episodes-local",
      category: Self.newestEpisodesCategory,
      displayTitle: ABSStartShelfLocalization.displayTitle(
        category: Self.newestEpisodesCategory, serverLabel: ""),
      podcastEpisodes: episodes
    )
    let shelves = upsertLocalOnlyHomeShelf(section, into: startShelves)
    startShelves = shelves
    recomputeStartBooksUnion(from: shelves)
    updateStartSettingsCategoryList(parsed: shelves)
    persistHomeShelvesToLocalStore()
  }

  private func loadNewestEpisodesForHomeShelf() async -> [ABSPodcastEpisodeListItem] {
    guard let lib = selectedPodcastLibrary else { return [] }
    if mayUseServerNetwork, isNetworkReachable, let c = client {
      do {
        let (res, _) = try await c.recentPodcastEpisodes(libraryId: lib.id, page: 0, limit: 14)
        let rows = res.episodes.compactMap {
          ABSPodcastEpisodeListItem.fromDTO($0, libraryId: lib.id)
        }
        let deduped = ABSPodcastEpisodeListItem.dedupeRows(rows)
        if !deduped.isEmpty { return Array(deduped.prefix(14)) }
      } catch {
        // Offline-/Fehler-Fallback unten.
      }
    }
    return localNewestEpisodeCandidates(libraryId: lib.id)
  }

  private func localNewestEpisodeCandidates(libraryId: String) -> [ABSPodcastEpisodeListItem] {
    var pool = continuePodcastEpisodeMetadataPool()
    if !podcastEpisodes.isEmpty {
      pool.append(contentsOf: podcastEpisodes)
    }
    let libId = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    var rows = pool.filter { ep in
      guard let rowLib = Self.normalizedLibraryId(ep.libraryId) else { return true }
      return rowLib == libId
    }
    rows = ABSPodcastEpisodeListItem.dedupeRows(rows)
    rows.sort { ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0) }
    return Array(rows.prefix(14))
  }

  /// eBooks mit Lesefortschritt — IDs aus Progress/LocalStore, Metadaten gezielt nachladen.
  private func allInProgressEbookCandidates() -> [ABSBook] {
    var candidates: [ABSBook] = []
    for id in inProgressEbookLibraryItemIds() {
      guard let book = bookForEbookContinue(libraryItemId: id) else { continue }
      guard !book.isPlayableAudiobook else { continue }
      candidates.append(book)
    }
    return candidates.sorted {
      (ebookDisplayProgressFraction(libraryItemId: $0.id) ?? 0)
        > (ebookDisplayProgressFraction(libraryItemId: $1.id) ?? 0)
    }
  }

  /// eBooks mit Lesefortschritt für das Continue-reading-Regal.
  private func buildEbookContinueReadingBooks() -> [ABSBook] {
    Array(
      allInProgressEbookCandidates()
        .filter { !$0.isPlayableAudiobook }
        .prefix(14)
    )
    .map(enrichEbookContinueBookAuthorIfNeeded)
  }

  /// Continue-reading: Autor aus Katalog/eBooks-Listen nachziehen, wenn der Stub nur „—“ hat.
  private func enrichEbookContinueBookAuthorIfNeeded(_ book: ABSBook) -> ABSBook {
    let current = book.displayAuthorsCardLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard current.isEmpty || current == "—" else { return book }
    guard let author = localBookAuthorLine(libraryItemId: book.id) else { return book }
    return book.withAuthorLineIfMissing(author)
  }

  private func localBookAuthorLine(libraryItemId: String) -> String? {
    for list in [
      books, startBooks, downloadedShelfBooks,
      entityDetailBooks, entityDetailAuthorStandaloneBooks,
    ] {
      if let line = authorLineFromBookList(list, libraryItemId: libraryItemId) { return line }
    }
    for section in entityDetailAuthorSeriesSections {
      if let line = authorLineFromBookList(section.books, libraryItemId: libraryItemId) {
        return line
      }
    }
    if let book = bookFromLocalStore(libraryItemId: libraryItemId) {
      let line = book.displayAuthorsCardLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if !line.isEmpty, line != "—" { return line }
    }
    return nil
  }

  private func authorLineFromBookList(_ list: [ABSBook], libraryItemId: String) -> String? {
    guard let book = list.first(where: { $0.id == libraryItemId }) else { return nil }
    let line = book.displayAuthorsCardLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty, line != "—" else { return nil }
    return line
  }

  /// Buch zu gespeicherter Readium-Position (Katalog, LocalStore, Download-Meta).
  private func bookForEbookContinue(libraryItemId: String) -> ABSBook? {
    if let b = books.first(where: { $0.id == libraryItemId }) { return b }
    if let b = startBooks.first(where: { $0.id == libraryItemId }) { return b }
    if let b = downloadedShelfBooks.first(where: { $0.id == libraryItemId }) { return b }
    if let b = bookFromLocalStore(libraryItemId: libraryItemId) { return b }
    if let context = currentLocalLibraryMainContext(),
      let b = LocalLibraryQueries.bookDetail(context: context, id: libraryItemId)
    {
      return b
    }
    guard let account = cacheAccountURL(),
      let lib = selectedBooksLibrary
    else { return nil }
    for fmt in ABSEbookFormat.allCases {
      if let meta = EbookLocalStore.loadDownloadMeta(account: account, libraryItemId: libraryItemId, format: fmt) {
        let title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTitle = title.isEmpty ? String(localized: "eBook") : title
        let authorLine = localBookAuthorLine(libraryItemId: libraryItemId) ?? "—"
        let bookMeta = ABSBookMediaMetadata(offlineTitle: displayTitle, authorLine: authorLine)
        let media = ABSBookMedia(
          metadata: bookMeta,
          duration: nil,
          numTracks: nil,
          chapters: nil,
          tracks: nil,
          ebookFile: nil,
          ebookFormat: fmt.rawValue
        )
        return ABSBook(
          id: libraryItemId,
          libraryId: lib.id,
          media: media,
          addedAt: nil,
          updatedAt: nil,
          mediaId: nil
        )
      }
    }
    return nil
  }

  private func bookFromLocalStore(libraryItemId: String) -> ABSBook? {
    guard let context = currentLocalLibraryMainContext() else { return nil }
    return LocalLibraryQueries.book(context: context, id: libraryItemId)
  }

  /// Stats-`items`-Key oder Folgen-ID → `libraryItemId` für Katalog/Details.
  func normalizedStatsLibraryItemId(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return "" }
    if let ep = t.range(of: "/ep/") {
      return String(t[..<ep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if t.hasPrefix("li_"), let dash = t.range(of: "-ep_") {
      return String(t[..<dash.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return t
  }

  /// Alle in-memory Stubs für ID-Lookup (ohne `isUsableLibraryCatalogRow`-Filter).
  private func allInMemoryBooksForIdLookup() -> [ABSBook] {
    var byId: [String: ABSBook] = [:]
    func add(_ list: [ABSBook]) {
      for book in list {
        let id = book.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { continue }
        // Katalog-Zeilen mit `updatedAt` nicht durch Serien-Stubs ohne Datum überschreiben
        // (sonst verfehlen Cover-Cache-Keys die Books-Liste).
        if let existing = byId[id] {
          if existing.updatedAt == nil, book.updatedAt != nil { byId[id] = book }
          continue
        }
        byId[id] = book
      }
    }
    add(books)
    add(startBooks)
    add(searchBooks)
    add(downloadedShelfBooks)
    add(browseEbooks)
    add(browseEbooksSupplementary)
    add(entityDetailBooks)
    add(entityDetailAuthorStandaloneBooks)
    for section in entityDetailAuthorSeriesSections {
      add(section.books)
    }
    for list in browseCollectionBooksById.values {
      add(list)
    }
    for item in browseSeries {
      add(item.books ?? [])
    }
    for item in searchSeries {
      add(item.books ?? [])
    }
    return Array(byId.values)
  }

  private func recomputeStartBooksUnion(from shelves: [ABSStartShelfSection]) {
    var seen = Set<String>()
    var acc: [ABSBook] = []
    acc.reserveCapacity(64)
    for s in shelves {
      for b in s.books where !seen.contains(b.id) {
        seen.insert(b.id)
        acc.append(b)
      }
      for ser in s.series {
        for b in ser.books ?? [] where !seen.contains(b.id) {
          seen.insert(b.id)
          acc.append(b)
        }
      }
    }
    startBooks = acc
  }

  func isHomeContinueCategory(_ category: String) -> Bool {
    Self.normalizedStartSettingsCategory(category) == Self.homeContinueCategory
  }

  /// Nur lokal gebaut — nicht in `/personalized`, beim Server-Merge erhalten.
  private func isLocalOnlyHomeShelfCategory(_ category: String) -> Bool {
    category == "continueEbooks" || category == Self.newestEpisodesCategory
  }

  private func serverLayoutHomeShelves(from shelves: [ABSStartShelfSection]) -> [ABSStartShelfSection] {
    shelves.filter { !isLocalOnlyHomeShelfCategory($0.category) }
  }

  /// Server-Layout übernehmen, lokal-only Regale (Continue reading / New episodes) behalten.
  private func mergingPreservedLocalOnlyHomeShelves(
    into next: [ABSStartShelfSection],
    prior: [ABSStartShelfSection]
  ) -> [ABSStartShelfSection] {
    let preserved = prior.filter {
      isLocalOnlyHomeShelfCategory($0.category) && isStartCategoryEnabled($0.category)
    }
    var result = stripLocalOnlyHomeShelves(from: next)
    guard !preserved.isEmpty else { return result }
    for section in preserved {
      result = upsertLocalOnlyHomeShelf(section, into: result)
    }
    return result
  }

  private func stripLocalOnlyHomeShelves(from shelves: [ABSStartShelfSection]) -> [ABSStartShelfSection] {
    shelves.filter { !isLocalOnlyHomeShelfCategory($0.category) }
  }

  private func stripNewestEpisodes(from shelves: [ABSStartShelfSection]) -> [ABSStartShelfSection] {
    shelves.filter { $0.category != Self.newestEpisodesCategory }
  }

  /// Lokal-only Regal an der Settings-Reihenfolge-Position einfügen (Fallback: nach Continue).
  private func upsertLocalOnlyHomeShelf(
    _ section: ABSStartShelfSection,
    into shelves: [ABSStartShelfSection]
  ) -> [ABSStartShelfSection] {
    var result = shelves.filter { $0.category != section.category }
    let order = effectiveStartSettingsCategoryOrder()
    if let wantIndex = order.firstIndex(of: section.category) {
      var insertAt = result.count
      for existing in result {
        guard let existingOrder = order.firstIndex(of: existing.category) else { continue }
        if existingOrder > wantIndex {
          if let idx = result.firstIndex(where: { $0.category == existing.category }) {
            insertAt = idx
            break
          }
        }
      }
      result.insert(section, at: insertAt)
      return result
    }
    if let idx = result.firstIndex(where: { isHomeContinueCategory($0.category) }) {
      result.insert(section, at: idx + 1)
    } else {
      result.insert(section, at: 0)
    }
    return result
  }

  /// `startShelves` setzen und lokal-only Regale aus `prior` mitnehmen (kein Continue-Reading-Flash).
  private func assignStartShelvesPreservingLocalOnly(
    _ next: [ABSStartShelfSection],
    prior: [ABSStartShelfSection]
  ) {
    let merged = mergingPreservedLocalOnlyHomeShelves(into: next, prior: prior)
    startShelves = merged
    recomputeStartBooksUnion(from: merged)
    prefetchHomeShelfCovers()
  }

  private func continueListeningDisplayTitle(serverLabel: String = "") -> String {
    ABSStartShelfLocalization.displayTitle(
      category: Self.homeContinueCategory,
      serverLabel: serverLabel
    )
  }

  private func makeContinueListeningShelf(
    id: String,
    books: [ABSBook],
    podcastEpisodes: [ABSPodcastEpisodeListItem],
    displayTitle: String? = nil
  ) -> ABSStartShelfSection {
    ABSStartShelfSection(
      id: id,
      category: Self.homeContinueCategory,
      displayTitle: displayTitle ?? continueListeningDisplayTitle(),
      books: books,
      podcastEpisodes: podcastEpisodes,
      authors: []
    )
  }

  private func inProgressPodcastEpisodeCandidates(from payload: ABSItemsInProgressPayload) -> [ABSPodcastEpisodeListItem] {
    let activePods = activePodcastLibraryIdSet
    guard !activePods.isEmpty || resolvedPodcastLibraryId() != nil else { return [] }
    var eps = payload.podcastEpisodes.filter { ep in
      guard let lid = ep.libraryId else { return true }
      if !activePods.isEmpty { return activePods.contains(lid) }
      return lid == resolvedPodcastLibraryId()
    }
    eps = eps.filter { ep in
      let key = ep.progressLookupKey
      if isProgressKeyBlockedFromContinueListening(key) { return false }
      guard let p = progressByItemId[key] else { return false }
      return !p.isFinished
    }
    eps.sort {
      (progressByItemId[$0.progressLookupKey]?.lastUpdate ?? 0)
        > (progressByItemId[$1.progressLookupKey]?.lastUpdate ?? 0)
    }
    return dedupePodcastEpisodesForHomeContinueList(eps)
  }

  /// Gleiche Regal-Reihenfolge und -Kategorien — vermeidet sichtbares Home-Neuzeichnen nach dem Start.
  private func startShelvesHaveSameLayout(_ lhs: [ABSStartShelfSection], _ rhs: [ABSStartShelfSection]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (a, b) in zip(lhs, rhs) {
      if a.category != b.category || a.id != b.id { return false }
    }
    return true
  }

  /// Online: personalisierte Regale; fehlendes „Continue listening“ aus `items-in-progress` ergänzen.
  /// Local-first: vorhandene Continue-Reading-Regale bleiben beim Server-Apply sichtbar und werden
  /// am Ende aus lokalem Lesefortschritt aktualisiert (kein Verschwinden → späteres Re-Inject).
  private func applyOnlineStartDashboard(
    parsed: [ABSStartShelfSection],
    itemsInProgress: ABSItemsInProgressPayload,
    replaceContinueShelves: Bool = false
  ) {
    let priorShelves = startShelves
    guard isStartCategoryEnabled(Self.homeContinueCategory) else {
      if parsed.isEmpty {
        assignStartShelvesPreservingLocalOnly([], prior: priorShelves)
      } else {
        let visible = parsed.filter { isStartCategoryEnabled($0.category) }
        assignStartShelvesPreservingLocalOnly(visible, prior: priorShelves)
      }
      refreshEbookContinueReadingShelf()
      persistHomeShelvesToLocalStore()
      return
    }
    if parsed.isEmpty {
      applyStartDashboardFromItemsInProgressOnly(itemsInProgress)
      return
    }
    let visible = parsed.filter { isStartCategoryEnabled($0.category) }
    if replaceContinueShelves {
      assignStartShelvesPreservingLocalOnly(visible, prior: priorShelves)
    } else {
      let priorContinueBooks = priorShelves.filter { isHomeContinueCategory($0.category) }.flatMap(\.books)
      let priorContinueEpisodes = priorShelves.filter { isHomeContinueCategory($0.category) }.flatMap(
        \.podcastEpisodes)
      if !startShelvesHaveSameLayout(serverLayoutHomeShelves(from: priorShelves), visible) {
        assignStartShelvesPreservingLocalOnly(visible, prior: priorShelves)
      }
      preserveValidContinueListeningItems(books: priorContinueBooks, episodes: priorContinueEpisodes)
    }
    ensureContinueListeningShelfIfMissing(itemsInProgress: itemsInProgress)
    mergeServerAudiobooksIntoContinueShelves(itemsInProgress)
    mergeServerPodcastEpisodesIntoContinueShelves(itemsInProgress)
    syncContinueListeningShelvesWithProgress()
    // Continue reading parallel zu Listening: lokal aktualisieren, nicht erst in Post-Processing.
    refreshEbookContinueReadingShelf()
    persistHomeShelvesToLocalStore()
  }

  /// Nur `items-in-progress` (leeres `/personalized` oder keine Bibliothek gewählt).
  private func applyStartDashboardFromItemsInProgressOnly(_ payload: ABSItemsInProgressPayload) {
    let priorShelves = startShelves
    guard isStartCategoryEnabled(Self.homeContinueCategory) else {
      assignStartShelvesPreservingLocalOnly([], prior: priorShelves)
      refreshEbookContinueReadingShelf()
      persistHomeShelvesToLocalStore()
      return
    }
    let books = inProgressAudiobookCandidates(from: payload)
    let podcastEps = inProgressPodcastEpisodeCandidates(from: payload)
    guard !books.isEmpty || !podcastEps.isEmpty else {
      assignStartShelvesPreservingLocalOnly([], prior: priorShelves)
      refreshEbookContinueReadingShelf()
      persistHomeShelvesToLocalStore()
      return
    }
    let section = makeContinueListeningShelf(
      id: "items-in-progress",
      books: books,
      podcastEpisodes: podcastEps
    )
    assignStartShelvesPreservingLocalOnly([section], prior: priorShelves)
    syncContinueListeningShelvesWithProgress()
    refreshEbookContinueReadingShelf()
    persistHomeShelvesToLocalStore()
  }

  private func ensureContinueListeningShelfIfMissing(itemsInProgress: ABSItemsInProgressPayload) {
    guard preferredHomeContinueShelfIndex() == nil else { return }
    let books = inProgressAudiobookCandidates(from: itemsInProgress)
    let podcastEps = inProgressPodcastEpisodeCandidates(from: itemsInProgress)
    guard !books.isEmpty || !podcastEps.isEmpty else { return }
    let section = makeContinueListeningShelf(
      id: "continue-from-items-in-progress",
      books: books,
      podcastEpisodes: podcastEps
    )
    startShelves.insert(section, at: 0)
    recomputeStartBooksUnion(from: startShelves)
  }

  /// Offline / Netzwerkfehler: gecachter Home-Regal-Snapshot, Continue listening aus lokalem Fortschritt.
  func applyCachedStartDashboard() {
    if startShelves.isEmpty, let context = currentLocalLibraryMainContext(), let libId = selectedBooksLibrary?.id,
      let cached = LocalLibraryQueries.homeShelves(context: context, libraryId: libId)
    {
      let visible = cached.filter { isStartCategoryEnabled($0.category) }
      if !visible.isEmpty {
        startShelves = visible
        recomputeStartBooksUnion(from: visible)
        updateStartSettingsCategoryList(parsed: cached)
        prefetchHomeShelfCovers()
      }
    }
    applyHomeContinueCacheFromLocalStore()
    repairContinueListeningShelfFromLocalProgressOnly()
    syncContinueListeningShelvesWithProgress()
  }

  /// Gecachtes Home-Continue (Hörbücher, Podcasts, eBooks) beim Kaltstart.
  private func applyContinueListeningFromCachedItemsInProgress() {
    applyHomeContinueCacheFromLocalStore()
  }

  /// Continue-Regale sofort an `progressByItemId` halten (verhindert Cache-Flash fertiger Titel).
  func syncContinueListeningShelvesWithProgress() {
    applyContinueListeningFinishedFilter()
  }

  /// Ergänzt „Continue listening“ aus Katalog-/Download-Cache und gespeichertem Fortschritt.
  /// Nicht im Offline-Home: dort baut `applyOfflineStartDashboard` ausschließlich aus Downloads.
  func repairContinueListeningShelfFromLocalProgressOnly() {
    guard !offlineHomeUIActive else { return }
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    let books = localContinueAudiobookBookCandidates()
    let eps = localContinuePodcastEpisodeCandidates()
    guard !books.isEmpty || !eps.isEmpty else { return }
    if let idx = preferredHomeContinueShelfIndex() {
      var shelves = startShelves
      let shelf = shelves[idx]
      let existingBookIds = Set(shelf.books.map(\.id))
      let booksToAdd = books.filter { !existingBookIds.contains($0.id) }
      let existingEpKeys = Set(shelf.podcastEpisodes.map(\.canonicalDedupeKey))
      let epsToAdd = eps.filter { !existingEpKeys.contains($0.canonicalDedupeKey) }
      let mergedBooks = dedupeContinueListeningBooks(shelf.books + booksToAdd)
      let mergedEps = dedupePodcastEpisodesForHomeContinueList(shelf.podcastEpisodes + epsToAdd)
      let booksChanged = mergedBooks.map(\.id) != shelf.books.map(\.id)
      let epsChanged = mergedEps.map(\.progressLookupKey) != shelf.podcastEpisodes.map(\.progressLookupKey)
      let categoryChanged = shelf.category != Self.homeContinueCategory
      guard booksChanged || epsChanged || categoryChanged else { return }
      shelves[idx] = makeContinueListeningShelf(
        id: shelf.id,
        books: mergedBooks,
        podcastEpisodes: mergedEps,
        displayTitle: shelf.displayTitle
      )
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
    } else {
      let section = makeContinueListeningShelf(
        id: "local-cache-continue",
        books: books,
        podcastEpisodes: eps
      )
      startShelves.insert(section, at: 0)
      recomputeStartBooksUnion(from: startShelves)
    }
  }

  /// Offline: `startShelves` komplett aus lokalem Katalog + Downloads aufbauen (kein Server-Request).
  /// Ersetzt statt zu mergen — Home zeigt ausschließlich, was gerade heruntergeladen ist.
  private func applyOfflineStartDashboard() {
    // Zuerst Disk abgleichen — sonst Filter auf leerem/`veraltetem` `downloadedItemIds`.
    if !isRefreshingDownloadedShelves {
      syncDownloadedShelfBooksFromDisk()
    }
    rebuildOfflineStartDashboardShelvesOnly()
  }

  /// Nur Regal-Aufbau (Downloads bereits synchron). Kein erneuter Disk-Scan.
  private func rebuildOfflineStartDashboardShelvesOnly() {
    // Continue offline hängt komplett an `progressByItemId`. Der Rebuild wird auch von früh
    // feuernden Triggern angestoßen (NWPathMonitor-Callback, Downloads-Restore), teils bevor der
    // LocalStore-Fortschritt angewendet ist — ohne das hier bleibt das Regal dauerhaft leer.
    ensureLocalProgressLoaded()
    var shelves: [ABSStartShelfSection] = []

    if isStartCategoryEnabled(Self.homeContinueCategory) {
      let continueBooks = localContinueAudiobookBookCandidates()
        .filter { downloadedItemIds.contains($0.id) }
      let continueEpisodes = localContinuePodcastEpisodeCandidates()
        .filter { downloadedItemIds.contains(podcastEpisodeOfflineStorageId($0)) }
      if !continueBooks.isEmpty || !continueEpisodes.isEmpty {
        shelves.append(
          makeContinueListeningShelf(
            id: "offline-continue", books: continueBooks, podcastEpisodes: continueEpisodes)
        )
      }
    }

    // Kein Fortschritt geladen (Store noch nicht offen) → bereits aufgebaute Regale nicht wegwerfen;
    // der spätere Restore ruft erneut hier rein.
    if shelves.isEmpty, !startShelves.isEmpty, progressByItemId.isEmpty, !localProgressLoaded {
      return
    }
    startShelves = shelves
    recomputeStartBooksUnion(from: shelves)
    updateStartSettingsCategoryList(parsed: shelves)
  }

  /// Downloads (nur Hörbücher, keine Podcast-Folgen) mit vollen Katalog-Metadaten statt Manifest-Stub —
  /// nutzt den bereits synchronisierten lokalen Katalog (Genres, Serien, Autoren, Cover) statt der schlanken
  /// `download.json`-Stubs, sofern der Titel noch im lokalen Katalog bekannt ist.
  func downloadedAudiobooksWithFullMetadata() -> [ABSBook] {
    if let cached = cachedDownloadedAudiobooksFullMetadata,
      cachedDownloadedAudiobooksFullMetadataToken == downloadedAudiobooksFullMetadataGeneration
    {
      return cached
    }
    let catalogById = Dictionary(
      mergedLocalCatalogBooks().map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let shelfById = Dictionary(
      downloadedShelfBooks.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var out: [ABSBook] = []
    out.reserveCapacity(downloadedItemIds.count)
    for storageId in downloadedItemIds.sorted() {
      if let full = catalogById[storageId] {
        out.append(full)
        continue
      }
      // Shelf-Stub ohne erneutes Manifest-I/O; `audiobookForDownloadedStorageId` nur als Fallback.
      if let stub = shelfById[storageId] ?? audiobookForDownloadedStorageId(storageId) {
        out.append(stub)
      }
    }
    cachedDownloadedAudiobooksFullMetadata = out
    cachedDownloadedAudiobooksFullMetadataToken = downloadedAudiobooksFullMetadataGeneration
    return out
  }

  /// `true`, wenn genau dieses Medium (Hörbuch ohne Episode bzw. Podcast-Folge) im Player geladen ist.
  func isActivelyPlayingMedia(libraryItemId: String, episodeId: String?) -> Bool {
    guard let active = player.activeBook, active.id == libraryItemId else { return false }
    let activeEp = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let wantEp = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return activeEp == wantEp
  }

  private func isActivelyPlayingProgress(_ progress: ABSUserMediaProgress) -> Bool {
    isActivelyPlayingMedia(libraryItemId: progress.libraryItemId, episodeId: progress.episodeId)
  }

  private func qualifiesForContinueListeningShelf(bookId: String) -> Bool {
    if isProgressKeyBlockedFromContinueListening(bookId) { return false }
    if isActivelyPlayingMedia(libraryItemId: bookId, episodeId: nil) { return true }
    guard let p = progressByItemId[bookId], !p.isFinished else { return false }
    return p.currentTime > Self.continueListeningMinPositionSeconds
  }

  private func qualifiesForContinueListeningShelf(episodeKey: String) -> Bool {
    if isProgressKeyBlockedFromContinueListening(episodeKey) { return false }
    if let p = progressByItemId[episodeKey], isActivelyPlayingProgress(p) { return true }
    guard let p = progressByItemId[episodeKey], !p.isFinished else { return false }
    return p.currentTime > Self.continueListeningMinPositionSeconds
  }

  /// Regal um gültige lokale Kandidaten ergänzen (nach `/personalized`-Reload, Play-Start).
  private func preserveValidContinueListeningItems(
    books: [ABSBook],
    episodes: [ABSPodcastEpisodeListItem]
  ) {
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    let validBooks = books.filter { qualifiesForContinueListeningShelf(bookId: $0.id) }
    let validEps = episodes.filter {
      qualifiesForContinueListeningShelf(episodeKey: $0.progressLookupKey)
    }
    guard !validBooks.isEmpty || !validEps.isEmpty else { return }

    if let idx = preferredHomeContinueShelfIndex() {
      var shelves = startShelves
      let shelf = shelves[idx]
      let existingBookIds = Set(shelf.books.map(\.id))
      let existingEpKeys = Set(shelf.podcastEpisodes.map(\.canonicalDedupeKey))
      let booksToAdd = validBooks.filter { !existingBookIds.contains($0.id) }
      let epsToAdd = validEps.filter { !existingEpKeys.contains($0.canonicalDedupeKey) }
      guard !booksToAdd.isEmpty || !epsToAdd.isEmpty else { return }
      shelves[idx] = makeContinueListeningShelf(
        id: shelf.id,
        books: dedupeContinueListeningBooks(shelf.books + booksToAdd),
        podcastEpisodes: dedupePodcastEpisodesForHomeContinueList(shelf.podcastEpisodes + epsToAdd),
        displayTitle: shelf.displayTitle
      )
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
    } else {
      let section = makeContinueListeningShelf(
        id: "preserved-continue",
        books: dedupeContinueListeningBooks(validBooks),
        podcastEpisodes: dedupePodcastEpisodesForHomeContinueList(validEps)
      )
      startShelves.insert(section, at: 0)
      recomputeStartBooksUnion(from: startShelves)
    }
  }

  private func removeAudiobookFromContinueListeningShelves(bookId: String) {
    let id = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, !startShelves.isEmpty else { return }
    let newShelves = startShelves.map { shelf -> ABSStartShelfSection in
      guard isHomeContinueCategory(shelf.category) else { return shelf }
      let books = shelf.books.filter { $0.id != id }
      if books.count == shelf.books.count { return shelf }
      return ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: books,
        podcastEpisodes: shelf.podcastEpisodes,
        authors: shelf.authors,
        series: shelf.series
      )
    }
    startShelves = newShelves
    recomputeStartBooksUnion(from: newShelves)
  }

  private func removePodcastEpisodeFromContinueListeningShelves(_ episode: ABSPodcastEpisodeListItem) {
    guard !startShelves.isEmpty else { return }
    let key = episode.progressLookupKey
    let dedupe = episode.canonicalDedupeKey
    let newShelves = startShelves.map { shelf -> ABSStartShelfSection in
      guard isHomeContinueCategory(shelf.category) else { return shelf }
      let eps = shelf.podcastEpisodes.filter {
        $0.progressLookupKey != key && $0.canonicalDedupeKey != dedupe
      }
      if eps.count == shelf.podcastEpisodes.count { return shelf }
      return ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: shelf.books,
        podcastEpisodes: eps,
        authors: shelf.authors,
        series: shelf.series
      )
    }
    startShelves = newShelves
    recomputeStartBooksUnion(from: newShelves)
  }

  private func purgeLocalProgressForPodcastEpisode(_ episode: ABSPodcastEpisodeListItem) {
    let key = episode.progressLookupKey
    progressByItemId.removeValue(forKey: key)
    pendingLocalProgressSyncKeys.remove(key)
    clearLocallyFinishedProgressKey(key)
    let alt = "\(episode.libraryItemId)/ep/\(episode.episodeId)"
    if alt != key {
      progressByItemId.removeValue(forKey: alt)
      pendingLocalProgressSyncKeys.remove(alt)
      clearLocallyFinishedProgressKey(alt)
    }
  }

  /// Entfernt fertige Einträge und sortiert „Continue listening“ nach `lastUpdate`
  /// (Play-Start schiebt den Titel nach vorne, ohne bei jedem Tick umzusortieren).
  private func applyContinueListeningFinishedFilter() {
    guard !startShelves.isEmpty else { return }
    var changed = false
    let newShelves = startShelves.map { shelf -> ABSStartShelfSection in
      guard isHomeContinueCategory(shelf.category) else { return shelf }
      let books = dedupeContinueListeningBooks(
        shelf.books.filter { qualifiesForContinueListeningShelf(bookId: $0.id) }
      )
      let eps = dedupePodcastEpisodesForHomeContinueList(
        shelf.podcastEpisodes.filter {
          qualifiesForContinueListeningShelf(episodeKey: $0.progressLookupKey)
        }
      )
      if books.map(\.id) == shelf.books.map(\.id),
        eps.map(\.progressLookupKey) == shelf.podcastEpisodes.map(\.progressLookupKey)
      {
        return shelf
      }
      changed = true
      return ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: books,
        podcastEpisodes: eps,
        authors: shelf.authors,
        series: shelf.series
      )
    }
    guard changed else { return }
    startShelves = newShelves
    recomputeStartBooksUnion(from: newShelves)
  }

  /// Eine Folge pro Sendung+Folge; Zeile mit mehr Metadaten gewinnt (Cache vs. Manifest).
  private func dedupePodcastEpisodesForHomeContinueList(_ items: [ABSPodcastEpisodeListItem]) -> [ABSPodcastEpisodeListItem] {
    let sorted = items.sorted {
      (progressByItemId[$0.progressLookupKey]?.lastUpdate ?? 0)
        > (progressByItemId[$1.progressLookupKey]?.lastUpdate ?? 0)
    }
    return ABSPodcastEpisodeListItem.dedupeRows(sorted)
  }

  private func mergeServerPodcastEpisodesIntoContinueShelves(_ payload: ABSItemsInProgressPayload) {
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    let episodes = inProgressPodcastEpisodeCandidates(from: payload)
    guard !episodes.isEmpty else { return }

    if let idx = preferredHomeContinueShelfIndex() {
      var shelves = startShelves
      let shelf = shelves[idx]
      let existingKeys = Set(shelf.podcastEpisodes.map(\.canonicalDedupeKey))
      let toAdd = episodes.filter { !existingKeys.contains($0.canonicalDedupeKey) }
      guard !toAdd.isEmpty else { return }
      let merged = dedupePodcastEpisodesForHomeContinueList(shelf.podcastEpisodes + toAdd)
      shelves[idx] = ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: shelf.books,
        podcastEpisodes: merged,
        authors: shelf.authors,
        series: shelf.series
      )
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
    } else {
      let section = makeContinueListeningShelf(
        id: "podcast-continue-supplement",
        books: [],
        podcastEpisodes: episodes
      )
      startShelves.insert(section, at: 0)
      recomputeStartBooksUnion(from: startShelves)
    }
  }

  /// Hörbücher mit lokalem Fortschritt, die im Katalog-Cache, Start-Union oder Download-Manifest stehen.
  private func localContinueAudiobookBookCandidates() -> [ABSBook] {
    let activeBooks = activeBooksLibraryIdSet
    // Wie bei `localContinuePodcastEpisodeCandidates()`: die Bibliothekswahl grenzt nur ein, sie ist kein
    // Total-Blocker. Downloads sind über das Manifest zugeordnet und müssen offline auch dann erscheinen,
    // wenn die Bücher-Bibliothek beim Kaltstart noch nicht aufgelöst ist.
    guard !activeBooks.isEmpty || selectedBooksLibrary != nil || !downloadedShelfBooks.isEmpty else {
      return []
    }
    var seen = Set<String>()
    var out: [ABSBook] = []
    let pool = books + startBooks + downloadedShelfBooks
    for b in pool {
      guard !seen.contains(b.id) else { continue }
      seen.insert(b.id)
      guard b.isPlayableAudiobook else { continue }
      let isDownloaded = downloadedShelfBooks.contains(where: { $0.id == b.id })
      if isDownloaded {
        guard downloadBookBelongsToActiveAccount(b) else { continue }
      } else if let lid = b.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty {
        if !activeBooks.isEmpty {
          guard activeBooks.contains(lid) else { continue }
        } else if let selected = selectedBooksLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines),
          !selected.isEmpty, lid != selected
        {
          continue
        }
      }
      guard let p = progressByItemId[b.id],
        !p.isFinished,
        p.currentTime > Self.continueListeningMinPositionSeconds,
        (p.episodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { continue }
      out.append(b)
    }
    out.sort {
      (progressByItemId[$0.id]?.lastUpdate ?? 0) > (progressByItemId[$1.id]?.lastUpdate ?? 0)
    }
    return out
  }

  private func inProgressAudiobookCandidates(from payload: ABSItemsInProgressPayload) -> [ABSBook] {
    let activeBooks = activeBooksLibraryIdSet
    guard !activeBooks.isEmpty || selectedBooksLibrary != nil else { return [] }
    return payload.books.filter { book in
      guard let lid = book.libraryId else { return true }
      if !activeBooks.isEmpty { return activeBooks.contains(lid) }
      return lid == selectedBooksLibrary?.id
    }
    .filter(\.isPlayableAudiobook)
    .filter { book in
      if isProgressKeyBlockedFromContinueListening(book.id) { return false }
      guard let p = progressByItemId[book.id],
        !p.isFinished,
        p.currentTime > Self.continueListeningMinPositionSeconds
      else { return false }
      return true
    }
    .sorted {
      (progressByItemId[$0.id]?.lastUpdate ?? 0) > (progressByItemId[$1.id]?.lastUpdate ?? 0)
    }
  }

  func preferredHomeContinueShelfIndex() -> Int? {
    startShelves.firstIndex(where: {
      isHomeContinueCategory($0.category) && isStartCategoryEnabled($0.category)
    })
  }

  private func preferredContinueListeningBook(_ a: ABSBook, _ b: ABSBook) -> ABSBook {
    let ta = a.media.numTracks ?? 0
    let tb = b.media.numTracks ?? 0
    if ta != tb { return ta > tb ? a : b }
    if a.displayTitle.count != b.displayTitle.count {
      return a.displayTitle.count >= b.displayTitle.count ? a : b
    }
    return a
  }

  private func dedupeContinueListeningBooks(_ books: [ABSBook]) -> [ABSBook] {
    var byId: [String: ABSBook] = [:]
    var order: [String] = []
    order.reserveCapacity(books.count)
    for b in books {
      if let existing = byId[b.id] {
        byId[b.id] = preferredContinueListeningBook(existing, b)
      } else {
        byId[b.id] = b
        order.append(b.id)
      }
    }
    var out = order.compactMap { byId[$0] }
    out.sort {
      (progressByItemId[$0.id]?.lastUpdate ?? 0) > (progressByItemId[$1.id]?.lastUpdate ?? 0)
    }
    return out
  }

  private func normalizedContinueListeningShelf(_ shelf: ABSStartShelfSection) -> ABSStartShelfSection {
    let books = dedupeContinueListeningBooks(shelf.books)
    let eps = dedupePodcastEpisodesForHomeContinueList(shelf.podcastEpisodes)
    if books.map(\.id) == shelf.books.map(\.id),
      eps.map(\.progressLookupKey) == shelf.podcastEpisodes.map(\.progressLookupKey)
    {
      return shelf
    }
    return ABSStartShelfSection(
      id: shelf.id,
      category: shelf.category,
      displayTitle: shelf.displayTitle,
      books: books,
      podcastEpisodes: eps,
      authors: shelf.authors,
      series: shelf.series
    )
  }

  /// Legacy-Fallback-Kategorie normalisieren und doppelte Continue-Regale zusammenführen.
  private func normalizeHomeContinueListeningShelves() {
    var shelves = startShelves
    var remapped = false
    for (idx, shelf) in shelves.enumerated() where shelf.category == "itemsInProgressFallback" {
      shelves[idx] = makeContinueListeningShelf(
        id: shelf.id,
        books: shelf.books,
        podcastEpisodes: shelf.podcastEpisodes,
        displayTitle: shelf.displayTitle
      )
      remapped = true
    }
    if remapped {
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
    }
    consolidateHomeContinueListeningShelves()
  }

  private func consolidateHomeContinueListeningShelves() {
    var slots: [(index: Int, shelf: ABSStartShelfSection)] = []
    slots.reserveCapacity(3)
    for (idx, shelf) in startShelves.enumerated() {
      guard isHomeContinueCategory(shelf.category), isStartCategoryEnabled(shelf.category) else { continue }
      slots.append((idx, shelf))
    }
    guard !slots.isEmpty else { return }

    if slots.count == 1 {
      let only = slots[0]
      let normalized = normalizedContinueListeningShelf(only.shelf)
      let booksChanged = normalized.books.map(\.id) != only.shelf.books.map(\.id)
      let epsChanged = normalized.podcastEpisodes.map(\.progressLookupKey)
        != only.shelf.podcastEpisodes.map(\.progressLookupKey)
      guard booksChanged || epsChanged else { return }
      var shelves = startShelves
      shelves[only.index] = normalized
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
      return
    }

    let preferred =
      slots.first(where: { isHomeContinueCategory($0.shelf.category) }) ?? slots[0]
    var allBooks: [ABSBook] = []
    var allEps: [ABSPodcastEpisodeListItem] = []
    for slot in slots {
      allBooks.append(contentsOf: slot.shelf.books)
      allEps.append(contentsOf: slot.shelf.podcastEpisodes)
    }
    allBooks = dedupeContinueListeningBooks(allBooks)
    allEps = dedupePodcastEpisodesForHomeContinueList(allEps)

    let merged = makeContinueListeningShelf(
      id: preferred.shelf.id,
      books: allBooks,
      podcastEpisodes: allEps,
      displayTitle: preferred.shelf.displayTitle
    )
    let removeIndices = Set(slots.map(\.index).filter { $0 != preferred.index })
    var newShelves: [ABSStartShelfSection] = []
    newShelves.reserveCapacity(startShelves.count - removeIndices.count)
    for (idx, shelf) in startShelves.enumerated() {
      if removeIndices.contains(idx) { continue }
      newShelves.append(idx == preferred.index ? merged : shelf)
    }
    startShelves = newShelves
    recomputeStartBooksUnion(from: newShelves)
  }

  /// Ergänzt „Continue listening“ online nur mit `items-in-progress` (kein Katalog-Merge).
  private func mergeServerAudiobooksIntoContinueShelves(_ payload: ABSItemsInProgressPayload) {
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    let candidates = dedupeContinueListeningBooks(inProgressAudiobookCandidates(from: payload))
    guard !candidates.isEmpty else { return }

    if let idx = preferredHomeContinueShelfIndex() {
      var shelves = startShelves
      let shelf = shelves[idx]
      let existing = Set(shelf.books.map(\.id))
      let toAdd = candidates.filter { !existing.contains($0.id) }
      guard !toAdd.isEmpty else { return }
      let books = dedupeContinueListeningBooks(shelf.books + toAdd)
      shelves[idx] = ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: books,
        podcastEpisodes: shelf.podcastEpisodes,
        authors: shelf.authors,
        series: shelf.series
      )
      startShelves = shelves
      recomputeStartBooksUnion(from: shelves)
    } else {
      let section = makeContinueListeningShelf(
        id: "audiobook-continue-supplement",
        books: candidates,
        podcastEpisodes: []
      )
      startShelves.insert(section, at: 0)
      recomputeStartBooksUnion(from: startShelves)
    }
  }

  func resolveLibrariesAfterServerFetch(userDefaultLibraryId: String?) async {
    let booksKey = normalizedLibraryPreferenceKey(Keys.booksLibrary)
    if booksKey == Keys.librarySelectionNone {
      selectedBooksLibrary = nil
      books = []
      libraryPage = 0
      libraryTotal = 0
      setShowAudiobooksTab(false)
    } else if !booksKey.isEmpty,
      let lib = libraries.first(where: { $0.id == booksKey && $0.isBookLibrary })
    {
      selectBooksLibrary(lib, navigateToCatalog: false)
    } else if let def = userDefaultLibraryId,
      let lib = libraries.first(where: { $0.id == def && $0.isBookLibrary })
    {
      selectBooksLibrary(lib, navigateToCatalog: false)
    } else if let first = sortedBookLibraries.first {
      selectBooksLibrary(first, navigateToCatalog: false)
    } else {
      selectedBooksLibrary = nil
      books = []
      libraryPage = 0
      libraryTotal = 0
      UserDefaults.standard.set(Keys.librarySelectionNone, forKey: Keys.booksLibrary)
      setShowAudiobooksTab(false)
    }
    syncAudiobooksTabVisibilityFromLibraries()
    resolveEbooksLibraryAfterServerFetch(userDefaultLibraryId: userDefaultLibraryId)

    let podKey = normalizedLibraryPreferenceKey(Keys.podcastsLibrary)
    if podKey == Keys.librarySelectionNone {
      selectedPodcastLibrary = nil
      podcastEpisodes = []
      podcastLibraryPage = 0
      podcastLibraryTotal = 0
    } else if !podKey.isEmpty,
      let lib = libraries.first(where: { $0.id == podKey && $0.isPodcastLibrary })
    {
      selectPodcastLibrary(lib, navigateToCatalog: false)
    } else if let first = sortedPodcastLibraries.first {
      selectPodcastLibrary(first, navigateToCatalog: false)
    } else {
      clearPodcastLibraryStateWithoutPersistingNone()
      UserDefaults.standard.set(Keys.librarySelectionNone, forKey: Keys.podcastsLibrary)
      setShowPodcastsTab(false)
    }
    syncPodcastsTabVisibilityFromLibraries()
    reconcileActiveLibraryIdsWithServerLibraries()
    refreshStartSettingsCategoryListLabels()
    Task { await refreshNewestEpisodesShelf() }
  }


  func upsertStoredAccountFromUser(_ user: ABSUser, serverURL: String, markActive: Bool) {
    let userId = user.id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !userId.isEmpty else { return }
    let key = ABSStoredAccount.makeKey(serverURL: serverURL, userId: userId)
    if let idx = storedAccounts.firstIndex(where: { $0.accountKey == key }) {
      // Leeres Token (Server liefert Legacy-Feld nicht mehr) darf gespeichertes Token nicht überschreiben.
      if !user.effectiveBearerToken.isEmpty { storedAccounts[idx].token = user.effectiveBearerToken }
      storedAccounts[idx].refreshToken = user.refreshToken
      storedAccounts[idx].serverURL = serverURL
      storedAccounts[idx].userId = userId
      storedAccounts[idx].username = user.username
      storedAccounts[idx].userType = user.type
    } else {
      storedAccounts.append(
        ABSStoredAccount(
          accountKey: key,
          serverURL: serverURL,
          token: user.effectiveBearerToken,
          refreshToken: user.refreshToken,
          userId: userId,
          username: user.username,
          userType: user.type,
          booksLibraryId: nil,
          podcastsLibraryId: nil,
          ebooksLibraryId: nil,
          lastUsedAt: Date()
        ))
    }
    if markActive {
      activeAccountKey = key
      ABSStoredAccountsPersistence.saveActiveAccountKey(key)
    }
    persistStoredAccounts()
  }

  func resolvedStoredAccountKey() -> String? {
    let userId = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !userId.isEmpty else { return activeAccountKey }
    return ABSStoredAccount.makeKey(serverURL: serverURL, userId: userId)
  }

  func persistStoredAccounts() {
    ABSStoredAccountsPersistence.saveAccounts(storedAccounts)
  }

  func applyLibraryPreferencesFromStoredAccount(_ account: ABSStoredAccount) {
    applyStoredLibraryPreference(account.booksLibraryId, key: Keys.booksLibrary)
    applyStoredLibraryPreference(account.podcastsLibraryId, key: Keys.podcastsLibrary)
    applyStoredLibraryPreference(account.primaryEbooksLibraryId, key: Keys.ebooksLibrary)
    let booksPref = account.booksLibraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let podcastsPref = account.podcastsLibraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let ebooksPref = account.primaryEbooksLibraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    showAudiobooksTab = booksPref != Keys.librarySelectionNone
    showEbooksTab = ebooksPref != Keys.librarySelectionNone
    showPodcastsTab = podcastsPref != Keys.librarySelectionNone
    // Der neue Account löst seine eBook-Primary selbst auf (Kaltstart-Restore bzw. Server-Fetch).
    selectedEbooksLibrary = nil
    focusedEbooksLibrary = nil
    if let ids = account.activeBooksLibraryIds {
      applyActiveBooksLibraryIds(ids)
    } else {
      // Legacy-Account: Primary allein aktiv.
      let primary = booksPref
      if !primary.isEmpty, primary != Keys.librarySelectionNone {
        applyActiveBooksLibraryIds([primary])
      } else {
        applyActiveBooksLibraryIds([])
      }
    }
    if let ids = account.activePodcastLibraryIds {
      applyActivePodcastLibraryIds(ids)
    } else {
      let primary = podcastsPref
      if !primary.isEmpty, primary != Keys.librarySelectionNone {
        applyActivePodcastLibraryIds([primary])
      } else {
        applyActivePodcastLibraryIds([])
      }
    }
    focusedBooksLibrary = nil
    focusedPodcastLibrary = nil
    applyActiveEbooksLibraryIdsFromStoredAccount(account.activeEbooksLibraryIds)
  }

  private func applyStoredLibraryPreference(_ value: String?, key: String) {
    if let value, !value.isEmpty {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func clearInMemorySessionState(clearCredentials: Bool) {
    parkLocalPlaybackBeforeSessionClear()
    stopServerWatch()
    isClearingSessionState = true
    defer { isClearingSessionState = false }
    cancelDeferredBootstrapWork()
    resetSessionExpiry()
    mainTab = .start
    if clearCredentials {
      clearCoverImageCache()
    }
    suppressOfflineModeSideEffects = true
    offlineHomeMode = false
    offlineHomeModeAuto = false
    isServerReachable = false
    isAppBootstrapInProgress = false
    pendingPostOfflineModeProgressSync = false
    pendingPostOfflineModeCatalogReload = false
    clearPendingLocalProgressSyncKeysInMemory()
    pendingEbookProgressOverrideByItemId = [:]
    // Ausstehender eBook-Stand gehört zum verlassenen Account — nie mit dem Client des nächsten senden.
    ebookProgressSyncTask?.cancel()
    ebookProgressSyncTask = nil
    pendingEbookProgressSync = nil
    lastSyncedEbookFractionByItemId = [:]
    suppressOfflineModeSideEffects = false
    if clearCredentials {
      token = ""
      refreshToken = ""
      serverURL = ""
      UserDefaults.standard.removeObject(forKey: Keys.token)
      UserDefaults.standard.removeObject(forKey: Keys.refreshToken)
      UserDefaults.standard.removeObject(forKey: Keys.server)
    }
    isServerAdmin = false
    isServerRoot = false
    canUpdateLibrary = false
    canDeleteLibrary = false
    canUploadToLibrary = false
    transcriptPrefetcher.sharing.reset()
    playlists.reset()
    serverSettings = nil
    client = nil
    libraries = []
    selectedBooksLibrary = nil
    selectedEbooksLibrary = nil
    selectedPodcastLibrary = nil
    focusedBooksLibrary = nil
    focusedEbooksLibrary = nil
    focusedPodcastLibrary = nil
    activeBooksLibraryIds = []
    activeEbooksLibraryIds = []
    activePodcastLibraryIds = []
    books = []
    podcastEpisodes = []
    pendingPodcastRefreshOnResume = false
    podcastShows = []
    podcastSelectedShowId = nil
    podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    podcastFilteredEpisodes = []
    podcastFilteredEpisodesByShowId = [:]
    clearPodcastRssFeedCache()
    podcastRssFeedLoadInProgressShowIds = []
    podcastLibraryPage = 0
    podcastLibraryTotal = 0
    startBooks = []
    startShelves = []
    searchBooks = []
    searchAuthors = []
    searchNarrators = []
    searchSeries = []
    searchTags = []
    searchGenres = []
    searchText = ""
    podcastSearchText = ""
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    libraryCatalogQuickFilter = nil
    booksBrowseSection = .books
    resetBooksBrowseLists()
    clearSearchResults()
    clearPodcastSearchResults()
    clearPodcastLibrarySearchResults()
    podcastLibrarySearchText = ""
    podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    clearPodcastDirectorySearch()
    clearPodcastCharts()
    podcastDirectoryCountryOverride = nil
    syncPodcastDirectoryEffectiveCountry()
    progressByItemId = [:]
    clearPendingLocalProgressSyncKeysInMemory()
    pendingEbookProgressOverrideByItemId = [:]
    localFinishedProgressKeys = []
    discardedProgressAtMs = [:]
    suppressedContinueListeningKeys = []
    m4bEncodePollTask?.cancel()
    m4bEncodePollTask = nil
    m4bAdminSocket.disconnect()
    m4bSocketBound = false
    m4bEncodeJobs = []
    m4bEncodeProgressStore.clearAll()
    // Discard-/Finished-Keys nicht als leeres Set unter der *alten* serverURL persistieren —
    // sonst gehen Reset-Schutz und lokale Finished-Markierungen des verlassenen Accounts verloren.
    localProgressLoaded = false
    bookmarks = []
    clearPendingBookmarkChangesInMemory()
    ebookReaderSession = nil
    isPreparingEbook = false
    sessionUserId = ""
    sessionUsername = ""
    sessionUserType = ""
    UserDefaults.standard.removeObject(forKey: Keys.sessionUserId)
    EbookLocalStore.updateActiveSession(account: clearCredentials ? nil : cacheAccountURL(), userId: nil)
    PlayerTranscriptCacheStore.updateActiveAccount(clearCredentials ? nil : cacheAccountURL())
    serverListeningStats = nil
    listeningStatsFetchedAt = nil
    listeningAchievementsRebuildTask?.cancel()
    listeningAchievementsSnapshot = .empty
    lastHomeListeningStatsRefreshAttempt = nil
    UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
    if clearCredentials {
      UserDefaults.standard.removeObject(forKey: Keys.booksLibrary)
      UserDefaults.standard.removeObject(forKey: Keys.ebooksLibrary)
      UserDefaults.standard.removeObject(forKey: Keys.podcastsLibrary)
      UserDefaults.standard.removeObject(forKey: Keys.library)
      UserDefaults.standard.removeObject(forKey: activeBooksLibraryIdsDefaultsKey())
      UserDefaults.standard.removeObject(forKey: activePodcastLibraryIdsDefaultsKey())
      removeActiveEbooksLibraryIdsFromUserDefaults()
    }
    UserDefaults.standard.removeObject(forKey: Keys.startDisabledCategories)
    UserDefaults.standard.removeObject(forKey: Keys.homeBrowseCategory)
    UserDefaults.standard.removeObject(forKey: cachedLaunchArtifactsDefaultsKey())
    startDisabledCategories = []
    homeBrowseCategory = ABSStartShelfLocalization.homeBrowseContinueSectionID
    startSettingsCategoryList = ABSStartShelfLocalization.settingsCategoryOrder.map {
      (category: $0, label: ABSStartShelfLocalization.displayTitle(category: $0, serverLabel: ""))
    }
    browseCollectionBooksById = [:]
    browseNarratorCoverItemIdByNarratorName = [:]
    entityDetailBooks = []
    entityDetailTotal = 0
    entityDetailDescription = nil
    entityDetailMetaReady = false
    entityDetailAuthorSeriesSections = []
    entityDetailAuthorStandaloneBooks = []
    entityDetailNavKey = nil
    entityDetailPage = 0
    libraryPage = 0
    libraryTotal = 0
    podcastAutoDownloadEnabled = false
    podcastAutoDownloadInterval = .default
    podcastMaxEpisodesToKeep = 0
    podcastMaxNewEpisodesToDownload = 3
    podcastShowTranscriptionLanguage = ""
    podcastShowTranscriptionLanguageShowId = nil
    podcastRssFeedPreviewEpisodes = []
    podcastRssFeedPreviewForShowId = nil
    player.tearDownPlayer()
    downloadedShelfBooks = []
    downloadedItemIds = []
    downloadStorageIdByLibraryItemId = [:]
    invalidateDownloadedAudiobooksFullMetadataCache()
    isRestoringLaunchPlayback = false
    isPreparingPlayback = false
    libraryEntityDetailNav = nil
    ebooksEntityDetailNav = nil
    homeEntityDetailNav = nil
    searchEntityDetailNav = nil
    localProgressLoaded = false
  }

  func selectBooksLibrary(_ lib: ABSLibrary, navigateToCatalog: Bool = false) {
    if selectedBooksLibrary?.id == lib.id {
      if selectedBooksLibrary?.name != lib.name || selectedBooksLibrary?.mediaType != lib.mediaType {
        selectedBooksLibrary = lib
      }
      if !activeBooksLibraryIdSet.contains(lib.id) {
        var next = activeBooksLibraryIds
        next.insert(lib.id, at: 0)
        applyActiveBooksLibraryIds(next)
      }
      focusedBooksLibrary = lib
      if books.isEmpty {
        restoreBooksCatalogAndHomeFromLocalStore(libraryIdOverride: lib.id)
        restoreAllBrowseListsFromLocalStore()
      }
      setShowAudiobooksTab(true)
      if navigateToCatalog { navigateToMedia(.audiobooks) }
      return
    }
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    libraryCatalogQuickFilter = nil
    booksBrowseSection = .books
    resetBooksBrowseLists()
    selectedBooksLibrary = lib
    UserDefaults.standard.set(lib.id, forKey: Keys.booksLibrary)
    var next = activeBooksLibraryIds
    if !next.contains(lib.id) { next.insert(lib.id, at: 0) }
    applyActiveBooksLibraryIds(next)
    focusedBooksLibrary = lib
    syncStoredAccountFromSession()
    setShowAudiobooksTab(true)
    if navigateToCatalog { navigateToMedia(.audiobooks) }
    restoreBooksCatalogAndHomeFromLocalStore(libraryIdOverride: lib.id)
    restoreAllBrowseListsFromLocalStore()
  }

  func selectPodcastLibrary(_ lib: ABSLibrary, navigateToCatalog: Bool = false) {
    if selectedPodcastLibrary?.id == lib.id {
      if selectedPodcastLibrary?.name != lib.name || selectedPodcastLibrary?.mediaType != lib.mediaType {
        selectedPodcastLibrary = lib
      }
      if !activePodcastLibraryIdSet.contains(lib.id) {
        var next = activePodcastLibraryIds
        next.insert(lib.id, at: 0)
        applyActivePodcastLibraryIds(next)
      }
      focusedPodcastLibrary = lib
      if podcastEpisodes.isEmpty, podcastShows.isEmpty {
        restorePodcastCatalogFromLocalStore(libraryIdOverride: lib.id)
      }
      setShowPodcastsTab(true)
      if navigateToCatalog, showPodcastsTab { navigateToMedia(.podcasts) }
      return
    }
    podcastSelectedShowId = nil
    podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    podcastFilteredEpisodes = []
    selectedPodcastLibrary = lib
    UserDefaults.standard.set(lib.id, forKey: Keys.podcastsLibrary)
    var next = activePodcastLibraryIds
    if !next.contains(lib.id) { next.insert(lib.id, at: 0) }
    applyActivePodcastLibraryIds(next)
    focusedPodcastLibrary = lib
    syncStoredAccountFromSession()
    setShowPodcastsTab(true)
    if navigateToCatalog, showPodcastsTab { navigateToMedia(.podcasts) }
    restorePodcastCatalogFromLocalStore(libraryIdOverride: lib.id)
    refreshStartSettingsCategoryListLabels()
    Task { await refreshNewestEpisodesShelf() }
  }

  func clearBooksLibrarySelection() {
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    booksBrowseSection = .books
    resetBooksBrowseLists()
    selectedBooksLibrary = nil
    focusedBooksLibrary = nil
    books = []
    libraryPage = 0
    libraryTotal = 0
    applyActiveBooksLibraryIds([])
    UserDefaults.standard.set(Keys.librarySelectionNone, forKey: Keys.booksLibrary)
    syncStoredAccountFromSession()
    setShowAudiobooksTab(false)
    Task { await loadStartDashboard() }
  }

  func clearPodcastLibrarySelection() {
    clearPodcastLibraryStateWithoutPersistingNone()
    applyActivePodcastLibraryIds([])
    UserDefaults.standard.set(Keys.librarySelectionNone, forKey: Keys.podcastsLibrary)
    syncStoredAccountFromSession()
    setShowPodcastsTab(false)
    refreshStartSettingsCategoryListLabels()
    removeNewestEpisodesShelfIfNeeded()
    Task { await loadStartDashboard() }
  }

  private func clearPodcastLibraryStateWithoutPersistingNone() {
    selectedPodcastLibrary = nil
    focusedPodcastLibrary = nil
    podcastEpisodes = []
    podcastShows = []
    podcastSelectedShowId = nil
    podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    podcastFilteredEpisodes = []
    podcastLibraryPage = 0
    podcastLibraryTotal = 0
  }

  /// Kaltstart: Bibliothekswahl synchron (billig), schwere SwiftData-Ladung (Progress/Bookmarks/Home-Regale)
  /// off-MainActor — kein synchroner Block vor dem ersten Frame (vgl. `restoreBooksCatalogPagesFromLocalStoreAsync`).
  private func scheduleHomeLaunchRestoreFromLocalStore() {
    let sp = AppLog.launchSignposter.beginInterval("restoreHome")
    guard cacheAccountURL() != nil else {
      AppLog.launchSignposter.endInterval("restoreHome", sp)
      return
    }
    homeContinueRestoreGeneration &+= 1
    let restoreGeneration = homeContinueRestoreGeneration
    isHomeContinueRestoreInProgress = true
    // Synchron nur UserDefaults: jeder LocalStore-Zugriff öffnet den SwiftData-Container (inkl.
    // Migrationsplan) und liefe damit vor dem ersten Frame auf dem MainActor.
    let libId =
      UserDefaults.standard.string(forKey: Keys.booksLibrary)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone {
      selectedBooksLibrary = nil
    } else if !libId.isEmpty, selectedBooksLibrary == nil || selectedBooksLibrary?.id != libId {
      selectedBooksLibrary =
        libraries.first(where: { $0.id == libId && $0.isBookLibrary })
        ?? ABSLibrary(id: libId, name: String(localized: "Books"), mediaType: "book", displayOrder: nil)
    }
    homeLaunchLocalRestoreTask?.cancel()
    homeLaunchLocalRestoreTask = Task(priority: .userInitiated) { @MainActor [weak self] in
      defer {
        AppLog.launchSignposter.endInterval("restoreHome", sp)
        if self?.homeContinueRestoreGeneration == restoreGeneration {
          self?.isHomeContinueRestoreInProgress = false
        }
      }
      guard let self, !Task.isCancelled else { return }
      // Stats-Stand (Home-Karte „Your Listening“) parallel aus SwiftData — wird vor dem Ende des
      // Restores gesetzt, damit die Karte Teil des ersten Home-Layouts ist.
      let statsStore = self.currentLocalLibraryStore()
      async let launchListeningStats = Self.readCachedListeningStats(from: statsStore)
      // Bibliotheksliste + Podcast-Auswahl vor Continue-Cache (Local-DB-First).
      self.restoreLibrariesFromLocalStore()
      self.restorePodcastLibrarySelectionFromLocalStore()
      self.restoreEbooksLibrarySelectionFromLocalStore()
      guard !Task.isCancelled else { return }
      if libId == Keys.librarySelectionNone || libId.isEmpty {
        self.applyCachedListeningStats(await launchListeningStats, store: statsStore)
        self.applyLaunchHomeContinueAndEbookCache(libraryId: nil, parsed: [])
        return
      }
      let localStore = self.currentLocalLibraryStore()
      let shelfLibraryIds = self.homeShelvesCacheLibraryIds(primary: libId)
      // Progress optional: `nil` = nicht gelesen (kein Store/Fehler) — dann bleibt `ensureLocalProgressLoaded` zuständig.
      async let localSnapshot: ([ABSUserMediaProgress]?, [ABSAudioBookmark]) = {
        guard let localStore else { return (nil, []) }
        let progress = try? await localStore.fetchAllProgress()
        let bookmarks = (try? await localStore.fetchAllBookmarks()) ?? []
        return (progress, bookmarks)
      }()
      async let cachedShelvesTask: [ABSStartShelfSection]? = {
        guard let localStore else { return nil }
        for shelfLibId in shelfLibraryIds {
          if let cached = await localStore.fetchHomeShelves(libraryId: shelfLibId), !cached.isEmpty {
            return cached
          }
        }
        return nil
      }()
      let (loadedProgress, bookmarksList) = await localSnapshot
      let progressList = loadedProgress ?? []
      let cachedShelves = await cachedShelvesTask
      let cachedListeningStats = await launchListeningStats
      guard !Task.isCancelled else { return }
      self.applyCachedListeningStats(cachedListeningStats, store: statsStore)
      // Kaltstart-Flag am tatsächlichen Store-Inhalt ausrichten — nur hier ist er sicher bekannt.
      self.setHasCachedLaunchArtifacts(!progressList.isEmpty || !(cachedShelves ?? []).isEmpty)
      // Ganze Tabelle gelesen und noch derselbe Account-Store: als geladen markieren — sonst lädt
      // `ensureLocalProgressLoaded()` sie später noch einmal synchron auf dem Main-Context.
      let restoredWholeTable = loadedProgress != nil && localStore != nil
        && self.currentLocalLibraryStore() === localStore
      if restoredWholeTable {
        // Guard-Keys vor dem Merge — wie in `ensureLocalProgressLoaded`.
        self.loadLocalProgressGuardKeys()
      }
      if !progressList.isEmpty {
        self.applyUserProgress(progressList, persistToDisk: false)
      }
      if restoredWholeTable {
        self.localProgressLoaded = true
      }
      if !bookmarksList.isEmpty {
        self.applyUserBookmarks(bookmarksList, persistToDisk: false)
      }
      if self.offlineHomeUIActive {
        self.applyOfflineStartDashboard()
        return
      }
      if let cached = cachedShelves, self.applyRestoredHomeShelvesFromCache(cached) {
        return
      }
      self.applyLaunchHomeContinueAndEbookCache(libraryId: libId, parsed: cachedShelves ?? [])
    }
  }

  /// Kaltstart: Home-Regale + Fortschritt synchron (ein Frame, kein Katalog-Scan).
  /// Weiterhin genutzt für reaktive Bibliothekswechsel (`restoreBooksCatalogAndHomeFromLocalStore`) — dort ist
  /// sofortige Zustandsübernahme gewünscht, kein Kaltstart-Block.
  func restoreHomeLaunchStateFromLocalStore(libraryIdOverride: String? = nil) {
    let sp = AppLog.launchSignposter.beginInterval("restoreHome")
    defer { AppLog.launchSignposter.endInterval("restoreHome", sp) }
    guard cacheAccountURL() != nil else { return }
    let context = currentLocalLibraryMainContext()
    if let context {
      // Guard-Keys vor dem Merge laden — danach gilt die Tabelle als geladen (kein zweiter Fetch).
      loadLocalProgressGuardKeys()
      let progressRows = try? context.fetch(FetchDescriptor<LocalProgress>())
      if let progressRows, !progressRows.isEmpty {
        applyUserProgress(progressRows.map { $0.toABSUserMediaProgress() }, persistToDisk: false)
      }
      if progressRows != nil {
        localProgressLoaded = true
      }
      let bookmarkRows = (try? context.fetch(FetchDescriptor<LocalBookmark>())) ?? []
      if !bookmarkRows.isEmpty {
        applyUserBookmarks(bookmarkRows.map { $0.toABSAudioBookmark() }, persistToDisk: false)
      }
      // Home-Stats-Karte (z. B. nach Account-Wechsel): Achievements (wenige Zeilen) sofort, die
      // Rohstatistik für die Wochenwerte off-MainActor hinterher.
      if listeningAchievementsSnapshot.savedAt == nil,
        let snapshot = LocalLibraryQueries.achievementsSnapshot(context: context)
      {
        listeningAchievementsSnapshot = snapshot
      }
      if listeningStats == nil, let store = currentLocalLibraryStore() {
        Task(priority: .userInitiated) { @MainActor [weak self] in
          let cached = await Self.readCachedListeningStats(from: store)
          self?.applyCachedListeningStats(cached, store: store)
        }
      }
    }
    // Bibliotheksliste + Podcast-Auswahl vor Continue-Cache (Local-DB-First).
    restoreLibrariesFromLocalStore()
    restorePodcastLibrarySelectionFromLocalStore()
    restoreEbooksLibrarySelectionFromLocalStore()
    let libId =
      (libraryIdOverride ?? UserDefaults.standard.string(forKey: Keys.booksLibrary))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone {
      selectedBooksLibrary = nil
      applyLaunchHomeContinueAndEbookCache(libraryId: nil, parsed: [])
      return
    }
    guard !libId.isEmpty else {
      applyLaunchHomeContinueAndEbookCache(libraryId: nil, parsed: [])
      return
    }
    if selectedBooksLibrary == nil || selectedBooksLibrary?.id != libId {
      selectedBooksLibrary =
        libraries.first(where: { $0.id == libId && $0.isBookLibrary })
        ?? ABSLibrary(id: libId, name: String(localized: "Books"), mediaType: "book", displayOrder: nil)
    }
    if offlineHomeUIActive {
      applyOfflineStartDashboard()
      return
    }
    var parsed: [ABSStartShelfSection] = []
    if let context {
      for shelfLibId in homeShelvesCacheLibraryIds(primary: libId) {
        if let cached = LocalLibraryQueries.homeShelves(context: context, libraryId: shelfLibId),
          !cached.isEmpty
        {
          parsed = cached
          break
        }
      }
      if applyRestoredHomeShelvesFromCache(parsed) {
        return
      }
    }
    applyLaunchHomeContinueAndEbookCache(libraryId: libId, parsed: parsed)
  }

  /// Library-IDs für Home-Shelves-Cache: Primary zuerst, dann weitere aktive Books-Libraries.
  private func homeShelvesCacheLibraryIds(primary: String) -> [String] {
    var ids: [String] = []
    let primaryId = primary.trimmingCharacters(in: .whitespacesAndNewlines)
    if !primaryId.isEmpty { ids.append(primaryId) }
    for id in activeBooksLibraryIds {
      let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, !ids.contains(trimmed) else { continue }
      ids.append(trimmed)
    }
    return ids
  }

  /// Gecachte Home-Regale beim Kaltstart anwenden.
  /// Finished-Filter nur mit geladenem Progress — sonst würde Continue Listening geleert.
  @discardableResult
  private func applyRestoredHomeShelvesFromCache(_ parsed: [ABSStartShelfSection]) -> Bool {
    let visible = parsed.filter { isStartCategoryEnabled($0.category) }
    guard !visible.isEmpty else { return false }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      startShelves = visible
      recomputeStartBooksUnion(from: visible)
      updateStartSettingsCategoryList(parsed: parsed)
      applyContinueListeningFromCachedItemsInProgress()
      repairContinueListeningShelfFromLocalProgressOnly()
      if !progressByItemId.isEmpty {
        syncContinueListeningShelvesWithProgress()
      }
    }
    if !startShelves.isEmpty {
      // Cache-Restore: Cover der sichtbaren Regale sofort in den Memory-Cache promoten,
      // damit Home ohne Placeholder-Flash rendert (siehe prefetchHomeShelfCovers).
      prefetchHomeShelfCovers()
    }
    return !startShelves.isEmpty
  }

  /// Continue-Regale aus LocalStore, wenn kein `/personalized`-Snapshot da ist.
  private func applyLaunchHomeContinueAndEbookCache(
    libraryId: String?,
    parsed: [ABSStartShelfSection]
  ) {
    if offlineHomeUIActive {
      applyOfflineStartDashboard()
      return
    }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      if libraryId == nil {
        repairContinueListeningShelfFromLocalProgressOnly()
      } else {
        applyContinueListeningFromCachedItemsInProgress()
        repairContinueListeningShelfFromLocalProgressOnly()
        if !progressByItemId.isEmpty {
          syncContinueListeningShelvesWithProgress()
        }
      }
      // Immer setzen, auch ohne Regal-Snapshot: `startShelves(forHomeBrowseSection:)` iteriert über diese
      // Liste. Bleibt sie leer, zeigt Home „alle Regale aus“, obwohl die lokal rekonstruierten
      // Continue-Regale bereits in `startShelves` stehen. Die Reihenfolge ist rein lokal berechenbar.
      updateStartSettingsCategoryList(parsed: parsed)
    }
  }

  /// Wartet auf den async LocalStore-Continue-Restore — Bootstrap darf nicht vorher force-refreshen.
  func waitForHomeContinueLaunchRestoreIfNeeded() async {
    if let task = homeLaunchLocalRestoreTask {
      await task.value
    }
  }

  /// Nach erstem Frame: nur Downloads — große Katalog-Caches erst bei Tab-Besuch (Home bleibt flüssig).
  func scheduleFinishDeferredLaunchLocalRestore() {
    launchLocalRestoreTask?.cancel()
    launchLocalRestoreTask = Task(priority: .utility) { @MainActor [weak self] in
      await Task.yield()
      guard let self, !Task.isCancelled else { return }
      self.refreshDownloadedShelfFromManifests()
    }
  }

  var deferredBooksCatalogLocalRestoreScheduled = false
  var deferredBrowseListsLocalRestoreScheduled = false

  /// LocalStore-Restore (Tab-Wechsel / Bibliothekswahl / Account-Wechsel) — Katalogseiten off-MainActor geladen.
  func finishDeferredLaunchLocalRestore() async {
    await restoreBooksCatalogPagesFromLocalStoreAsync()
    restorePodcastCatalogFromLocalStore()
    restoreAllBrowseListsFromLocalStore()
    refreshDownloadedShelfFromManifests()
  }

  /// Nur paginierter Katalog — keine Home-Regale (die kommen aus `restoreHomeLaunchStateFromLocalStore`).
  private func restoreBooksCatalogPagesFromLocalStore(libraryIdOverride: String? = nil) {
    guard let context = currentLocalLibraryMainContext() else { return }
    let libId =
      (libraryIdOverride ?? UserDefaults.standard.string(forKey: Keys.booksLibrary))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone || libId.isEmpty {
      if libraryIdOverride != nil || libId == Keys.librarySelectionNone {
        applyBooksCatalogLocalMerge(books: [], total: 0, nextPage: 0)
      }
      return
    }
    let ascending = catalogSortField == .random ? true : !catalogSortDescending
    let sortKey = catalogSortField.apiSortParameter
    let filter = activeLibraryFilter
    if let merged = LocalLibraryQueries.catalog(
      context: context, libraryId: libId, sortField: sortKey, ascending: ascending, filterKey: filter,
      pageLimit: Self.libraryCatalogPageLimit
    ) {
      applyBooksCatalogLocalMerge(books: merged.items, total: merged.total, nextPage: merged.nextPage)
    } else if libraryIdOverride != nil {
      applyBooksCatalogLocalMerge(books: [], total: 0, nextPage: 0)
    }
  }

  func restoreBooksCatalogPagesFromLocalStoreAsync(libraryIdOverride: String? = nil) async {
    guard let store = currentLocalLibraryStore() else { return }
    let libId =
      (libraryIdOverride ?? UserDefaults.standard.string(forKey: Keys.booksLibrary))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone || libId.isEmpty {
      if libraryIdOverride != nil || libId == Keys.librarySelectionNone {
        applyBooksCatalogLocalMerge(books: [], total: 0, nextPage: 0)
      }
      return
    }
    let ascending = catalogSortField == .random ? true : !catalogSortDescending
    let sortKey = catalogSortField.apiSortParameter
    let filter = activeLibraryFilter
    let pageLimit = Self.libraryCatalogPageLimit
    let merged = await store.fetchCatalog(
      libraryId: libId, sortField: sortKey, ascending: ascending, filterKey: filter, pageLimit: pageLimit)
    guard let merged else {
      if libraryIdOverride != nil {
        applyBooksCatalogLocalMerge(books: [], total: 0, nextPage: 0)
      }
      return
    }
    applyBooksCatalogLocalMerge(books: merged.items, total: merged.total, nextPage: merged.nextPage)
  }

  private func applyBooksCatalogLocalMerge(books: [ABSBook], total: Int, nextPage: Int) {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      self.books = books
      libraryTotal = total
      libraryPage = nextPage
    }
  }

  /// Baut den Katalog aus der lokalen SwiftData-DB auf — nur für die SOFORT-Anzeige, bevor der
  /// Server antwortet (`reloadLibrary` ersetzt die Liste bei jedem Reset unten verbindlich durch
  /// die frische Server-Seite 0). Rückgabe `true`, wenn `books` lokal gefüllt wurde:
  /// 1. Gecachte Katalogseiten in **Server-Reihenfolge**, wenn Sort/Filter exakt passen.
  /// 2. Optional `LocalBook`-Superset, client-seitig sortiert — nur offline sinnvoll. Online
  ///    würde der Superset kurz die ganze lokale Lib zeigen und gleich durch Server-Seite 0
  ///    ersetzt (sichtbarer Flash falscher Bücher beim Sort-/Filterwechsel).
  @discardableResult
  func loadLibraryFromLocalStore(allowSupersetFallback: Bool = false) -> Bool {
    guard let context = currentLocalLibraryMainContext(),
      let libId = selectedBooksLibrary?.id else { return false }
    let ascending = catalogSortField == .random ? true : !catalogSortDescending
    let sortKey = catalogSortField.apiSortParameter
    if let merged = LocalLibraryQueries.catalog(
      context: context, libraryId: libId, sortField: sortKey, ascending: ascending,
      filterKey: activeLibraryFilter, pageLimit: Self.libraryCatalogPageLimit
    ), !merged.items.isEmpty {
      applyBooksCatalogLocalMerge(books: merged.items, total: merged.total, nextPage: merged.nextPage)
      return true
    }
    // Superset nur offline (oder wenn explizit erlaubt): online wartet `reloadLibrary` auf
    // Server-Seite 0 statt eine abweichende Voll-Liste zwischenzublenden.
    guard allowSupersetFallback, activeLibraryFilter == nil,
      LocalLibraryQueries.supportsLocalBookSort(catalogSortField) || !isNetworkReachable
    else { return false }
    let localBooks = LocalLibraryQueries.allBooks(
      context: context, libraryId: libId,
      sortField: catalogSortField, descending: catalogSortDescending
    )
    guard !localBooks.isEmpty else { return false }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      books = localBooks
      libraryTotal = localBooks.count
      // Lokale Quelle ist komplett — keine serverseitige Pagination mehr nötig.
      // `libraryPage` hochsetzen, damit `loadMoreIfNeeded` (books.count < libraryTotal)
      // nicht erneut Server-Seiten anfordert, solange der Refresh noch läuft.
      libraryPage = max(1, (localBooks.count + Self.libraryCatalogPageLimit - 1)
        / Self.libraryCatalogPageLimit)
    }
    return true
  }

  /// Ersetzt bei einem stillen, unbeauftragten Hintergrund-Refresh (`preserveOtherCachedPages`)
  /// nur die ersten `pageBooks.count` Positionen von `books` durch die frische Server-Seite 0 —
  /// exakt in Server-Reihenfolge — und lässt bereits gescrollte Folgeseiten unangetastet.
  /// Dubletten (ein Buch, das die Seite jetzt enthält, aber vorher weiter hinten stand, oder
  /// umgekehrt) werden aus dem hinteren Teil entfernt, dessen Reihenfolge bleibt sonst unverändert.
  func mergeServerFirstPageIntoLocalBooksPreservingRest(_ pageBooks: [ABSBook], total: Int) {
    guard !pageBooks.isEmpty else {
      libraryTotal = max(books.count, total)
      return
    }
    let pageIds = Set(pageBooks.map(\.id))
    let rest = books.count > pageBooks.count
      ? Array(books[pageBooks.count...]).filter { !pageIds.contains($0.id) }
      : []
    let merged = pageBooks + rest
    let unchanged =
      merged.count == books.count
      && zip(merged, books).allSatisfy { $0.id == $1.id && $0.updatedAt == $1.updatedAt }
    if !unchanged {
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        books = merged
      }
    }
    libraryTotal = max(merged.count, total)
  }

  private func browseEbooksSortKey() -> (sort: String, descending: Bool) {
    let descending = catalogSortField == .random ? false : catalogSortDescending
    return (catalogSortField.apiSortParameter, descending)
  }

  func applyEbookCatalogQuickFilter(_ filter: LibraryCatalogQuickFilter?) {
    guard ebookCatalogQuickFilter != filter else { return }
    requestLibraryCatalogScrollToTop()
    ebookCatalogQuickFilter = filter
  }

  /// eBook-Liste nach Schnellfilter — Fortschritt/Download beziehen sich aufs eBook, nicht aufs Hörbuch.
  func browseEbooksFiltered(_ books: [ABSBook]) -> [ABSBook] {
    guard let filter = ebookCatalogQuickFilter else { return books }
    return books.filter { book in
      let fraction = ebookDisplayProgressFraction(libraryItemId: book.id) ?? 0
      switch filter {
      case .inProgress: return fraction > 0.005 && fraction < 0.995
      case .finished: return fraction >= 0.995
      case .notStarted: return fraction <= 0.005
      case .downloaded: return cachedEbookFormat(libraryItemId: book.id) != nil
      }
    }
  }

  func ensureBrowseEbooksLoaded() async {
    await loadBrowseEbooks(force: false)
  }

  /// Offline-Modus: nur bereits heruntergeladene eBooks zeigen (wie der Audiobooks-Tab nur Downloads).
  private func ebooksTabVisibleRows(_ books: [ABSBook]) -> [ABSBook] {
    let filtered = browseEbooksFiltered(books)
    guard offlineHomeUIActive, ebookCatalogQuickFilter != .downloaded else { return filtered }
    return filtered.filter { cachedEbookFormat(libraryItemId: $0.id) != nil }
  }

  /// eBooks-Tab: reine eBooks (ohne Hörspuren) nach Schnellfilter/Offline-Modus.
  func ebooksTabPureRows() -> [ABSBook] {
    ebooksTabVisibleRows(browseEbooks)
  }

  /// eBooks-Tab: Hörbücher mit angehängtem eBook nach Schnellfilter/Offline-Modus.
  func ebooksTabAudiobookRows() -> [ABSBook] {
    ebooksTabVisibleRows(browseEbooksSupplementary)
  }

  /// Pull-to-Refresh im eBooks-Tab.
  func refreshEbooksTab() async {
    await performPullToRefresh { [self] in
      guard mayUseServerNetwork else {
        _ = restoreBrowseEbooksFromLocalStore()
        return
      }
      await refreshProgressFromServer()
      await loadBrowseEbooks(force: true)
    }
  }

  /// `true`, sobald ein Server-Fetch in dieser App-Session gelaufen ist — verhindert, dass ein
  /// veralteter/unvollständiger lokaler Flag-Stand (`catalogHasEbook`, geteilt mit dem Haupt-Katalog)
  /// den ersten Reload beim Öffnen des Tabs blockiert (sonst nur per Pull-to-Refresh sichtbar).
  private var browseEbooksSessionFetchDone = false

  private func loadBrowseEbooks(force: Bool) async {
    guard let lib = ebooksCatalogLibrary else { return }
    if browseEbooksLoading { return }
    if browseEbooksLibraryId != lib.id {
      // Andere Bibliothek fokussiert (Picker oder Tab-Wechsel) — alte Zeilen nicht stehen lassen.
      browseEbooks = []
      browseEbooksSupplementary = []
      browseEbooksTotal = 0
      browseEbooksNextPage = 0
      browseEbooksSessionFetchDone = false
      browseEbooksLibraryId = lib.id
    }
    if browseEbooks.isEmpty, browseEbooksSupplementary.isEmpty {
      // Online nur die exakte Server-Reihenfolge zeigen, sonst Spinner bis zur Antwort (wie Audiobooks).
      _ = restoreBrowseEbooksFromLocalStore(
        requireOrderSnapshot: isNetworkReachable && mayUseServerNetwork && client != nil)
    }
    if !force, browseEbooksSessionFetchDone { return }
    // Offline-Modus bzw. ohne Client: nur der lokale Spiegel (Downloads filtert der Tab selbst).
    if !isNetworkReachable || !mayUseServerNetwork || client == nil {
      _ = restoreBrowseEbooksFromLocalStore()
      return
    }
    await loadBrowseEbooksPage(reset: true)
    browseEbooksSessionFetchDone = true
  }

  func loadMoreBrowseEbooksIfNeeded(currentItemId: String) async {
    guard !browseEbooksLoading, hasMoreBrowseEbookPages else { return }
    guard let idx = browseEbooks.firstIndex(where: { $0.id == currentItemId }) else { return }
    guard idx >= browseEbooks.count - 8 else { return }
    await loadBrowseEbooksPage(reset: false)
  }

  /// Seiten-Ende anhand der Server-Zeilen — `browseEbooks.count` taugt nicht, weil Hörbücher
  /// aus dem eBook-Filter in die Supplementary-Liste wandern.
  private var hasMoreBrowseEbookPages: Bool {
    browseEbooksTotal > 0 && browseEbooksNextPage * Self.libraryCatalogPageLimit < browseEbooksTotal
  }

  private func loadBrowseEbooksPage(reset: Bool) async {
    guard let c = client, let lib = ebooksCatalogLibrary else { return }
    if !isNetworkReachable || !mayUseServerNetwork {
      _ = restoreBrowseEbooksFromLocalStore()
      return
    }
    if browseEbooksLoading { return }
    if reset {
      if browseEbooks.isEmpty, browseEbooksSupplementary.isEmpty {
        _ = restoreBrowseEbooksFromLocalStore(requireOrderSnapshot: true)
      }
    } else {
      guard hasMoreBrowseEbookPages else { return }
    }
    browseEbooksLoading = true
    defer { browseEbooksLoading = false }
    do {
      let (sort, descending) = browseEbooksSortKey()
      // Beim Reset alle Seiten sammeln und erst dann einmal veröffentlichen — sonst ersetzt Seite 0
      // die vollständige Cache-Liste und die Liste springt beim Öffnen.
      var page = reset ? 0 : browseEbooksNextPage
      var total = browseEbooksTotal
      var fetched: [ABSBook] = []
      repeat {
        let (ebookPage, _) = try await c.libraryItems(
          libraryId: lib.id,
          page: page,
          limit: Self.libraryCatalogPageLimit,
          sort: sort,
          ascending: !descending,
          minified: true,
          filter: Self.catalogFilterKey(group: "ebooks", value: "ebook")
        )
        total = ebookPage.total
        fetched.append(contentsOf: ebookPage.results)
        page += 1
        if ebookPage.results.isEmpty { break }
      } while reset && page * Self.libraryCatalogPageLimit < total

      // Während des Abrufs wurde eine andere Bibliothek fokussiert — Ergebnis verwerfen und
      // die neue Bibliothek laden (der laufende Abruf blockierte deren Start über `browseEbooksLoading`).
      guard ebooksCatalogLibrary?.id == lib.id else {
        Task { [weak self] in await self?.loadBrowseEbooks(force: true) }
        return
      }
      // Filter `ebooks.ebook` liefert auch Hörbücher mit Haupt-eBook — die gehören in die
      // Sektion „With audiobook“, nicht in die reine eBook-Liste.
      let usable = fetched.filter(\.isUsableEbookListRow)
      let rows = usable.filter { !$0.isPlayableAudiobook }
      let audiobooksWithEbook = usable.filter(\.isPlayableAudiobook)
      rememberEbookFormatsFromCatalog(usable)

      if reset {
        let (supPage, _) = try await c.libraryItems(
          libraryId: lib.id,
          page: 0,
          limit: 200,
          sort: sort,
          ascending: !descending,
          minified: false,
          filter: Self.catalogFilterKey(group: "ebooks", value: "supplementary")
        )
        var supRows = supPage.results.filter(\.isPlayableAudiobook)
        let supIds = Set(supRows.map(\.id))
        supRows.append(contentsOf: audiobooksWithEbook.filter { !supIds.contains($0.id) })
        rememberEbookFormatsFromCatalog(supRows)
        browseEbooksTotal = total
        browseEbooksNextPage = page
        browseEbooks = rows
        browseEbooksSupplementary = supRows
        saveBrowseEbooksOrder(libraryId: lib.id, pure: rows, supplementary: supRows)
        if let store = currentLocalLibraryStore() {
          do { try await store.upsertEbookCatalogBooks(pure: rows, supplementary: supRows) } catch {
            AppLog.library.warning("LocalStore upsertEbookCatalogBooks failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      } else {
        browseEbooksTotal = total
        browseEbooksNextPage = page
        let seen = Set(browseEbooks.map(\.id))
        browseEbooks.append(contentsOf: rows.filter { !seen.contains($0.id) })
        let seenSup = Set(browseEbooksSupplementary.map(\.id))
        let newAudiobooks = audiobooksWithEbook.filter { !seenSup.contains($0.id) }
        browseEbooksSupplementary.append(contentsOf: newAudiobooks)
        if let store = currentLocalLibraryStore() {
          do { try await store.upsertEbookCatalogBooks(pure: rows, supplementary: newAudiobooks) } catch {
            AppLog.library.warning("LocalStore upsertEbookCatalogBooks failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      }
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
    refreshEbookContinueReadingShelf()
  }

  /// Reihenfolge + Zuordnung (rein / mit Hörbuch) des letzten Server-Abrufs — der Cache-Start zeigt
  /// damit exakt dieselbe Liste wie danach der Server, statt nach Titel sortierter Flag-Treffer.
  private struct BrowseEbooksOrderSnapshot: Codable {
    let sortKey: String
    let pure: [String]
    let supplementary: [String]
  }

  private func browseEbooksOrderSortKey() -> String {
    let (sort, descending) = browseEbooksSortKey()
    return "\(sort)|\(descending)"
  }

  private func browseEbooksOrderDefaultsKey(libraryId: String) -> String {
    "\(Keys.ebookBrowseOrderPrefix)\(libraryId)"
  }

  private func saveBrowseEbooksOrder(libraryId: String, pure: [ABSBook], supplementary: [ABSBook]) {
    let snapshot = BrowseEbooksOrderSnapshot(
      sortKey: browseEbooksOrderSortKey(),
      pure: pure.map(\.id),
      supplementary: supplementary.map(\.id)
    )
    guard let data = try? ABSJSON.encoder().encode(snapshot) else { return }
    UserDefaults.standard.set(data, forKey: browseEbooksOrderDefaultsKey(libraryId: libraryId))
  }

  private func loadBrowseEbooksOrder(libraryId: String) -> BrowseEbooksOrderSnapshot? {
    guard
      let data = UserDefaults.standard.data(forKey: browseEbooksOrderDefaultsKey(libraryId: libraryId)),
      let snapshot = try? ABSJSON.decoder().decode(BrowseEbooksOrderSnapshot.self, from: data),
      snapshot.sortKey == browseEbooksOrderSortKey()
    else { return nil }
    return snapshot
  }

  /// Sortierwechsel: gemerkte Liste der neuen Sortierung sofort zeigen, sonst leeren →
  /// Spinner bis zur Server-Antwort (wie der Hörbuch-Katalog). Nie die alte Reihenfolge stehen lassen.
  func prepareBrowseEbooksForSortChange() {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      guard !restoreBrowseEbooksFromLocalStore(requireOrderSnapshot: isNetworkReachable) else { return }
      browseEbooks = []
      browseEbooksSupplementary = []
      browseEbooksTotal = 0
      browseEbooksNextPage = 0
    }
  }

  /// `requireOrderSnapshot`: nur mit gemerkter Server-Reihenfolge der aktuellen Sortierung
  /// wiederherstellen (online) — der Titel-sortierte Flag-Fallback bleibt fürs Offline-Lesen.
  @discardableResult
  private func restoreBrowseEbooksFromLocalStore(requireOrderSnapshot: Bool = false) -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = ebooksCatalogLibrary else { return false }
    var pure = LocalLibraryQueries.browsePureEbooks(context: context, libraryId: lib.id)
    var supp = LocalLibraryQueries.browseSupplementaryEbooks(context: context, libraryId: lib.id)
    if let snapshot = loadBrowseEbooksOrder(libraryId: lib.id) {
      var byId: [String: ABSBook] = [:]
      for book in pure + supp { byId[book.id] = book }
      let orderedPure = snapshot.pure.compactMap { byId[$0] }
      let orderedSupp = snapshot.supplementary.compactMap { byId[$0] }
      if !orderedPure.isEmpty || !orderedSupp.isEmpty {
        pure = orderedPure
        supp = orderedSupp
      } else if requireOrderSnapshot {
        return false
      }
    } else if requireOrderSnapshot {
      return false
    }
    guard !pure.isEmpty || !supp.isEmpty else { return false }
    browseEbooksLibraryId = lib.id
    browseEbooks = pure
    browseEbooksSupplementary = supp
    browseEbooksTotal = pure.count
    browseEbooksNextPage = (pure.count + Self.libraryCatalogPageLimit - 1) / Self.libraryCatalogPageLimit
    return true
  }

  /// Browse-Listen (Autoren, Serien, …) aus dem Datenträger — sofort sichtbar beim Tab-Wechsel.
  func restoreAllBrowseListsFromLocalStore() {
    guard cacheAccountURL() != nil, booksCatalogLibrary != nil else { return }
    _ = restoreBrowseAuthorsFromLocalStore()
    _ = restoreBrowseSeriesFromLocalStore()
    _ = restoreBrowseNarratorsFromLocalStore()
    _ = restoreBrowseCollectionsFromLocalStore()
    _ = restoreBrowseGenresFromLocalStore()
    _ = restoreBrowseTagsFromLocalStore()
  }

  /// `preserveOtherCachedPages`: bei stillen Hintergrund-Refreshes (gleicher Sort/Filter, z.B. deferred
  /// Bootstrap-Reload) den Cache-Slug **nicht** komplett löschen — nur Seite 0 wird sofort neu geholt,
  /// ein voller Wipe würde bei großen Bibliotheken bereits gecachte Folgeseiten bis zum nächsten Scroll
  /// verlieren. Bei echtem Sort-/Filter-/Bibliothekswechsel bleibt der destruktive Wipe (Default) korrekt,
  /// weil alte Seiten dort ohnehin nicht mehr zur neuen Reihenfolge passen.

  /// Kataloge gelten nach dieser Spanne als veraltet — Vordergrund-Wechsel stößt dann einen
  /// stillen Server-Refresh an, der auch die lokale DB fortschreibt (Listen bleiben cache-first).
  private static let catalogStaleRefreshInterval: TimeInterval = 15 * 60
  var lastBooksCatalogServerSyncAt: Date?
  private var lastPodcastCatalogServerSyncAt: Date?

  /// Vordergrund: Listen kommen sofort aus der lokalen DB — hier nur prüfen, ob der letzte
  /// Server-Abgleich zu lange her ist, und dann still im Hintergrund aktualisieren
  /// (`preserveOtherCachedPages`: gecachte Folgeseiten bleiben erhalten).
  func refreshCatalogsIfStaleOnForeground() {
    guard isLoggedIn, !offlineHomeUIActive, !isAppBootstrapInProgress,
      isNetworkReachable, client != nil
    else { return }
    let now = Date()
    let booksStale =
      selectedBooksLibrary != nil
      && (lastBooksCatalogServerSyncAt.map { now.timeIntervalSince($0) > Self.catalogStaleRefreshInterval } ?? true)
    let podcastsStale =
      selectedPodcastLibrary != nil
      && (lastPodcastCatalogServerSyncAt.map { now.timeIntervalSince($0) > Self.catalogStaleRefreshInterval } ?? true)
    guard booksStale || podcastsStale else { return }
    Task(priority: .utility) { @MainActor [weak self] in
      guard let self else { return }
      if booksStale {
        await self.reloadLibrary(reset: true, preserveOtherCachedPages: true)
      }
      if podcastsStale {
        await self.reloadPodcastLibrary(reset: true)
      }
    }
  }

  /// Vordergrund-Self-Heal: Falls eine Podcast-Folge im gesperrten/offline Zustand beendet wurde
  /// (Liste lokal erleichtert, kein Server-Reload gelaufen) ODER die Liste jetzt leer ist, einmal
  /// nachladen. Idempotent — schlägt der Reload fehlt oder ist offline, bleibt das Flag ohne Schaden.
  func applyPendingPodcastRefreshIfNeeded() {
    guard isLoggedIn, selectedPodcastLibrary != nil, !offlineHomeUIActive else { return }
    // Entweder explizit markiert (Folge während Sperre beendet) oder die Liste ist leer gefallen.
    let needsRefresh = pendingPodcastRefreshOnResume || podcastEpisodes.isEmpty
    guard needsRefresh else { return }
    pendingPodcastRefreshOnResume = false
    Task { @MainActor in
      await reloadPodcastLibrary(reset: true)
    }
  }

  func reloadPodcastLibrary(reset: Bool) async {
    guard let lib = podcastCatalogLibrary else { return }
    if offlineHomeUIActive {
      if podcastEpisodes.isEmpty {
        applyPodcastListFromLocalStore(libraryId: lib.id)
      }
      await reloadPodcastShowsCatalog()
      return
    }
    if !isNetworkReachable {
      if podcastEpisodes.isEmpty {
        applyPodcastListFromLocalStore(libraryId: lib.id)
      }
      if podcastShows.isEmpty {
        if let context = currentLocalLibraryMainContext(),
          let rows = LocalLibraryQueries.podcastShows(context: context, libraryId: lib.id)
        {
          podcastShows = sortedPodcastShows(rows)
        }
      }
      return
    }
    guard let c = client else { return }
    podcastLibraryReloadSerial &+= 1
    let reloadSerial = podcastLibraryReloadSerial
    let epoch = accountSessionEpoch
    let expectedLibraryId = lib.id
    // Store vor dem Request festhalten — nach dem `await` kann schon der Store eines anderen Accounts aktiv sein.
    let store = currentLocalLibraryStore()
    /// Antwort gehört noch zu diesem Reload, dieser Podcast-Bibliothek und diesem Account.
    func isCurrent() -> Bool {
      podcastLibraryReloadSerial == reloadSerial
        && accountSessionEpoch == epoch
        && podcastCatalogLibrary?.id == expectedLibraryId
    }
    isLoadingPodcasts = true
    defer {
      if podcastLibraryReloadSerial == reloadSerial {
        isLoadingPodcasts = false
      }
    }
    // Local-DB-First: bei Reset immer zuerst lokal anzeigen (nicht nur wenn leer).
    if reset {
      applyPodcastListFromLocalStore(libraryId: lib.id)
    }
    do {
      if reset {
        podcastLibraryPage = 0
        podcastEpisodesPagingFromRecentAPI = true
      }
      let pageIndex = podcastLibraryPage

      if podcastEpisodesPagingFromRecentAPI {
        let (res, _) = try await c.recentPodcastEpisodes(libraryId: lib.id, page: pageIndex, limit: 40)
        guard isCurrent() else { return }
        let rows = res.episodes.compactMap { ABSPodcastEpisodeListItem.fromDTO($0, libraryId: lib.id) }

        if rows.isEmpty, pageIndex == 0 {
          let fallback = unplayedEpisodesForNewFeed(
            await loadPodcastEpisodesFallback(client: c, libraryId: lib.id))
          guard isCurrent() else { return }
          if !fallback.isEmpty {
            podcastEpisodesPagingFromRecentAPI = false
            podcastEpisodes = fallback
            podcastLibraryTotal = fallback.count
            podcastLibraryPage = 1
            if let store {
              do { try await store.replacePodcastEpisodes(
                libraryId: lib.id, total: fallback.count, pagingFromRecentAPI: false, items: fallback)
              } catch {
                AppLog.library.warning(
                  "LocalStore replacePodcastEpisodes failed: \(error.localizedDescription, privacy: .public)")
              }
            }
            guard isCurrent() else { return }
            lastPodcastCatalogServerSyncAt = Date()
            if reset { await reloadPodcastShowsCatalog() }
            return
          }
        }

        if reset {
          podcastEpisodes = unplayedEpisodesForNewFeed(ABSPodcastEpisodeListItem.dedupeRows(rows))
        } else if !rows.isEmpty {
          podcastEpisodes = unplayedEpisodesForNewFeed(ABSPodcastEpisodeListItem.dedupeRows(podcastEpisodes + rows))
        }
        if rows.count >= 40 {
          podcastLibraryTotal = max(res.total, podcastEpisodes.count + 1)
        } else {
          podcastLibraryTotal = podcastEpisodes.count
        }
        podcastLibraryPage = res.page + 1
        if let store {
          let snapshot = podcastEpisodes
          let total = podcastLibraryTotal
          do { try await store.replacePodcastEpisodes(
            libraryId: lib.id, total: total, pagingFromRecentAPI: true, items: snapshot)
          } catch {
            AppLog.library.warning(
              "LocalStore replacePodcastEpisodes failed: \(error.localizedDescription, privacy: .public)")
          }
        }
        guard isCurrent() else { return }
        if reset {
          lastPodcastCatalogServerSyncAt = Date()
        }
        // Ganze Seite lokal schon gespielt → Liste leer, ohne Zeile, die „mehr laden“ auslöst:
        // direkt die nächste Seite holen (begrenzt, falls sehr viel gehört wurde).
        if podcastEpisodes.isEmpty, rows.count >= 40, res.page < 5 {
          await reloadPodcastLibrary(reset: false)
        }
      }
    } catch {
      guard isCurrent() else { return }
      publishErrorUnlessBenignCancellation(error)
    }
    // Die Folgeseiten-Rekursion oben erhöht den Serial — hier nur Account und Bibliothek prüfen.
    guard accountSessionEpoch == epoch, podcastCatalogLibrary?.id == expectedLibraryId else { return }
    if reset {
      await reloadPodcastShowsCatalog()
    }
  }

  /// Wenn `/recent-episodes` leer ist (z. B. alle Folgen fertig oder keine unbearbeiteten): Folgen aus expandierten Podcast-Items.
  private func loadPodcastEpisodesFallback(client: ABSAPIClient, libraryId: String) async -> [ABSPodcastEpisodeListItem] {
    do {
      let ascending = podcastCatalogSortField == .random ? true : !podcastCatalogSortDescending
      let sortKey = podcastCatalogSortField.apiSortParameter
      let (page, _) = try await client.libraryItems(
        libraryId: libraryId,
        page: 0,
        limit: 15,
        sort: sortKey,
        ascending: ascending,
        minified: true,
        filter: nil
      )
      let shows = page.results.filter(\.isListablePodcastLibraryItem)
      var collected: [ABSPodcastEpisodeListItem] = []
      collected.reserveCapacity(160)
      for show in shows {
        guard let full = try? await client.item(id: show.id, expanded: true) else { continue }
        guard let eps = full.media.podcastEpisodes, !eps.isEmpty else { continue }
        for dto in eps {
          if let row = ABSPodcastEpisodeListItem.fromDTO(
            dto, fallbackShow: full, libraryId: libraryId, forceLibraryItemId: full.id)
          {
            collected.append(row)
          }
        }
      }
      collected.sort {
        let pa = $0.publishedAt ?? 0
        let pb = $1.publishedAt ?? 0
        if pa != pb { return pa > pb }
        return $0.episodeTitle.localizedCaseInsensitiveCompare($1.episodeTitle) == .orderedDescending
      }
      let deduped = ABSPodcastEpisodeListItem.dedupeRows(collected)
      return Array(deduped.prefix(80))
    } catch {
      return []
    }
  }

  /// Folgenliste auf dem Podcast-Tab (recent „New“ oder eine Sendung), inkl. abgeschlossener Folgen.
  /// Abgeschlossene Zeilen: gleiche Kennzeichnung wie bei Büchern (`checkmark.circle.fill` in `PodcastEpisodeRowCard`).
  var podcastEpisodesForPodcastsTab: [ABSPodcastEpisodeListItem] {
    podcastEpisodesForPodcastsTab(showId: podcastSelectedShowId)
  }

  /// Folgen für Podcast-Tab: `showId` nil = „New“, sonst Sendung (eigene Pane / Cache).
  func podcastEpisodesForPodcastsTab(showId: String?) -> [ABSPodcastEpisodeListItem] {
    if offlineHomeUIActive {
      // Offline nur, was tatsächlich lokal liegt — nicht der volle (evtl. veraltete) Server-Cache.
      let sid = showId?.trimmingCharacters(in: .whitespacesAndNewlines)
      let showFilter = sid?.isEmpty == true ? nil : sid
      let downloaded = ABSPodcastEpisodeListItem.dedupeRows(podcastEpisodesFromLocalDownloadManifests(showId: showFilter))
      return showFilter == nil ? Self.sortPodcastEpisodesNewestFirst(downloaded) : sortPodcastShowEpisodes(downloaded)
    }
    let offlineList = !isNetworkReachable
    var pool: [ABSPodcastEpisodeListItem]
    if let sid = showId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
      if podcastSelectedShowId == sid, !podcastFilteredEpisodes.isEmpty {
        pool = podcastFilteredEpisodes
      } else if let cached = podcastFilteredEpisodesByShowId[sid] {
        pool = cached
      } else {
        pool = podcastEpisodes.filter { $0.libraryItemId == sid }
      }
      if offlineList, pool.isEmpty {
        pool = podcastEpisodes.filter { $0.libraryItemId == sid }
      }
      if offlineList {
        pool += podcastEpisodesFromLocalDownloadManifests(showId: sid)
      }
      return sortPodcastShowEpisodes(ABSPodcastEpisodeListItem.dedupeRows(pool))
    } else {
      pool = podcastEpisodes
      if offlineList {
        pool += podcastEpisodesFromLocalDownloadManifests(showId: nil)
      }
    }
    return Self.sortPodcastEpisodesNewestFirst(ABSPodcastEpisodeListItem.dedupeRows(pool))
  }

  /// Server-Admin: Sendung abonnieren, RSS-Feed, Show-Einstellungen auf dem Server.
  var podcastCanManageShowsOnServer: Bool { isServerAdmin || isServerRoot }

  /// Anzahl lokaler Folgen-Downloads für eine Sendung (`progressLookupKey` → Storage-ID).
  func podcastOfflineDownloadCount(forShowId showId: String) -> Int {
    // Speicher-IDs von Folgen: `<libraryItemId>-<episodeId>` (siehe `podcastEpisodeOfflineStorageId`).
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "_")
    guard !sid.isEmpty else { return 0 }
    let prefix = "\(sid)-"
    return downloadedItemIds.filter { $0.hasPrefix(prefix) }.count
  }

  func podcastLibraryEpisodeCountLabel(for show: ABSBook) -> String {
    let n = show.media.numTracks ?? 0
    if n == 1 { return String(localized: "1 episode") }
    if n > 1 { return String(localized: "\(n) episodes") }
    return String(localized: "0 episodes")
  }

  func podcastDownloadedEpisodes(forShowId showId: String) -> [ABSPodcastEpisodeListItem] {
    guard podcastSelectedShowId == showId else { return [] }
    return podcastFilteredEpisodes.filter {
      downloadedItemIds.contains(podcastEpisodeOfflineStorageId($0))
    }
  }

  func podcastFeedEpisodes(forShowId showId: String) -> [ABSPodcastEpisodeListItem] {
    guard podcastSelectedShowId == showId else { return [] }
    return podcastFilteredEpisodes
  }

  /// Gecachte RSS-Folgen für eine Sendung (leer = noch nicht geladen).
  func podcastRssFeedCachedDrafts(forShowId showId: String) -> [ABSPodcastRssFeedEpisodeDraft] {
    podcastRssFeedCacheByShowId[showId] ?? []
  }

  /// Admin-Show-Detail: Bibliotheks-Folgen + RSS + Settings (ohne Podcast-Tab-„New“-Reload).
  func preloadPodcastShowAdminContext(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }
    applyPodcastShowFilterSelection(sid)
    podcastRssDraftDownloadCompletedIds = podcastRssDraftCompletedIdsByShowId[sid] ?? []
    async let episodes: Void = loadPodcastEpisodesForShowLibraryItem(sid)
    async let settings: Void = loadPodcastAutoDownloadSettings(showId: sid)
    async let feed: Void = loadPodcastRssFeedIntoEpisodeList(
      podcastLibraryItemId: sid, forceReload: false, applyToTabPreview: false)
    _ = await (episodes, settings, feed)
  }

  /// Bibliotheks-Folge zu einem RSS-Entwurf (Titel + Veröffentlichungsdatum).
  func libraryEpisodeMatchingPodcastRssDraft(
    _ draft: ABSPodcastRssFeedEpisodeDraft,
    showId: String
  ) -> ABSPodcastEpisodeListItem? {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, podcastSelectedShowId == sid else { return nil }
    return podcastFilteredEpisodes.first { draft.matchesLibraryEpisode($0) }
  }

  /// RSS-Tab: nur laden wenn Cache leer (oder `forceReload`).
  func ensurePodcastRssFeedLoaded(
    forShowId showId: String,
    forceReload: Bool = false,
    applyToTabPreview: Bool = true
  ) async {
    guard podcastCanManageShowsOnServer, !showId.isEmpty else { return }
    if applyToTabPreview {
      applyActivePodcastRssFeedPreview(showId: showId)
    }
    if !forceReload, podcastRssFeedUnavailableByShowId[showId] != nil { return }
    if !forceReload, !podcastRssFeedCachedDrafts(forShowId: showId).isEmpty { return }
    await loadPodcastRssFeedIntoEpisodeList(
      podcastLibraryItemId: showId, forceReload: forceReload, applyToTabPreview: applyToTabPreview)
  }

  func activatePodcastRssFeedTab(forShowId showId: String) async {
    await ensurePodcastRssFeedLoaded(forShowId: showId, forceReload: false)
  }

  /// Nur aktive Podcast-Tab-Vorschau zurücksetzen — Cache bleibt erhalten.
  func deactivatePodcastRssFeedTab(forShowId showId: String) {
    guard podcastRssFeedPreviewForShowId == showId else { return }
    clearActivePodcastRssFeedPreview()
  }

  /// Nach Sortieränderung: Leiste **sofort** lokal umsortieren (wirkt auch offline/aus dem Cache),
  /// danach entprellt vom Server nachladen. Der „New“-Feed hängt nicht an dieser Sortierung.
  func schedulePodcastCatalogSortReload() {
    podcastShows = sortedPodcastShows(podcastShows)
    podcastCatalogSortReloadTask?.cancel()
    podcastCatalogSortReloadTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled else { return }
      await applyPodcastCatalogSortReload()
    }
  }

  private func applyPodcastCatalogSortReload() async {
    await reloadPodcastShowsCatalog()
  }

  /// Sendungs-Leiste nach der gewählten Podcast-Sortierung (`PodcastShowSorting`, wie Android).
  func sortedPodcastShows(_ shows: [ABSBook]) -> [ABSBook] {
    PodcastShowSorting.sorted(
      shows,
      by: podcastCatalogSortField,
      descending: podcastCatalogSortDescending,
      ignoreTitlePrefix: serverSettings?.sortingIgnorePrefix ?? false
    )
  }

  func reloadPodcastShowsCatalog() async {
    guard let lib = podcastCatalogLibrary else { return }
    podcastShowsReloadSerial &+= 1
    let reloadSerial = podcastShowsReloadSerial
    let epoch = accountSessionEpoch
    let ascending = podcastCatalogSortField == .random ? true : !podcastCatalogSortDescending
    let sortKey = podcastCatalogSortField.apiSortParameter

    if offlineHomeUIActive {
      applyOfflinePodcastShows(libraryId: lib.id)
      return
    }

    if !isNetworkReachable {
      // Cache unabhängig vom Sortierschlüssel, unter dem er gespeichert wurde — sortiert wird lokal.
      if let context = currentLocalLibraryMainContext(),
        let rows = LocalLibraryQueries.podcastShows(context: context, libraryId: lib.id)
      {
        podcastShows = sortedPodcastShows(rows)
      }
      return
    }

    guard let c = client else { return }
    podcastShowsLoading = true
    defer { podcastShowsLoading = false }
    do {
      let (page, _) = try await c.libraryItems(
        libraryId: lib.id,
        page: 0,
        limit: 120,
        sort: sortKey,
        ascending: ascending,
        minified: true,
        filter: nil
      )
      // Veraltete Antwort (neuere Sortierung, anderer Account/Bibliothek) verwerfen.
      guard podcastShowsReloadSerial == reloadSerial, accountSessionEpoch == epoch,
        podcastCatalogLibrary?.id == lib.id
      else { return }
      let rows = page.results.filter(\.isListablePodcastLibraryItem)
      if let store = currentLocalLibraryStore() {
        do { try await store.replacePodcastShows(libraryId: lib.id, sortField: sortKey, ascending: ascending, items: rows) } catch {
          AppLog.library.warning("LocalStore replacePodcastShows failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      guard podcastShowsReloadSerial == reloadSerial, accountSessionEpoch == epoch else { return }
      podcastShows = sortedPodcastShows(rows)
    } catch {
      AppLog.library.warning(
        "Podcast shows refresh failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Offline: Show-Leiste auf Sendungen mit mindestens einer heruntergeladenen Folge einschränken.
  private func applyOfflinePodcastShows(libraryId: String) {
    var allShows = podcastShows
    if let context = currentLocalLibraryMainContext(),
      let rows = LocalLibraryQueries.podcastShows(context: context, libraryId: libraryId)
    {
      allShows = rows
    }
    podcastShows = sortedPodcastShows(allShows.filter { podcastOfflineDownloadCount(forShowId: $0.id) > 0 })
  }

  /// Sofort UI (Leiste + Filter); Netzwerk danach (Cache zuerst, Refresh im Hintergrund wenn möglich).
  func selectPodcastShowFilter(_ showId: String?) async {
    applyPodcastShowFilterSelection(showId)
    guard let showId else {
      if podcastEpisodes.isEmpty, let lib = podcastCatalogLibrary {
        applyPodcastListFromLocalStore(libraryId: lib.id)
      }
      if podcastEpisodes.isEmpty {
        await reloadPodcastLibrary(reset: true)
      }
      return
    }
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    if let cached = podcastFilteredEpisodesByShowId[sid], !cached.isEmpty {
      Task { await loadPodcastEpisodesForShowLibraryItem(showId) }
      return
    }
    await loadPodcastEpisodesForShowLibraryItem(showId)
  }

  @MainActor
  func applyPodcastShowFilterSelection(_ showId: String?) {
    let newKey = showId ?? ""
    let previewKey = podcastRssFeedPreviewForShowId ?? ""
    if newKey != previewKey {
      clearActivePodcastRssFeedPreview()
      if showId == nil {
        clearPodcastAutoDownloadSettingsDraft()
      }
    }
    podcastSelectedShowId = showId
    if let sid = showId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
      podcastCatalogStripSectionId = sid
    } else {
      podcastCatalogStripSectionId = PodcastCatalogStripSection.newEpisodes
    }
    if let sid = showId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty,
      let cached = podcastFilteredEpisodesByShowId[sid]
    {
      podcastFilteredEpisodes = cached
    } else {
      podcastFilteredEpisodes = []
    }
  }

  /// Gewählte Sendung (getrimmt) mit `sid` vergleichen — einheitlich für alle Guards.
  private func isSelectedPodcastShow(_ sid: String) -> Bool {
    podcastSelectedShowId?.trimmingCharacters(in: .whitespacesAndNewlines) == sid
  }

  func loadPodcastEpisodesForShowLibraryItem(_ showId: String) async {
    guard let lib = podcastCatalogLibrary else {
      podcastFilteredEpisodes = []
      return
    }
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else {
      podcastFilteredEpisodes = []
      return
    }
    if !mayUseServerNetwork || !isNetworkReachable {
      guard isSelectedPodcastShow(sid) else { return }
      var pool = podcastEpisodes.filter { $0.libraryItemId == sid }
      pool += podcastEpisodesFromLocalDownloadManifests(showId: sid)
      let sorted = Self.sortPodcastEpisodesNewestFirst(ABSPodcastEpisodeListItem.dedupeRows(pool))
      podcastFilteredEpisodesByShowId[sid] = sorted
      podcastFilteredEpisodes = sorted
      return
    }
    guard let c = client else {
      podcastFilteredEpisodes = []
      return
    }
    // Cache-first: Folgenliste sofort aus dem lokal persistierten Show-Detail aufbauen
    // (LocalBook.detailBlob) — der Server-Abruf unten ersetzt sie dann nur noch still.
    if podcastFilteredEpisodesByShowId[sid]?.isEmpty != false,
      let seeded = podcastShowEpisodesFromLocalStore(showId: sid, libraryId: lib.id),
      !seeded.isEmpty
    {
      podcastFilteredEpisodesByShowId[sid] = seeded
      if isSelectedPodcastShow(sid) {
        podcastFilteredEpisodes = seeded
      }
    }
    podcastShowEpisodesLoadSerial &+= 1
    let serial = podcastShowEpisodesLoadSerial
    isLoadingPodcastShowEpisodes = true
    defer {
      if serial == podcastShowEpisodesLoadSerial {
        isLoadingPodcastShowEpisodes = false
      }
    }
    do {
      var full = try await c.item(id: sid, expanded: true)
      guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
      if (full.media.podcastEpisodes ?? []).isEmpty {
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
        full = try await c.item(id: sid, expanded: true)
        guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
      }
      guard let eps = full.media.podcastEpisodes, !eps.isEmpty else {
        guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
        podcastFilteredEpisodesByShowId[sid] = []
        podcastFilteredEpisodes = []
        return
      }
      let rows: [ABSPodcastEpisodeListItem] = eps.compactMap {
        ABSPodcastEpisodeListItem.fromDTO(
          $0, fallbackShow: full, libraryId: lib.id, forceLibraryItemId: full.id)
      }
      guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
      let sorted = Self.sortPodcastEpisodesNewestFirst(ABSPodcastEpisodeListItem.dedupeRows(rows))
      podcastFilteredEpisodesByShowId[sid] = sorted
      podcastFilteredEpisodes = sorted
      // Expandiertes Show-Detail in die lokale DB — nächster Aufruf (auch nach App-Neustart)
      // baut die Folgenliste sofort daraus auf, bevor der Server antwortet.
      persistBookDetail(full)
    } catch {
      guard serial == podcastShowEpisodesLoadSerial, isSelectedPodcastShow(sid) else { return }
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Folgenliste einer Sendung aus dem persistierten Show-Detail (`LocalBook.detailBlob`) —
  /// gleiche Aufbereitung wie der Online-Pfad (`fromDTO` + dedupe + newest-first).
  private func podcastShowEpisodesFromLocalStore(
    showId: String, libraryId: String
  ) -> [ABSPodcastEpisodeListItem]? {
    guard let show = cachedBookDetail(id: showId),
      let eps = show.media.podcastEpisodes, !eps.isEmpty
    else { return nil }
    let rows: [ABSPodcastEpisodeListItem] = eps.compactMap {
      ABSPodcastEpisodeListItem.fromDTO(
        $0, fallbackShow: show, libraryId: libraryId, forceLibraryItemId: show.id)
    }
    guard !rows.isEmpty else { return nil }
    return Self.sortPodcastEpisodesNewestFirst(ABSPodcastEpisodeListItem.dedupeRows(rows))
  }

  /// Normalisiert `nil`/leere Bibliotheks-IDs auf `nil` — Manifest-Stubs liefern `String?`, das
  /// persistente `LocalPodcastEpisode` ein non-optionales `String`; ohne Angleichung behandeln
  /// Filter „unbekannt“ (`nil`) und „leer“ (`""`) je nach Quelle unterschiedlich.
  private static func normalizedLibraryId(_ raw: String?) -> String? {
    let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Offline: Folgen aus `download.json` (ohne Server-Metadaten), für Podcast-Tab und Sendungsfilter.
  private func podcastEpisodesFromLocalDownloadManifests(showId: String?) -> [ABSPodcastEpisodeListItem] {
    let filterShow = showId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let libId = Self.normalizedLibraryId(selectedPodcastLibrary?.id)
    var out: [ABSPodcastEpisodeListItem] = []
    out.reserveCapacity(downloadedItemIds.count)
    for storageId in downloadedItemIds {
      guard let row = podcastEpisodeForDownloadedStorageId(storageId) else { continue }
      if !filterShow.isEmpty, row.libraryItemId != filterShow { continue }
      if let libId, let rowLib = Self.normalizedLibraryId(row.libraryId), rowLib != libId {
        continue
      }
      out.append(row)
    }
    return out
  }

  private static func podcastEpisodeListItem(
    from manifest: ABSDownloadManifest,
    libraryId: String?
  ) -> ABSPodcastEpisodeListItem? {
    let eid = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !eid.isEmpty else { return nil }
    let lid = manifest.libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { return nil }
    let titleRaw = manifest.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let episodeTitle = titleRaw.isEmpty ? String(localized: "Episode") : titleRaw
    let authorRaw = manifest.displayAuthor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let showTitle: String
    let authorLine: String
    if authorRaw.isEmpty || authorRaw == "—" {
      showTitle = "—"
      authorLine = "—"
    } else {
      showTitle = authorRaw
      authorLine = authorRaw
    }
    let libRaw = (libraryId ?? manifest.libraryId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let lib: String? = libRaw.isEmpty ? nil : libRaw
    let dur = manifest.totalDuration ?? 0
    return ABSPodcastEpisodeListItem(
      libraryItemId: lid,
      libraryId: lib,
      episodeId: eid,
      episodeTitle: episodeTitle,
      showTitle: showTitle,
      authorLine: authorLine,
      duration: dur,
      publishedAt: nil
    )
  }

  /// Folgen einer Sendung nach der im Podcasts-Tab gewählten Sortierung; Gleichstand → Datum, dann Titel.
  func sortPodcastShowEpisodes(_ rows: [ABSPodcastEpisodeListItem]) -> [ABSPodcastEpisodeListItem] {
    let descending = podcastEpisodeSortDescending
    switch podcastEpisodeSortField {
    case .publishedAt:
      let newestFirst = Self.sortPodcastEpisodesNewestFirst(rows)
      return descending ? newestFirst : Array(newestFirst.reversed())
    case .title:
      return rows.sorted {
        let order = $0.episodeTitle.localizedStandardCompare($1.episodeTitle)
        if order != .orderedSame { return descending ? order == .orderedDescending : order == .orderedAscending }
        return ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0)
      }
    case .duration:
      return rows.sorted {
        if $0.duration != $1.duration { return descending ? $0.duration > $1.duration : $0.duration < $1.duration }
        return ($0.publishedAt ?? 0) > ($1.publishedAt ?? 0)
      }
    }
  }

  private static func sortPodcastEpisodesNewestFirst(_ rows: [ABSPodcastEpisodeListItem]) -> [ABSPodcastEpisodeListItem] {
    rows.sorted {
      let pa = $0.publishedAt ?? 0
      let pb = $1.publishedAt ?? 0
      if pa != pb { return pa > pb }
      return $0.episodeTitle.localizedCaseInsensitiveCompare($1.episodeTitle) == .orderedDescending
    }
  }

  private func shouldPrefetchNextCatalogPage<Item>(
    currentItemId: String?,
    in items: [Item],
    id: (Item) -> String
  ) -> Bool {
    guard let currentItemId, !items.isEmpty else { return false }
    guard let idx = items.firstIndex(where: { id($0) == currentItemId }) else { return false }
    let threshold = max(0, items.count - Self.catalogPrefetchItemsFromEnd)
    return idx >= threshold
  }

  func loadMoreIfNeeded(currentItemId: String?) async {
    guard mainTab == .library,
      booksBrowseSection == .books, libraryCatalogQuickFilter != .downloaded,
      !offlineHomeUIActive
    else {
      return
    }
    // Läuft bereits ein Katalog-Fetch (Reset ODER Pagination), nicht erneut anstoßen: Beim
    // schnellen Scrollen feuert `.task(id: book.id)` für mehrere Zeilen nahe dem Ende quasi
    // gleichzeitig — ohne diesen Guard fragen mehrere Aufrufe dieselbe `libraryPage` an, bevor
    // der erste Fetch sie fortschreibt (Server-Seite wird dann mehrfach nachgeladen, spätere
    // Seiten werden dabei übersprungen — „scrollt nicht bis zum Ende, wiederholt eine Seite").
    // Der Check hier läuft synchron vor dem `await` unten, also ohne Suspension-Punkt dazwischen
    // — keine zwei Tasks können sich die Prüfung teilen.
    guard !isLoadingLibrary else { return }
    // Schwelle an der angezeigten Liste messen — ausgeblendete reine eBooks zählen nicht.
    guard books.count < libraryTotal,
      shouldPrefetchNextCatalogPage(currentItemId: currentItemId, in: booksForDisplay(), id: \.id)
    else { return }
    await reloadLibrary(reset: false)
  }

  /// Listenende des Audiobooks-Katalogs sichtbar: nächste Server-Seite laden. Fängt Seiten ab, die nur
  /// aus reinen eBooks bestehen — dort erscheint keine neue Karte, deren `.task` weiterblättern könnte.
  func loadMoreAtCatalogEndIfNeeded() async {
    guard mainTab == .library,
      booksBrowseSection == .books, libraryCatalogQuickFilter != .downloaded,
      !offlineHomeUIActive, isNetworkReachable
    else { return }
    guard !isLoadingLibrary, !books.isEmpty, books.count < libraryTotal else { return }
    await reloadLibrary(reset: false)
  }

  /// Cover für die nächsten paar noch nicht sichtbaren Bücher im Hintergrund vorladen (Memory/Disk/Netzwerk,
  /// kein UI-Update) — vermeidet Cover-Pop-in beim Weiterscrollen, analog zum Server-Pagination-Prefetch oben.
  private static let coverPrefetchLookahead = 6
  private var coverPrefetchInFlightKeys: Set<String> = []

  /// Home-Regal-Cover vorwärmen (Start-/Dashboard-Pfad): Memory/Disk-Hits in den Memory-Cache
  /// promoten, begrenzt viele Misses nachladen. Direkt nach dem Regal-Setzen gerufen — Home rendert
  /// dann ohne Placeholder-Flash, statt auf die per-View `.task`-Loads zu warten.
  private static let homeCoverPrefetchLimit = 24
  func prefetchHomeShelfCovers() {
    guard !offlineHomeUIActive else { return }
    let account = coverImageCacheAccountDirectory()
    let authToken = token
    var seen = Set<String>()
    var targets: [(key: String, url: URL)] = []
    targets.reserveCapacity(Self.homeCoverPrefetchLimit)
    for book in startShelves.flatMap({ $0.books }) where !seen.contains(book.id) {
      guard targets.count < Self.homeCoverPrefetchLimit else { break }
      seen.insert(book.id)
      guard let url = coverURL(for: book.id) else { continue }
      let key = CoverImageCache.cacheKey(
        scopeId: book.id, revision: coverImageCacheRevision(forItemUpdatedAt: book.updatedAt))
      if CoverImageCache.memoryImage(itemId: key) != nil { continue }
      guard !coverPrefetchInFlightKeys.contains(key) else { continue }
      targets.append((key, url))
    }
    guard !targets.isEmpty else { return }
    for target in targets {
      coverPrefetchInFlightKeys.insert(target.key)
      Task { @MainActor [weak self] in
        // Laden über `CoverImageLoader`: teilt sich Disk-/Netzwerk-Vorgang und Decode mit den
        // Views, statt parallel dasselbe Cover ein zweites Mal zu holen.
        _ = await CoverImageLoader.shared.image(
          key: target.key, account: account, url: target.url, token: authToken)
        self?.coverPrefetchInFlightKeys.remove(target.key)
      }
    }
  }

  func prefetchUpcomingBookCovers(currentItemId: String?) {
    guard let currentItemId, let idx = books.firstIndex(where: { $0.id == currentItemId }) else { return }
    let upperBound = min(books.count, idx + 1 + Self.coverPrefetchLookahead)
    guard idx + 1 < upperBound else { return }
    let account = coverImageCacheAccountDirectory()
    let authToken = token
    for book in books[(idx + 1)..<upperBound] {
      guard let url = coverURL(for: book.id) else { continue }
      let key = CoverImageCache.cacheKey(
        scopeId: book.id, revision: coverImageCacheRevision(forItemUpdatedAt: book.updatedAt))
      guard CoverImageCache.memoryImage(itemId: key) == nil, !coverPrefetchInFlightKeys.contains(key) else {
        continue
      }
      coverPrefetchInFlightKeys.insert(key)
      Task { @MainActor [weak self] in
        _ = await CoverImageLoader.shared.image(
          key: key, account: account, url: url, token: authToken)
        self?.coverPrefetchInFlightKeys.remove(key)
      }
    }
  }

  func loadMorePodcastsIfNeeded(currentItemId: String?) async {
    guard mainTab == .podcasts, !offlineHomeUIActive else { return }
    guard podcastSelectedShowId == nil else { return }
    guard podcastEpisodesPagingFromRecentAPI else { return }
    // Gleicher Race wie bei `loadMoreIfNeeded` (Bücher): synchroner Guard, bevor mehrere
    // gleichzeitig feuernde `.task(id:)` dieselbe `podcastLibraryPage` mehrfach anfragen.
    guard !isLoadingPodcasts else { return }
    guard
      shouldPrefetchNextCatalogPage(currentItemId: currentItemId, in: podcastEpisodes, id: \.id),
      podcastEpisodes.count < podcastLibraryTotal
    else { return }
    await reloadPodcastLibrary(reset: false)
  }

  /// Pull-to-Refresh: Library-Katalog (Server-Fortschritt + erste Seite neu).
  func refreshBooksCatalog() async {
    await performPullToRefresh { [self] in
      refreshDownloadedShelfFromManifests()
      await refreshProgressFromServer()
      await reloadLibrary(reset: true)
      await refreshBooksBrowseSectionLists()
    }
  }

  /// Pull-to-Refresh: Start-Tab (Regale / Stats / Offline-Reconnect).
  func refreshStartTabPullToRefresh() async {
    if ABSStartShelfLocalization.isHomeBrowseStatsCategory(homeBrowseCategory) {
      await performPullToRefresh { [self] in
        await loadListeningStats()
      }
      return
    }
    await performPullToRefresh { [self] in
      await refreshProgressFromServer()
      await loadStartDashboard(skipAuthorizeRefresh: true, force: true, forPullToRefresh: true)
    }
  }

  /// Pull-to-Refresh: Entity-Detail (Autor/Serie/…).
  func refreshEntityDetail(for nav: BooksEntityDetailNav) async {
    await performPullToRefresh { [self] in
      await reloadEntityDetail(for: nav, reset: true)
    }
  }

  private func resetBooksBrowseLists() {
    browseAuthors = []
    browseNarrators = []
    browseSeries = []
    browseCollections = []
    browseGenres = []
    browseGenresFetched = []
    browseTags = []
    browseTagsFetched = []
    browseTagsLoading = false
    browseCollectionBooksById = [:]
    browseNarratorCoverItemIdByNarratorName = [:]
    browseNarratorsFetched = []
    browseCollectionsFetched = []
    browseAuthorsLoading = false
    browseNarratorsLoading = false
    browseSeriesLoading = false
    browseCollectionsLoading = false
    browseGenresLoading = false
    browseAuthorsNextPage = 0
    browseAuthorsTotal = 0
    browseSeriesNextPage = 0
    browseSeriesTotal = 0
    browseCollectionsTotal = 0
    browseEbooks = []
    browseEbooksSupplementary = []
    ebookCatalogQuickFilter = nil
    browseEbooksLoading = false
    browseEbooksTotal = 0
    browseEbooksNextPage = 0
    browseEbooksSessionFetchDone = false
    browseEbooksLibraryId = nil
  }

  // MARK: - Offline: Browse-Listen aus Downloads ableiten

  /// Genres/Tags/Autoren/Narratoren stehen nicht mit Buch-IDs in SwiftData (`LocalGenreStat` etc. sind reine
  /// Server-Statistiken) — offline direkt aus den Metadaten der heruntergeladenen Titel aggregieren.
  private func applyOfflineBrowseGenres() {
    var counts: [String: Int] = [:]
    for book in downloadedAudiobooksWithFullMetadata() {
      for genre in book.media.metadata.genres ?? [] {
        let name = genre.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { continue }
        counts[name, default: 0] += 1
      }
    }
    browseGenresFetched = counts.map { BooksBrowseGenreListItem(name: $0.key, numBooks: $0.value) }
    browseGenres = sortedBrowseGenres(browseGenresFetched)
  }

  private func applyOfflineBrowseTags() {
    var counts: [String: Int] = [:]
    for book in downloadedAudiobooksWithFullMetadata() {
      for tag in book.media.tags ?? [] {
        let name = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { continue }
        counts[name, default: 0] += 1
      }
    }
    browseTagsFetched = counts.map { BooksBrowseTagListItem(name: $0.key, numBooks: $0.value) }
    browseTags = sortedBrowseTags(browseTagsFetched)
  }

  private func applyOfflineBrowseAuthors() {
    var byKey: [String: (name: String, count: Int)] = [:]
    for book in downloadedAudiobooksWithFullMetadata() {
      for author in book.media.metadata.authors ?? [] {
        let name = author.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { continue }
        let id = author.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = id.isEmpty ? "name:\(name.lowercased())" : id
        var entry = byKey[key] ?? (name, 0)
        entry.count += 1
        byKey[key] = entry
      }
    }
    let items = byKey.map { key, value in
      ABSLibraryAuthorListItem(id: key, name: value.name, numBooks: value.count, imagePath: nil)
    }
    browseAuthors = items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    browseAuthorsTotal = browseAuthors.count
  }

  private func applyOfflineBrowseNarrators() {
    var counts: [String: Int] = [:]
    for book in downloadedAudiobooksWithFullMetadata() {
      for narrator in book.media.metadata.narrators ?? [] {
        let name = narrator.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { continue }
        counts[name, default: 0] += 1
      }
    }
    browseNarratorsFetched = counts.map { ABSLibraryNarratorListItem(id: $0.key, name: $0.key, numBooks: $0.value) }
    browseNarrators = sortedBrowseNarrators(browseNarratorsFetched)
    browseNarratorCoverItemIdByNarratorName = [:]
  }

  /// Serien/Collections liegen mit `bookIds` in SwiftData vor (`LocalSeries`/`LocalCollection`) — offline
  /// den vollen lokalen Cache laden und auf Downloads einschränken statt neu zu aggregieren.
  private func applyOfflineBrowseSeries() {
    _ = restoreBrowseSeriesFromLocalStore()
    browseSeries = browseSeries.compactMap { series -> ABSLibrarySeriesListItem? in
      let books = (series.books ?? []).filter { downloadedItemIds.contains($0.id) }
      guard !books.isEmpty else { return nil }
      return ABSLibrarySeriesListItem(id: series.id, name: series.name, books: books)
    }
    browseSeriesTotal = browseSeries.count
    browseSeriesNextPage = 1
  }

  private func applyOfflineBrowseCollections() {
    _ = restoreBrowseCollectionsFromLocalStore()
    var filteredDict: [String: [ABSBook]] = [:]
    browseCollectionsFetched = browseCollectionsFetched.compactMap { item -> ABSLibraryCollectionListItem? in
      let books = (item.books ?? []).filter { downloadedItemIds.contains($0.id) }
      guard !books.isEmpty else { return nil }
      filteredDict[item.id] = books
      return ABSLibraryCollectionListItem(
        id: item.id, name: item.name, description: item.description, books: books,
        createdAt: item.createdAt, lastUpdate: item.lastUpdate)
    }
    browseCollections = sortedBrowseCollections(browseCollectionsFetched)
    browseCollectionsTotal = browseCollections.count
    browseCollectionBooksById = filteredDict
  }

  private func rememberEbookFormatsFromCatalog(_ books: [ABSBook]) {
    EbookLocalStore.syncKnownFormatsFromDisk(account: cacheAccountURL())
    for book in books {
      for fmt in book.attachedEbookFormats {
        EbookLocalStore.rememberKnownFormat(fmt, libraryItemId: book.id)
      }
    }
  }

  func booksInBrowseCollection(id: String) -> [ABSBook] {
    browseCollectionBooksById[id] ?? []
  }

  func selectBooksBrowseSection(_ section: BooksBrowseSection) {
    if section == .search {
      // Suche ist jetzt ein eigener Tab — dorthin navigieren statt Strip-Sektion.
      mainTab = .search
      return
    }
    booksBrowseSection = section
    Task { await loadBooksBrowseSectionContentIfNeeded() }
  }

  func reloadBrowseAuthorsAfterSortChange() async {
    await loadBrowseAuthors(force: true)
  }

  func reloadBrowseSeriesAfterSortChange() async {
    await loadBrowseSeries(force: true)
  }

  enum BooksToolbarSortReloadKind: Hashable {
    case allCatalogs
    case browseAuthors
    case browseSeries
  }

  /// Bücher-Katalog an den Listenanfang scrollen (vor destruktivem Reload auf Seite 0).
  func requestLibraryCatalogScrollToTop() {
    libraryCatalogScrollToTopEpoch &+= 1
  }

  /// Nach Sortierwechsel im Books-Tab: kurz entkoppeln, damit das Sort-`Menu` nicht bei jedem `@Published`-Takt zuklappt.
  func scheduleBooksToolbarSortReload(_ kind: BooksToolbarSortReloadKind) {
    booksToolbarSortReloadTask?.cancel()
    booksToolbarSortReloadTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled else { return }
      // Nach dem Debounce: erst nach oben, dann Reload auf Seite 0.
      // Sofortiger Scroll-Epoch-Bump würde das Sort-`Menu` flackern/schließen.
      requestLibraryCatalogScrollToTop()
      switch kind {
      case .allCatalogs:
        prepareBrowseEbooksForSortChange()
        // Parallel: sonst stünde die geleerte eBook-Liste während des Hörbuch-Reloads ohne
        // Spinner da („No eBooks“).
        async let catalogReload: Void = reloadLibrary(reset: true)
        await loadBrowseEbooks(force: true)
        await catalogReload
      case .browseAuthors:
        await reloadBrowseAuthorsAfterSortChange()
      case .browseSeries:
        await reloadBrowseSeriesAfterSortChange()
      }
    }
  }

  func reloadBrowseCollectionsAfterSortChange() async {
    await loadBrowseCollections(force: true)
  }

  private func loadBooksBrowseSectionContentIfNeeded() async {
    switch booksBrowseSection {
    case .books, .search: break
    case .author: await loadBrowseAuthors(force: false)
    case .narrators: await loadBrowseNarrators(force: false)
    case .series: await loadBrowseSeries(force: false)
    case .collections: await loadBrowseCollections(force: false)
    case .playlists: break  // lädt `PlaylistsBrowseSection` selbst
    case .genres: await loadBrowseGenres(force: false)
    case .tags: await loadBrowseTags(force: false)
    }
  }

  private func refreshBooksBrowseSectionLists() async {
    switch booksBrowseSection {
    case .books: break
    case .search:
      await refreshBooksSearchResults()
    case .author: await loadBrowseAuthors(force: true)
    case .narrators: await loadBrowseNarrators(force: true)
    case .series: await loadBrowseSeries(force: true)
    case .collections: await loadBrowseCollections(force: true)
    case .playlists:
      if let lib = booksCatalogLibrary { await playlists.load(libraryId: lib.id, force: true) }
    case .genres: await loadBrowseGenres(force: true)
    case .tags: await loadBrowseTags(force: true)
    }
  }

  private func browseSeriesAPIDescending() -> Bool {
    browseSeriesSortField == .random ? false : browseSeriesSortDescending
  }

  /// `nil`/`false`, wenn die angefragte Sortierung von der zuletzt gecachten abweicht — wie zuvor ein
  /// Slug-Cache-Miss (nur die exakt zuletzt geladene Sort-Kombination bleibt offline nutzbar).
  @discardableResult
  private func restoreBrowseAuthorsFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    guard
      let m = LocalLibraryQueries.authors(
        context: context,
        libraryId: lib.id,
        sortField: browseAuthorsSortField.apiSortParameter,
        descending: browseAuthorsSortDescending)
    else { return false }
    browseAuthors = m.items
    browseAuthorsTotal = m.total
    browseAuthorsNextPage = m.nextPage
    return true
  }

  @discardableResult
  private func restoreBrowseSeriesFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    let descending = browseSeriesAPIDescending()
    let sort = browseSeriesSortField.apiSortParameter
    guard
      let m = LocalLibraryQueries.series(
        context: context, libraryId: lib.id, sortField: sort, descending: descending)
    else { return false }
    browseSeries = m.items
    browseSeriesTotal = m.total
    browseSeriesNextPage = m.nextPage
    return true
  }

  @discardableResult
  private func restoreBrowseCollectionsFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    guard let pair = LocalLibraryQueries.collections(context: context, libraryId: lib.id) else { return false }
    browseCollectionsFetched = pair.items
    browseCollections = sortedBrowseCollections(pair.items)
    browseCollectionsTotal = pair.total
    var dict: [String: [ABSBook]] = [:]
    dict.reserveCapacity(pair.items.count)
    for item in pair.items {
      dict[item.id] = item.books ?? []
    }
    browseCollectionBooksById = dict
    return true
  }

  @discardableResult
  private func restoreBrowseNarratorsFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    let libId = lib.id
    let rows =
      (try? context.fetch(FetchDescriptor<LocalNarrator>(predicate: #Predicate { $0.libraryId == libId }))) ?? []
    guard !rows.isEmpty else { return false }
    var coverMap: [String: String] = [:]
    for row in rows {
      if let coverItemId = row.coverItemId { coverMap[row.name] = coverItemId }
    }
    browseNarratorsFetched = rows.map { $0.toItem() }
    browseNarrators = sortedBrowseNarrators(browseNarratorsFetched)
    browseNarratorCoverItemIdByNarratorName = coverMap
    return true
  }

  private func loadBrowseAuthors(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseAuthors.isEmpty { return }
      applyOfflineBrowseAuthors()
      return
    }
    guard client != nil, booksCatalogLibrary != nil else { return }
    if browseAuthorsLoading { return }
    if !force, !browseAuthors.isEmpty { return }
    if browseAuthors.isEmpty {
      _ = restoreBrowseAuthorsFromLocalStore()
    }
    if !force, !browseAuthors.isEmpty { return }
    if !isNetworkReachable {
      _ = restoreBrowseAuthorsFromLocalStore()
      return
    }
    await loadBrowseAuthorsPage(reset: true)
  }

  private func loadBrowseAuthorsPage(reset: Bool) async {
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if !isNetworkReachable {
      _ = restoreBrowseAuthorsFromLocalStore()
      return
    }
    if browseAuthorsLoading { return }
    if reset {
      browseAuthorsNextPage = 0
      if browseAuthors.isEmpty {
        _ = restoreBrowseAuthorsFromLocalStore()
      }
      if browseAuthors.isEmpty {
        browseAuthorsTotal = 0
      }
    } else {
      guard browseAuthorsTotal > 0, browseAuthors.count < browseAuthorsTotal else { return }
    }
    let page = browseAuthorsNextPage
    browseAuthorsLoading = true
    defer { browseAuthorsLoading = false }
    do {
      let descending = browseAuthorsSortDescending
      let (items, total, _) = try await c.libraryAuthorsPage(
        libraryId: lib.id,
        page: page,
        limit: 50,
        sort: browseAuthorsSortField.apiSortParameter,
        descending: descending
      )
      guard !offlineHomeUIActive else { return }
      if let store = currentLocalLibraryStore() {
        if reset, page == 0 {
          do { try await store.replaceAuthorsFirstPage(
            libraryId: lib.id, sortField: browseAuthorsSortField.apiSortParameter, descending: descending,
            total: total, items: items)
          } catch {
            AppLog.library.warning(
              "LocalStore replaceAuthorsFirstPage failed: \(error.localizedDescription, privacy: .public)")
          }
        } else {
          do { try await store.appendAuthorsPage(libraryId: lib.id, total: total, items: items) } catch {
            AppLog.library.warning("LocalStore appendAuthorsPage failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      }
      guard !offlineHomeUIActive else { return }
      browseAuthorsTotal = total
      if items.isEmpty, !reset { return }
      if reset {
        browseAuthors = items
      } else {
        browseAuthors.append(contentsOf: items)
      }
      browseAuthorsNextPage = page + 1
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  private func loadBrowseNarrators(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseNarrators.isEmpty { return }
      applyOfflineBrowseNarrators()
      return
    }
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if browseNarratorsLoading { return }
    if !force, !browseNarrators.isEmpty { return }
    if browseNarrators.isEmpty {
      _ = restoreBrowseNarratorsFromLocalStore()
    }
    if !force, !browseNarrators.isEmpty { return }
    if !isNetworkReachable {
      _ = restoreBrowseNarratorsFromLocalStore()
      return
    }
    browseNarratorsLoading = true
    defer { browseNarratorsLoading = false }
    do {
      let (items, _) = try await c.libraryNarrators(libraryId: lib.id)
      guard !offlineHomeUIActive else { return }
      browseNarratorsFetched = items
      browseNarrators = sortedBrowseNarrators(items)
      browseNarratorCoverItemIdByNarratorName = [:]
      if let store = currentLocalLibraryStore() {
        do { try await store.replaceNarrators(libraryId: lib.id, items: items) } catch {
          AppLog.library.warning("LocalStore replaceNarrators failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      await fillBrowseNarratorCoverItemIds()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func resortBrowseNarratorsDisplay() {
    browseNarrators = sortedBrowseNarrators(browseNarratorsFetched)
  }

  func resortBrowseCollectionsDisplay() {
    browseCollections = sortedBrowseCollections(browseCollectionsFetched)
  }

  func resortBrowseGenresDisplay() {
    browseGenres = sortedBrowseGenres(browseGenresFetched)
  }

  func resortBrowseTagsDisplay() {
    browseTags = sortedBrowseTags(browseTagsFetched)
  }

  private func sortedBrowseGenres(_ rows: [BooksBrowseGenreListItem]) -> [BooksBrowseGenreListItem] {
    let desc = browseGenresSortDescending
    switch browseGenresSortField {
    case .name:
      return rows.sorted {
        desc
          ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending
          : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    case .bookCount:
      return rows.sorted {
        let a = $0.numBooks ?? 0
        let b = $1.numBooks ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    }
  }

  private func sortedBrowseTags(_ rows: [BooksBrowseTagListItem]) -> [BooksBrowseTagListItem] {
    let desc = browseTagsSortDescending
    switch browseTagsSortField {
    case .name:
      return rows.sorted {
        desc
          ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending
          : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    case .bookCount:
      return rows.sorted {
        let a = $0.numBooks ?? 0
        let b = $1.numBooks ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    }
  }

  private func sortedBrowseNarrators(_ rows: [ABSLibraryNarratorListItem]) -> [ABSLibraryNarratorListItem] {
    let desc = browseNarratorsSortDescending
    switch browseNarratorsSortField {
    case .name:
      return rows.sorted {
        desc
          ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending
          : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    case .numBooks:
      return rows.sorted {
        let a = $0.numBooks ?? 0
        let b = $1.numBooks ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    }
  }

  private func sortedBrowseCollections(_ rows: [ABSLibraryCollectionListItem]) -> [ABSLibraryCollectionListItem] {
    let desc = browseCollectionsSortDescending
    switch browseCollectionsSortField {
    case .name:
      return rows.sorted {
        desc
          ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending
          : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    case .bookCount:
      return rows.sorted {
        let a = $0.books?.count ?? 0
        let b = $1.books?.count ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    case .createdAt:
      return rows.sorted {
        let a = $0.createdAt ?? 0
        let b = $1.createdAt ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    case .lastUpdate:
      return rows.sorted {
        let a = $0.lastUpdate ?? 0
        let b = $1.lastUpdate ?? 0
        if a == b {
          return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return desc ? a > b : a < b
      }
    }
  }

  private func fillBrowseNarratorCoverItemIds() async {
    guard let c = client, let lib = booksCatalogLibrary, isNetworkReachable else { return }
    var missing = Set(browseNarrators.map(\.name))
    guard !missing.isEmpty else { return }
    var map: [String: String] = [:]
    let maxPages = 40
    for page in 0..<maxPages where !missing.isEmpty {
      let pg: ABSPage<ABSBook>
      do {
        let (p, _) = try await c.libraryItems(
          libraryId: lib.id,
          page: page,
          limit: 100,
          sort: CatalogSortField.title.apiSortParameter,
          ascending: true,
          minified: true,
          filter: nil
        )
        pg = p
      } catch {
        break
      }
      for book in pg.results {
        for n in book.media.metadata.narratorNamesForLibraryBrowseCoverMatch() where missing.contains(n) {
          map[n] = book.id
          missing.remove(n)
        }
      }
      if pg.results.count < 100 { break }
    }
    browseNarratorCoverItemIdByNarratorName = map
    if let store = currentLocalLibraryStore(), let lib = booksCatalogLibrary, !map.isEmpty {
      do { try await store.updateNarratorCoverMap(libraryId: lib.id, coverItemIdByName: map) } catch {
        AppLog.library.warning("LocalStore updateNarratorCoverMap failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func loadBrowseSeries(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseSeries.isEmpty { return }
      applyOfflineBrowseSeries()
      return
    }
    guard client != nil, booksCatalogLibrary != nil else { return }
    if browseSeriesLoading { return }
    if !force, !browseSeries.isEmpty { return }
    if browseSeries.isEmpty {
      _ = restoreBrowseSeriesFromLocalStore()
    }
    if !force, !browseSeries.isEmpty { return }
    if !isNetworkReachable {
      _ = restoreBrowseSeriesFromLocalStore()
      return
    }
    await loadBrowseSeriesPage(reset: true)
  }

  private func loadBrowseSeriesPage(reset: Bool) async {
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if !isNetworkReachable {
      _ = restoreBrowseSeriesFromLocalStore()
      return
    }
    if browseSeriesLoading { return }
    if reset {
      browseSeriesNextPage = 0
      if browseSeries.isEmpty {
        _ = restoreBrowseSeriesFromLocalStore()
      }
      if browseSeries.isEmpty {
        browseSeriesTotal = 0
      }
    } else {
      guard browseSeriesTotal > 0, browseSeries.count < browseSeriesTotal else { return }
    }
    let page = browseSeriesNextPage
    browseSeriesLoading = true
    defer { browseSeriesLoading = false }
    do {
      let descending = browseSeriesAPIDescending()
      let (items, total, _) = try await c.librarySeriesPage(
        libraryId: lib.id,
        page: page,
        limit: 40,
        sort: browseSeriesSortField.apiSortParameter,
        descending: descending
      )
      guard !offlineHomeUIActive else { return }
      if let store = currentLocalLibraryStore() {
        if reset, page == 0 {
          do { try await store.replaceSeriesFirstPage(
            libraryId: lib.id, sortField: browseSeriesSortField.apiSortParameter, descending: descending,
            total: total, items: items)
          } catch {
            AppLog.library.warning(
              "LocalStore replaceSeriesFirstPage failed: \(error.localizedDescription, privacy: .public)")
          }
        } else {
          do { try await store.appendSeriesPage(libraryId: lib.id, total: total, items: items) } catch {
            AppLog.library.warning("LocalStore appendSeriesPage failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      }
      guard !offlineHomeUIActive else { return }
      browseSeriesTotal = total
      if items.isEmpty, !reset { return }
      if reset {
        browseSeries = items
      } else {
        browseSeries.append(contentsOf: items)
      }
      browseSeriesNextPage = page + 1
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func loadBrowseCollections(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseCollections.isEmpty { return }
      applyOfflineBrowseCollections()
      return
    }
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if browseCollectionsLoading { return }
    if !force, !browseCollections.isEmpty { return }
    if browseCollections.isEmpty {
      _ = restoreBrowseCollectionsFromLocalStore()
    }
    if !force, !browseCollections.isEmpty { return }
    if !isNetworkReachable {
      _ = restoreBrowseCollectionsFromLocalStore()
      return
    }
    browseCollectionsLoading = true
    defer { browseCollectionsLoading = false }
    do {
      let (items, total, _) = try await c.libraryCollectionsAll(libraryId: lib.id, minified: true)
      guard !offlineHomeUIActive else { return }
      if let store = currentLocalLibraryStore() {
        do { try await store.replaceCollections(libraryId: lib.id, total: total, items: items) } catch {
          AppLog.library.warning("LocalStore replaceCollections failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      browseCollectionsFetched = items
      browseCollections = sortedBrowseCollections(items)
      browseCollectionsTotal = total
      var dict: [String: [ABSBook]] = [:]
      dict.reserveCapacity(items.count)
      for item in items {
        dict[item.id] = item.books ?? []
      }
      browseCollectionBooksById = dict
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Mindestens ein Genre mit Server-Zähler (`/stats`), nicht nur Namen aus altem filterdata-Cache.
  private var browseGenresHaveServerCounts: Bool {
    browseGenres.contains { $0.numBooks != nil }
  }

  private func loadBrowseGenres(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseGenres.isEmpty { return }
      applyOfflineBrowseGenres()
      return
    }
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if browseGenresLoading { return }
    if browseGenres.isEmpty {
      _ = restoreBrowseGenresFromLocalStore()
    }
    if !force, browseGenresHaveServerCounts { return }
    if !isNetworkReachable {
      _ = restoreBrowseGenresFromLocalStore()
      return
    }
    browseGenresLoading = true
    defer { browseGenresLoading = false }
    do {
      let stats = try await c.serverLibraryStats(libraryId: lib.id)
      if let store = currentLocalLibraryStore(), !stats.genresWithCount.isEmpty {
        do { try await store.replaceGenreStats(libraryId: lib.id, stats: stats.genresWithCount) } catch {
          AppLog.library.warning("LocalStore replaceGenreStats failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      applyBrowseGenresFromStats(stats.genresWithCount)
    } catch {
      if browseGenres.isEmpty {
        _ = restoreBrowseGenresFromLocalStore()
      }
      if browseGenres.isEmpty {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  @discardableResult
  private func restoreBrowseGenresFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    let libId = lib.id
    let predicate = #Predicate<LocalGenreStat> { $0.libraryId == libId }
    let cached = (try? context.fetch(FetchDescriptor(predicate: predicate)))?.map { $0.toStat() } ?? []
    if !cached.isEmpty {
      applyBrowseGenresFromStats(cached)
      return browseGenresHaveServerCounts
    }
    return false
  }

  private func applyBrowseGenresFromStats(_ rows: [ABSLibraryGenreStat]) {
    browseGenresFetched =
      rows.compactMap { row -> BooksBrowseGenreListItem? in
        let name = row.genre.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return BooksBrowseGenreListItem(
          name: name,
          numBooks: row.count > 0 ? row.count : nil
        )
      }
    browseGenres = sortedBrowseGenres(browseGenresFetched)
  }

  private var browseTagsHaveServerCounts: Bool {
    browseTags.contains { $0.numBooks != nil }
  }

  private func loadBrowseTags(force: Bool) async {
    if offlineHomeUIActive {
      if !force, !browseTags.isEmpty { return }
      applyOfflineBrowseTags()
      return
    }
    guard let c = client, let lib = booksCatalogLibrary else { return }
    if browseTagsLoading { return }
    if browseTags.isEmpty {
      _ = restoreBrowseTagsFromLocalStore()
    }
    if !force, browseTagsHaveServerCounts { return }
    if !isNetworkReachable {
      _ = restoreBrowseTagsFromLocalStore()
      return
    }
    browseTagsLoading = true
    defer { browseTagsLoading = false }
    do {
      let filterData = try await c.libraryFilterData(libraryId: lib.id)
      let names =
        (filterData.tags ?? [])
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      let unique = Array(Set(names)).sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
      }
      applyBrowseTagsFromNames(unique)
      let stats = await fetchBrowseTagBookCounts(tagNames: unique)
      if let store = currentLocalLibraryStore(), !stats.isEmpty {
        do { try await store.replaceTagStats(libraryId: lib.id, stats: stats) } catch {
          AppLog.library.warning("LocalStore replaceTagStats failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      applyBrowseTagsFromStats(stats)
    } catch {
      if browseTags.isEmpty {
        _ = restoreBrowseTagsFromLocalStore()
      }
      if browseTags.isEmpty {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  @discardableResult
  private func restoreBrowseTagsFromLocalStore() -> Bool {
    guard let context = currentLocalLibraryMainContext(), let lib = booksCatalogLibrary else { return false }
    let libId = lib.id
    let predicate = #Predicate<LocalTagStat> { $0.libraryId == libId }
    let cached = (try? context.fetch(FetchDescriptor(predicate: predicate)))?.map { $0.toStat() } ?? []
    if !cached.isEmpty {
      applyBrowseTagsFromStats(cached)
      return browseTagsHaveServerCounts
    }
    return false
  }

  private func applyBrowseTagsFromNames(_ names: [String]) {
    browseTagsFetched = names.map { BooksBrowseTagListItem(name: $0, numBooks: nil) }
    browseTags = sortedBrowseTags(browseTagsFetched)
  }

  private func applyBrowseTagsFromStats(_ rows: [ABSLibraryTagStat]) {
    browseTagsFetched =
      rows.compactMap { row -> BooksBrowseTagListItem? in
        let name = row.tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return BooksBrowseTagListItem(name: name, numBooks: row.count > 0 ? row.count : nil)
      }
    browseTags = sortedBrowseTags(browseTagsFetched)
  }

  /// Pro Tag ein `libraryItems`-Request (limit 1) für `total` — ABS liefert keine Tag-Stats wie bei Genres.
  private func fetchBrowseTagBookCounts(tagNames: [String]) async -> [ABSLibraryTagStat] {
    guard let c = client, let lib = booksCatalogLibrary else { return [] }
    let names = Array(Set(tagNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
    guard !names.isEmpty else { return [] }
    let cap = 120
    let batch = names.count > cap ? Array(names.prefix(cap)) : names
    let sortKey = catalogSortField.apiSortParameter
    let ascending = catalogSortField == .random ? true : !catalogSortDescending
    let filters = batch.map { name in
      (name, Self.catalogFilterKey(group: "tags", value: name))
    }
    var stats: [ABSLibraryTagStat] = []
    stats.reserveCapacity(batch.count)
    let rows = await fetchBrowseFacetFilterRowsBatched(
      client: c,
      libraryId: lib.id,
      entries: filters,
      sortKey: sortKey,
      ascending: ascending
    ) { name, page in
      ABSLibraryTagStat(tag: name, count: page.total)
    }
    for row in rows {
      stats.append(row.value)
    }
    return stats.sorted { $0.tag.localizedStandardCompare($1.tag) == .orderedAscending }
  }

  private struct BrowseFacetFilterFetchRow<T: Sendable>: Sendable {
    let name: String
    let value: T
  }

  /// `libraryItems`-Stichproben in kleinen Batches — entlastet den API-Actor.
  private func fetchBrowseFacetFilterRowsBatched<T>(
    client: ABSAPIClient,
    libraryId: String,
    entries: [(name: String, filter: String)],
    sortKey: String,
    ascending: Bool,
    map: @escaping @Sendable (String, ABSPage<ABSBook>) -> T?
  ) async -> [BrowseFacetFilterFetchRow<T>] {
    guard !entries.isEmpty else { return [] }
    var out: [BrowseFacetFilterFetchRow<T>] = []
    out.reserveCapacity(entries.count)
    let chunkSize = Self.browseFacetNetworkConcurrency
    var start = 0
    while start < entries.count {
      let end = min(start + chunkSize, entries.count)
      let chunk = Array(entries[start..<end])
      await withTaskGroup(of: BrowseFacetFilterFetchRow<T>?.self) { group in
        for entry in chunk {
          group.addTask {
            do {
              let (page, _) = try await client.libraryItems(
                libraryId: libraryId,
                page: 0,
                limit: 1,
                sort: sortKey,
                ascending: ascending,
                minified: true,
                filter: entry.filter
              )
              guard let value = map(entry.name, page) else { return nil }
              return BrowseFacetFilterFetchRow(name: entry.name, value: value)
            } catch {
              return nil
            }
          }
        }
        for await row in group {
          if let row { out.append(row) }
        }
      }
      start = end
    }
    return out
  }

  func loadMoreBrowseAuthorsIfNeeded(currentItemId: String?) async {
    guard booksBrowseSection == .author else { return }
    guard browseAuthorsTotal > 0 else { return }
    guard shouldPrefetchNextCatalogPage(currentItemId: currentItemId, in: browseAuthors, id: \.id) else {
      return
    }
    guard browseAuthors.count < browseAuthorsTotal else { return }
    await loadBrowseAuthorsPage(reset: false)
  }

  func loadMoreBrowseSeriesIfNeeded(currentItemId: String?) async {
    guard booksBrowseSection == .series else { return }
    guard browseSeriesTotal > 0 else { return }
    guard shouldPrefetchNextCatalogPage(currentItemId: currentItemId, in: browseSeries, id: \.id) else {
      return
    }
    guard browseSeries.count < browseSeriesTotal else { return }
    await loadBrowseSeriesPage(reset: false)
  }

  /// Pull-to-Refresh: Podcast-Tab (Sendungsleiste, „New“-Liste oder gewählte Sendung).
  func refreshPodcastsTab() async {
    await performPullToRefresh { [self] in
      if !podcastLibrarySearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        await refreshPodcastLibrarySearchResults()
        return
      }
      refreshDownloadedShelfFromManifests()
      await refreshProgressFromServer()
      if podcastCatalogStripSectionId == PodcastCatalogStripSection.playlists,
        let lib = podcastCatalogLibrary
      {
        await playlists.load(libraryId: lib.id, force: true)
        return
      }
      await reloadPodcastShowsCatalog()
      if let showId = podcastSelectedShowId {
        await reloadPodcastLibrary(reset: true)
        await loadPodcastEpisodesForShowLibraryItem(showId)
      } else {
        await reloadPodcastLibrary(reset: true)
      }
    }
  }

  /// Folgen der gewählten Sendung neu laden (nach RSS ein-/ausblenden; ohne „New“-Feed-Reload).
  func reloadPodcastShowEpisodeListForCurrentShow(_ showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }
    if podcastSelectedShowId != sid {
      applyPodcastShowFilterSelection(sid)
    }
    await refreshProgressFromServer()
    await reloadPodcastShowsCatalog()
    await loadPodcastEpisodesForShowLibraryItem(sid)
  }

  private func clearActivePodcastRssFeedPreview() {
    podcastRssFeedPreviewEpisodes = []
    podcastRssFeedPreviewForShowId = nil
    podcastRssDraftDownloadCompletedIds = []
  }

  private func clearPodcastRssFeedCache(forShowId showId: String? = nil) {
    if let showId {
      podcastRssFeedCacheByShowId.removeValue(forKey: showId)
      podcastRssDraftCompletedIdsByShowId.removeValue(forKey: showId)
      podcastRssFeedUnavailableByShowId.removeValue(forKey: showId)
      if podcastRssFeedPreviewForShowId == showId {
        clearActivePodcastRssFeedPreview()
      }
      if let store = currentLocalLibraryStore() {
        Task {
          do { try await store.deletePodcastRssFeed(showId: showId) } catch {
            AppLog.library.warning(
              "LocalStore deletePodcastRssFeed failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      }
    } else {
      podcastRssFeedCacheByShowId = [:]
      podcastRssDraftCompletedIdsByShowId = [:]
      podcastRssFeedUnavailableByShowId = [:]
      clearActivePodcastRssFeedPreview()
    }
  }

  func podcastRssFeedUnavailableMessage(forShowId showId: String) -> String? {
    podcastRssFeedUnavailableByShowId[showId]
  }

  private func applyActivePodcastRssFeedPreview(showId: String) {
    podcastRssFeedPreviewForShowId = showId
    podcastRssFeedPreviewEpisodes = podcastRssFeedCacheByShowId[showId] ?? []
    podcastRssDraftDownloadCompletedIds = podcastRssDraftCompletedIdsByShowId[showId] ?? []
  }

  /// RSS-Vorschau im Podcast-Tab ausblenden; Cache bleibt. Optional Bibliothek neu laden.
  func closePodcastRssFeedPreview(reloadLibrary: Bool = true) async {
    let sid = podcastRssFeedPreviewForShowId
    guard let sid, !sid.isEmpty else { return }
    clearActivePodcastRssFeedPreview()
    errorMessage = nil
    if reloadLibrary, podcastSelectedShowId == sid {
      await reloadPodcastShowEpisodeListForCurrentShow(sid)
    }
  }

  /// Show-Settings: Auto-Download laden (RSS-Cache unangetastet).
  func preparePodcastShowSettingsSheet(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }
    await loadPodcastAutoDownloadSettings(showId: sid)
  }

  func podcastShowTranscriptionLanguage(for showId: String) -> String? {
    let language: String
    if podcastShowTranscriptionLanguageShowId == showId {
      language = podcastShowTranscriptionLanguage
    } else {
      language = podcastShows.first(where: { $0.id == showId })?.media.metadata.language ?? ""
    }
    let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  func savePodcastShowTranscriptionLanguage(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      !sid.isEmpty,
      podcastShowTranscriptionLanguageShowId == sid,
      let c = client,
      isNetworkReachable,
      !podcastShowTranscriptionLanguageSaving
    else { return }
    let language = podcastShowTranscriptionLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    podcastShowTranscriptionLanguageSaving = true
    defer { podcastShowTranscriptionLanguageSaving = false }
    do {
      var patch = ABSItemMediaMetadataPatch()
      // Ein leerer Wert leert die Server-Metadaten und aktiviert den automatischen Fallback.
      patch.language = language
      try await c.updateItemMedia(itemId: sid, patch: patch, coverURL: nil)
      let updated = try await c.item(id: sid, expanded: true)
      replacePodcastShowInCatalog(updated)
      applyPodcastAutoDownloadSettings(from: updated, showId: sid)
      if player.activeBook?.id == sid, player.activePlaybackEpisodeId != nil {
        player.setTranscriptionLanguageOverride(updated.media.metadata.language)
      }
      errorMessage = nil
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Toolbar: Feed-Vorschau ein-/ausblenden; jeweils mit Reload der Episoden-Ansicht.
  func togglePodcastRssFeedToolbar(podcastLibraryItemId: String) async {
    guard podcastCanManageShowsOnServer else { return }
    guard !podcastLibraryItemId.isEmpty else { return }
    if podcastRssFeedPreviewForShowId == podcastLibraryItemId {
      clearActivePodcastRssFeedPreview()
      errorMessage = nil
      if podcastSelectedShowId == podcastLibraryItemId {
        await reloadPodcastShowEpisodeListForCurrentShow(podcastLibraryItemId)
        await loadStartDashboard()
      }
      return
    }

    errorMessage = nil
    applyActivePodcastRssFeedPreview(showId: podcastLibraryItemId)

    if podcastSelectedShowId == podcastLibraryItemId {
      await withTaskGroup(of: Void.self) { group in
        group.addTask { await self.reloadPodcastShowEpisodeListForCurrentShow(podcastLibraryItemId) }
        group.addTask {
          await self.loadPodcastRssFeedIntoEpisodeList(
            podcastLibraryItemId: podcastLibraryItemId, forceReload: false)
        }
      }
    } else {
      await loadPodcastRssFeedIntoEpisodeList(
        podcastLibraryItemId: podcastLibraryItemId, forceReload: false)
    }
  }

  /// RSS-Feed parsen (`POST /api/podcasts/feed`) und pro Sendung cachen (Memory + SwiftData).
  func loadPodcastRssFeedIntoEpisodeList(
    podcastLibraryItemId: String,
    forceReload: Bool = false,
    applyToTabPreview: Bool = true
  ) async {
    guard podcastCanManageShowsOnServer else { return }
    let sid = podcastLibraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }

    if !forceReload, podcastRssFeedUnavailableByShowId[sid] != nil {
      if applyToTabPreview { applyActivePodcastRssFeedPreview(showId: sid) }
      return
    }

    if !forceReload, let cached = podcastRssFeedCacheByShowId[sid], !cached.isEmpty {
      if applyToTabPreview { applyActivePodcastRssFeedPreview(showId: sid) }
      return
    }

    // Local-DB-First: gespeicherten Feed vor Netzwerk anzeigen.
    if !forceReload, hydratePodcastRssFeedCacheFromLocalStore(showId: sid) {
      if applyToTabPreview { applyActivePodcastRssFeedPreview(showId: sid) }
      if !mayUseServerNetwork || !isNetworkReachable || client == nil { return }
    }

    guard let c = client else { return }
    guard isNetworkReachable else {
      if podcastRssFeedCacheByShowId[sid]?.isEmpty != false {
        errorMessage = String(localized: "No network connection.")
        revertPodcastRssFeedPreviewIfEmpty(showId: sid)
      }
      return
    }
    guard !podcastRssFeedLoadInProgressShowIds.contains(sid) else { return }
    podcastRssFeedLoadInProgressShowIds.insert(sid)
    defer { podcastRssFeedLoadInProgressShowIds.remove(sid) }
    do {
      guard let feedUrl = await rssFeedUrlForPodcastShow(libraryItemId: sid) else {
        podcastRssFeedUnavailableByShowId[sid] =
          String(localized: "This show has no RSS feed URL. It may have been added from a folder instead of a feed subscription.")
        podcastRssFeedCacheByShowId[sid] = []
        if applyToTabPreview { applyActivePodcastRssFeedPreview(showId: sid) }
        return
      }
      podcastRssFeedUnavailableByShowId.removeValue(forKey: sid)
      let data = try await c.fetchPodcastRssFeed(rssFeedUrl: feedUrl)
      let drafts = try ABSPodcastRssFeedEpisodeDraft.episodesFromFeedApiResponse(data)
      podcastRssFeedCacheByShowId[sid] = drafts
      persistPodcastRssFeed(showId: sid, rawFeedData: data)
      if forceReload {
        podcastRssDraftCompletedIdsByShowId[sid] = []
      }
      if applyToTabPreview { applyActivePodcastRssFeedPreview(showId: sid) }
      if drafts.isEmpty {
        errorMessage = String(localized: "No episodes found in the feed.")
      } else {
        errorMessage = nil
      }
    } catch {
      if podcastRssFeedCacheByShowId[sid]?.isEmpty != false {
        publishErrorUnlessBenignCancellation(error)
        revertPodcastRssFeedPreviewIfEmpty(showId: sid)
      }
    }
  }

  /// RSS-Vorschau zurücknehmen, wenn der Feed nicht geladen werden konnte (keine Folgen).
  private func revertPodcastRssFeedPreviewIfEmpty(showId: String) {
    guard podcastRssFeedPreviewForShowId == showId,
      podcastRssFeedCachedDrafts(forShowId: showId).isEmpty
    else { return }
    podcastRssFeedCacheByShowId.removeValue(forKey: showId)
    clearActivePodcastRssFeedPreview()
  }

  func loadPodcastAutoDownloadSettings(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, let c = client else { return }
    podcastAutoDownloadSettingsLoading = true
    defer { podcastAutoDownloadSettingsLoading = false }
    do {
      let item = try await c.item(id: sid, expanded: true)
      applyPodcastAutoDownloadSettings(from: item, showId: sid)
    } catch {
      if podcastAutoDownloadSettingsShowId == sid {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  func savePodcastAutoDownloadSettings(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, let c = client, isNetworkReachable else { return }
    guard !podcastAutoDownloadSettingsLoading else { return }
    guard podcastAutoDownloadSettingsShowId == sid else { return }
    podcastAutoDownloadSettingsSaving = true
    defer { podcastAutoDownloadSettingsSaving = false }
    do {
      try await c.patchPodcastMediaAutoDownload(
        itemId: sid,
        autoDownloadEpisodes: podcastAutoDownloadEnabled,
        autoDownloadSchedule: podcastAutoDownloadInterval.cronExpression,
        maxEpisodesToKeep: podcastMaxEpisodesToKeep,
        maxNewEpisodesToDownload: podcastMaxNewEpisodesToDownload
      )
      let item = try await c.item(id: sid, expanded: true)
      replacePodcastShowInCatalog(item)
      applyPodcastAutoDownloadSettings(from: item, showId: sid)
      errorMessage = nil
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  private func applyPodcastAutoDownloadSettings(from item: ABSBook, showId: String) {
    podcastAutoDownloadSettingsShowId = showId
    podcastAutoDownloadEnabled = item.media.autoDownloadEpisodes ?? false
    podcastAutoDownloadInterval = PodcastAutoDownloadInterval.from(cron: item.media.autoDownloadSchedule)
    podcastMaxEpisodesToKeep = item.media.maxEpisodesToKeep ?? 0
    podcastMaxNewEpisodesToDownload = item.media.maxNewEpisodesToDownload ?? 3
    podcastShowTranscriptionLanguageShowId = showId
    podcastShowTranscriptionLanguage = Self.podcastShowLanguageSettingValue(
      from: item.media.metadata.language)
  }

  /// Bestehende ISO-/BCP-47-Werte aus dem Server für die menschenlesbare Settings-Auswahl normalisieren.
  private static func podcastShowLanguageSettingValue(from raw: String?) -> String {
    let language = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    switch language.lowercased() {
    case "de", "de-de": return "German"
    case "en", "en-us", "en-gb": return "English"
    case "fr", "fr-fr": return "French"
    case "es", "es-es": return "Spanish"
    case "it", "it-it": return "Italian"
    case "nl", "nl-nl": return "Dutch"
    default: return language
    }
  }

  private func clearPodcastAutoDownloadSettingsDraft() {
    podcastAutoDownloadSettingsShowId = nil
    podcastAutoDownloadEnabled = false
    podcastAutoDownloadInterval = .default
    podcastMaxEpisodesToKeep = 0
    podcastMaxNewEpisodesToDownload = 3
  }

  private func replacePodcastShowInCatalog(_ updated: ABSBook) {
    guard let idx = podcastShows.firstIndex(where: { $0.id == updated.id }) else { return }
    var shows = podcastShows
    shows[idx] = updated
    // Geänderte Metadaten (Titel, Autor, Folgenzahl) können die Position in der Leiste ändern.
    podcastShows = sortedPodcastShows(shows)
  }

  /// Server: RSS prüfen und neue Folgen herunterladen (`GET …/checknew`).
  func checkAndDownloadNewPodcastEpisodes(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, let c = client else { return }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    guard podcastCheckNewInProgressShowId != sid else { return }
    podcastCheckNewInProgressShowId = sid
    defer { podcastCheckNewInProgressShowId = nil }
    do {
      let limit = podcastCheckNewDownloadLimit(forShowId: sid)
      _ = try await c.checkNewPodcastEpisodes(podcastLibraryItemId: sid, limit: limit)
      await mergeNewPodcastLibraryEpisodesFromExpandedItem(showLibraryItemId: sid)
      await refreshProgressFromServer()
      if podcastSelectedShowId == sid {
        await reloadPodcastShowEpisodeListForCurrentShow(sid)
      }
      podcastRssFeedCacheByShowId.removeValue(forKey: sid)
      podcastRssDraftCompletedIdsByShowId.removeValue(forKey: sid)
      await loadPodcastRssFeedIntoEpisodeList(podcastLibraryItemId: sid, forceReload: true)
      await loadPodcastAutoDownloadSettings(showId: sid)
      await loadStartDashboard()
      errorMessage = nil
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// `nil` = kein API-Limit („No limit“ in der UI = 0).
  private func podcastCheckNewDownloadLimit(forShowId sid: String) -> Int? {
    let raw: Int? = {
      if podcastAutoDownloadSettingsShowId == sid {
        return podcastMaxNewEpisodesToDownload
      }
      return podcastShows.first(where: { $0.id == sid })?.media.maxNewEpisodesToDownload
    }()
    guard let raw, raw > 0 else { return nil }
    return raw
  }

  /// Podcast-Folge von der Server-Bibliothek löschen.
  func deletePodcastEpisodeFromLibrary(
    showLibraryItemId: String,
    episode: ABSPodcastEpisodeListItem
  ) async {
    let sid = showLibraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    let eid = episode.episodeId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, !eid.isEmpty, let c = client else { return }
    guard podcastCanManageShowsOnServer else { return }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    do {
      try await c.deletePodcastEpisode(podcastLibraryItemId: sid, episodeId: eid)
      podcastFilteredEpisodes.removeAll { $0.episodeId == eid }
      // Auch aus dem Show-Cache und der „New“-Liste entfernen, sonst taucht die Folge dort weiter auf.
      podcastFilteredEpisodesByShowId[sid]?.removeAll { $0.episodeId == eid }
      podcastEpisodes.removeAll { $0.episodeId == eid }
      let storageId = podcastEpisodeOfflineStorageId(episode)
      if downloadedItemIds.contains(storageId) {
        downloads.deleteDownload(itemId: storageId)
        downloadedItemIds.remove(storageId)
        persistDownloads()
        refreshDownloadedShelfFromManifests()
      }
      progressByItemId.removeValue(forKey: episode.progressLookupKey)
      await refreshProgressFromServer()
      await reloadPodcastShowsCatalog()
      errorMessage = nil
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Eine Feed-Folge auf den Server laden (`download-episodes`).
  func downloadPodcastRssEpisodeDraft(_ draft: ABSPodcastRssFeedEpisodeDraft, podcastLibraryItemId: String) async {
    guard podcastCanManageShowsOnServer else { return }
    guard let c = client else { return }
    let sid = podcastLibraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    if podcastSelectedShowId != sid {
      applyPodcastShowFilterSelection(sid)
    }
    if podcastFilteredEpisodes.isEmpty {
      await loadPodcastEpisodesForShowLibraryItem(sid)
    }
    guard !podcastRssEpisodeDownloadInProgressDraftIds.contains(draft.id) else { return }
    guard !podcastRssDraftDownloadCompletedIds.contains(draft.id) else { return }
    if libraryEpisodeMatchingPodcastRssDraft(draft, showId: sid) != nil { return }

    podcastRssEpisodeDownloadInProgressDraftIds.insert(draft.id)
    defer { podcastRssEpisodeDownloadInProgressDraftIds.remove(draft.id) }
    let draftId = draft.id
    do {
      let obj = try JSONSerialization.jsonObject(with: draft.episodePayloadJSON, options: [.fragmentsAllowed])
      let body = try JSONSerialization.data(withJSONObject: [obj])
      try await c.downloadPodcastEpisodesToLibrary(
        podcastLibraryItemId: sid,
        episodesJsonArray: body
      )
      var done = podcastRssDraftCompletedIdsByShowId[sid] ?? []
      done.insert(draftId)
      podcastRssDraftCompletedIdsByShowId[sid] = done
      podcastRssDraftDownloadCompletedIds = done
      await refreshProgressFromServer()
      await mergeNewPodcastLibraryEpisodesFromExpandedItem(showLibraryItemId: sid)
      errorMessage = nil
      await loadStartDashboard()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  private func rssFeedUrlForPodcastShow(libraryItemId: String) async -> String? {
    if let s = podcastShows.first(where: { $0.id == libraryItemId }),
      let u = Self.normalizedPodcastFeedURL(s.media.metadata.feedUrl)
    {
      return u
    }
    guard let c = client else { return nil }
    do {
      let data = try await c.itemResponseData(id: libraryItemId, expanded: true)
      if let u = Self.extractPodcastFeedURL(fromItemJSON: data) { return u }
      let full = try ABSJSON.decoder().decode(ABSBook.self, from: data)
      return Self.normalizedPodcastFeedURL(full.media.metadata.feedUrl)
    } catch {
      return nil
    }
  }

  /// ABS liefert `feedUrl` oder `feedURL` in `media.metadata` (vgl. Server `Podcast.getAbsMetadataJson`).
  private static func extractPodcastFeedURL(fromItemJSON data: Data) -> String? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    func pick(from dict: [String: Any]?) -> String? {
      guard let dict else { return nil }
      for key in ["feedUrl", "feedURL", "feed_url"] {
        if let raw = dict[key] as? String, let u = Self.normalizedPodcastFeedURL(raw) { return u }
      }
      return nil
    }
    if let u = pick(from: root["metadata"] as? [String: Any]) { return u }
    if let media = root["media"] as? [String: Any] {
      if let u = pick(from: media["metadata"] as? [String: Any]) { return u }
      if let u = pick(from: media) { return u }
    }
    return pick(from: root)
  }

  /// Nach `download-episodes`: nur neue `episodeId`s an `podcastFilteredEpisodes` anhängen (kein kompletter Listenersatz).
  private func mergeNewPodcastLibraryEpisodesFromExpandedItem(showLibraryItemId: String) async {
    guard let c = client, let lib = podcastCatalogLibrary else { return }
    let sid = showLibraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return }
    if podcastSelectedShowId != sid {
      applyPodcastShowFilterSelection(sid)
    }

    func attemptMerge() async throws -> Int {
      let full = try await c.item(id: sid, expanded: true)
      guard podcastSelectedShowId == sid else { return 0 }
      guard let eps = full.media.podcastEpisodes, !eps.isEmpty else { return 0 }
      let rows: [ABSPodcastEpisodeListItem] = eps.compactMap {
        ABSPodcastEpisodeListItem.fromDTO(
          $0, fallbackShow: full, libraryId: lib.id, forceLibraryItemId: full.id)
      }
      var seenKeys = Set(podcastFilteredEpisodes.map(\.progressLookupKey))
      var merged = podcastFilteredEpisodes
      var added = 0
      for row in rows where row.libraryItemId == sid {
        let k = row.progressLookupKey
        guard seenKeys.insert(k).inserted else { continue }
        merged.append(row)
        added += 1
      }
      guard added > 0 else { return 0 }
      let sorted = Self.sortPodcastEpisodesNewestFirst(ABSPodcastEpisodeListItem.dedupeRows(merged))
      podcastFilteredEpisodes = sorted
      podcastFilteredEpisodesByShowId[sid] = sorted
      return added
    }

    try? await Task.sleep(nanoseconds: 400_000_000)
    do {
      var n = try await attemptMerge()
      if n == 0 {
        try? await Task.sleep(nanoseconds: 650_000_000)
        n = try await attemptMerge()
      }
    } catch {
      AppLog.library.warning(
        "Deferred progress merge failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Pull-to-Refresh: Bibliothekssuche (aktueller Suchtext, ohne Debounce).
  func refreshBooksSearchResults() async {
    await performPullToRefresh { [self] in
      searchTask?.cancel()
      let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
      await performSearch(query: q)
    }
  }

  /// Einheitliche Suche für den Search-Tab: durchsucht Bücher UND Podcasts gleichzeitig mit demselben
  /// Suchtext (dieselbe Suche für alle Szenarien, unabhängig davon, von wo man in den Tab gewechselt ist).
  func scheduleUnifiedSearch() {
    guard mainTab == .search else { return }
    podcastLibrarySearchText = searchText
    scheduleSearch()
    schedulePodcastLibrarySearch()
  }

  func scheduleSearch() {
    guard mainTab == .search else { return }
    searchTask?.cancel()
    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    searchTask = Task {
      // Abgebrochen (nächster Tastendruck) → nicht suchen; `try?` würde den Abbruch verschlucken.
      do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
      await performSearch(query: q)
    }
  }

  /// Beim Verlassen des Search-Tabs: laufende Suchen stoppen, sonst füllen sie die geleerten Ergebnisse wieder.
  func cancelPendingSearches() {
    searchTask?.cancel()
    searchTask = nil
    podcastLibrarySearchTask?.cancel()
    podcastLibrarySearchTask = nil
  }

  /// Ergebnis nur übernehmen, wenn es noch zur aktuellen Eingabe gehört.
  private func isCurrentBooksSearchQuery(_ q: String) -> Bool {
    !Task.isCancelled && searchText.trimmingCharacters(in: .whitespacesAndNewlines) == q
  }

  private func isCurrentPodcastSearchQuery(_ q: String) -> Bool {
    !Task.isCancelled && podcastLibrarySearchText.trimmingCharacters(in: .whitespacesAndNewlines) == q
  }

  func clearSearchResults() {
    searchBooks = []
    searchAuthors = []
    searchNarrators = []
    searchSeries = []
    searchTags = []
    searchGenres = []
  }

  func clearPodcastSearchResults() {
    podcastSearchBooks = []
  }

  func clearPodcastLibrarySearchResults() {
    podcastLibrarySearchShows = []
    podcastLibrarySearchEpisodes = []
  }

  func schedulePodcastLibrarySearch() {
    guard mainTab == .search, showPodcastsTab, selectedPodcastLibrary != nil else { return }
    podcastLibrarySearchTask?.cancel()
    let q = podcastLibrarySearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    podcastLibrarySearchTask = Task {
      do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
      await performPodcastLibrarySearch(query: q)
    }
  }

  private func performPodcastLibrarySearch(query: String) async {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.count < 3 {
      clearPodcastLibrarySearchResults()
      return
    }
    guard selectedPodcastLibrary != nil else { return }
    // Lokale DB ist mit dem Server synchronisiert — sofort lokal anzeigen, siehe `performSearch`.
    applyLocalPodcastLibrarySearchResults(query: q)
    if !mayUseServerNetwork || !isNetworkReachable || client == nil {
      return
    }
    guard let c = client, let lib = podcastCatalogLibrary else { return }
    isSearchingPodcasts = true
    defer { isSearchingPodcasts = false }
    do {
      let res = try await c.search(libraryId: lib.id, query: q)
      guard isCurrentPodcastSearchQuery(q) else { return }
      podcastLibrarySearchShows = res.podcastSearchShowLibraryItems()
      podcastLibrarySearchEpisodes = mergedPodcastLibrarySearchEpisodes(
        server: res.podcastEpisodeMatches, query: q)
    } catch {
      if podcastLibrarySearchShows.isEmpty, podcastLibrarySearchEpisodes.isEmpty {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  private func mergedPodcastLibrarySearchEpisodes(
    server: [ABSPodcastEpisodeListItem],
    query: String
  ) -> [ABSPodcastEpisodeListItem] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 2 else { return server }
    return ABSPodcastEpisodeListItem.dedupeRows(server + localPodcastEpisodesMatchingSearch(q))
      .sorted { $0.episodeTitle.localizedStandardCompare($1.episodeTitle) == .orderedAscending }
  }

  private func localPodcastEpisodesMatchingSearch(_ query: String) -> [ABSPodcastEpisodeListItem] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 2 else { return [] }
    var byKey: [String: ABSPodcastEpisodeListItem] = [:]
    func consider(_ list: [ABSPodcastEpisodeListItem]) {
      for ep in list where (ep.episodeTitle + " " + ep.showTitle).localizedCaseInsensitiveContains(q) {
        byKey[ep.canonicalDedupeKey] = ep
      }
    }
    consider(podcastEpisodes)
    for cached in podcastFilteredEpisodesByShowId.values {
      consider(cached)
    }
    return Array(byKey.values)
  }

  /// Sofort-Suche in der lokalen DB (Podcast-Bibliothek) — läuft IMMER zuerst, siehe `applyLocalSearchResults`.
  private func applyLocalPodcastLibrarySearchResults(query: String) {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.count < 3 {
      clearPodcastLibrarySearchResults()
      return
    }
    var byId: [String: ABSBook] = [:]
    if let libId = selectedPodcastLibrary?.id {
      for show in searchLocalPodcastShows(libraryId: libId, query: q) {
        byId[show.id] = show
      }
    }
    for show in podcastShows where bookMatchesSearchQuery(show, query: q) {
      if let existing = byId[show.id] {
        byId[show.id] = show.preferringRicherListMetadata(than: existing)
      } else {
        byId[show.id] = show
      }
    }
    podcastLibrarySearchShows = Array(byId.values)
      .sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
    podcastLibrarySearchEpisodes = mergedPodcastLibrarySearchEpisodes(server: [], query: q)
  }

  func refreshPodcastLibrarySearchResults() async {
    await performPullToRefresh { [self] in
      podcastLibrarySearchTask?.cancel()
      let q = podcastLibrarySearchText.trimmingCharacters(in: .whitespacesAndNewlines)
      await performPodcastLibrarySearch(query: q)
    }
  }

  /// Hörbücher + reine eBooks aus Speicher/Caches (Autor-Detail offline).
  private func mergedLocalAuthorDetailBooks() -> [ABSBook] {
    var byId: [String: ABSBook] = [:]
    func add(_ list: [ABSBook]) {
      for book in list where book.isUsableAuthorDetailRow {
        if let existing = byId[book.id] {
          byId[book.id] = book.preferringRicherListMetadata(than: existing)
        } else {
          byId[book.id] = book
        }
      }
    }
    add(mergedLocalCatalogBooks())
    return Array(byId.values)
  }

  /// Alle Hörbuch-Stubs aus Speicher + LocalStore (wie Library-Katalog beim Start).
  private func mergedLocalCatalogBooks() -> [ABSBook] {
    var byId: [String: ABSBook] = [:]
    func add(_ list: [ABSBook]) {
      for book in list where book.isUsableLibraryCatalogRow {
        if let existing = byId[book.id] {
          byId[book.id] = book.preferringRicherListMetadata(than: existing)
        } else {
          byId[book.id] = book
        }
      }
    }
    func addEbookBrowse(_ list: [ABSBook]) {
      for book in list where book.isUsableEbookListRow || book.isUsableLibraryCatalogRow {
        if let existing = byId[book.id] {
          byId[book.id] = book.preferringRicherListMetadata(than: existing)
        } else {
          byId[book.id] = book
        }
      }
    }
    add(books)
    add(startBooks)
    add(searchBooks)
    add(downloadedShelfBooks)
    addEbookBrowse(browseEbooks)
    addEbookBrowse(browseEbooksSupplementary)
    add(entityDetailBooks)
    add(entityDetailAuthorStandaloneBooks)
    for section in entityDetailAuthorSeriesSections {
      add(section.books)
    }
    for list in browseCollectionBooksById.values {
      add(list)
    }
    for item in browseSeries {
      add(item.books ?? [])
    }
    return Array(byId.values)
  }

  /// Alle Podcast-Folgen-Stubs aus jedem In-Memory-Array — Pendant zu `mergedLocalCatalogBooks()`.
  /// Dedupliziert nach `canonicalDedupeKey`, reichere Zeile gewinnt (`preferringRicherMetadata`), damit
  /// eine Folge unabhängig davon auffindbar ist, über welchen Pfad (Tab-Besuch, Show-Filter, Suche) sie
  /// zuletzt in den Speicher kam.
  private func mergedLocalPodcastEpisodes() -> [ABSPodcastEpisodeListItem] {
    var byKey: [String: ABSPodcastEpisodeListItem] = [:]
    func add(_ list: [ABSPodcastEpisodeListItem]) {
      for episode in list {
        let key = episode.canonicalDedupeKey
        if let existing = byKey[key] {
          byKey[key] = episode.preferringRicherMetadata(than: existing)
        } else {
          byKey[key] = episode
        }
      }
    }
    add(podcastEpisodes)
    add(podcastFilteredEpisodes)
    add(podcastLibrarySearchEpisodes)
    for list in podcastFilteredEpisodesByShowId.values {
      add(list)
    }
    return Array(byKey.values)
  }

  /// Browse-Listen und Katalog aus der lokalen SwiftData-Kopie in `@Published`, falls noch leer.
  private func ensureLocalCatalogCachesInMemory() {
    guard selectedBooksLibrary != nil else { return }
    if books.isEmpty {
      restoreBooksCatalogAndHomeFromLocalStore()
    }
    if browseAuthors.isEmpty { _ = restoreBrowseAuthorsFromLocalStore() }
    if browseSeries.isEmpty { _ = restoreBrowseSeriesFromLocalStore() }
    if browseNarrators.isEmpty { _ = restoreBrowseNarratorsFromLocalStore() }
    if browseCollections.isEmpty { _ = restoreBrowseCollectionsFromLocalStore() }
    ensureLocalProgressLoaded()
  }

  /// Sucht Bücher direkt in der lokalen SwiftData-DB einer Bibliothek (Titel/Autor/Serie) — vollständiger
  /// als die aktuell im Speicher gehaltenen Katalog-Arrays (`mergedLocalCatalogBooks()`), da unabhängig
  /// davon, welche Screens der Nutzer bereits besucht hat. Gleiche Quelle wie der Cache-first-Katalog.
  private func searchLocalBooks(libraryId: String, query: String, limit: Int = 60) -> [ABSBook] {
    guard let context = currentLocalLibraryMainContext() else { return [] }
    let all = LocalLibraryQueries.allBooks(
      context: context, libraryId: libraryId, sortField: .title, descending: false)
    return Array(all.filter { bookMatchesSearchQuery($0, query: query) }.prefix(limit))
  }

  /// Podcast-Sendungen leben in derselben `LocalBook`-Tabelle wie Bücher (nur mit der Podcast-`libraryId`).
  private func searchLocalPodcastShows(libraryId: String, query: String, limit: Int = 40) -> [ABSBook] {
    searchLocalBooks(libraryId: libraryId, query: query, limit: limit)
  }

  private func bookMatchesSearchQuery(_ book: ABSBook, query: String) -> Bool {
    let q = query.lowercased()
    if book.displayTitle.lowercased().contains(q) { return true }
    if book.displayAuthorsCardLine.lowercased().contains(q) { return true }
    if let series = book.media.metadata.series {
      for s in series where s.name.lowercased().contains(q) {
        return true
      }
    }
    return false
  }

  private func bookMatchesAuthor(_ book: ABSBook, authorId: String, displayName: String) -> Bool {
    let aid = authorId.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    if let authors = book.media.metadata.authors {
      if !aid.isEmpty, authors.contains(where: { $0.id == aid }) { return true }
      if !name.isEmpty,
        authors.contains(where: { $0.name.localizedCaseInsensitiveContains(name) })
      {
        return true
      }
    }
    if !name.isEmpty, book.displayAuthorsCardLine.localizedCaseInsensitiveContains(name) {
      return true
    }
    return false
  }

  private func bookMatchesNarrator(_ book: ABSBook, narratorName: String) -> Bool {
    let want = narratorName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !want.isEmpty else { return false }
    return book.media.metadata.narratorNamesForLibraryBrowseCoverMatch().contains {
      $0.localizedCaseInsensitiveCompare(want) == .orderedSame
    }
  }

  private func bookMatchesGenre(_ book: ABSBook, genreName: String) -> Bool {
    let want = genreName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !want.isEmpty else { return false }
    return (book.media.metadata.genres ?? []).contains {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare(want)
        == .orderedSame
    }
  }

  private func bookMatchesTag(_ book: ABSBook, tagName: String) -> Bool {
    let want = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !want.isEmpty else { return false }
    return (book.media.tags ?? []).contains {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare(want)
        == .orderedSame
    }
  }

  private func booksInLocalSeries(seriesId: String, displayName: String, libraryId: String? = nil) -> [ABSBook] {
    if let cached = browseSeries.first(where: { $0.id == seriesId })?.books {
      let filtered = cached.filter {
        isUsableEntityDetailCatalogRow($0) && bookMatchesEntityDetailLibrary($0, libraryId: libraryId)
      }
      if !filtered.isEmpty { return filtered }
    }
    let sid = seriesId.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    return mergedLocalBooksForEntityDetail(libraryId: libraryId).filter { book in
      guard let series = book.media.metadata.series else { return false }
      return series.contains { item in
        if !sid.isEmpty, item.id == sid { return true }
        if !name.isEmpty, item.name.localizedCaseInsensitiveContains(name) { return true }
        return false
      }
    }
  }

  /// Sofort-Suche in der lokalen DB — läuft IMMER zuerst (auch online), damit die Ergebnisse ohne
  /// Netzwerk-Wartezeit erscheinen; der Server-Abruf in `performSearch` verfeinert danach nur noch.
  private func applyLocalSearchResults(query: String) {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.count < 3 {
      clearSearchResults()
      return
    }
    ensureLocalCatalogCachesInMemory()
    var byId: [String: ABSBook] = [:]
    // Gleiche Bibliotheken wie die Server-Suche (`searchBookLibraryIds`) — sonst springen die Treffer.
    for libId in searchBookLibraryIds {
      for book in searchLocalBooks(libraryId: libId, query: q) {
        byId[book.id] = book
      }
    }
    for book in mergedLocalCatalogBooks() where bookMatchesSearchQuery(book, query: q) {
      if let existing = byId[book.id] {
        byId[book.id] = book.preferringRicherListMetadata(than: existing)
      } else {
        byId[book.id] = book
      }
    }
    searchBooks = Array(byId.values)
      .sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
    searchAuthors = browseAuthors
      .filter { $0.name.localizedCaseInsensitiveContains(q) }
      .prefix(40)
      .map { ABSSearchAuthorRow(id: $0.id, name: $0.name, numBooks: $0.numBooks) }
    searchNarrators = browseNarrators
      .filter { $0.name.localizedCaseInsensitiveContains(q) }
      .prefix(40)
      .map { ABSSearchNarratorRow(name: $0.name, numBooks: $0.numBooks) }
    searchSeries = browseSeries
      .filter { $0.name.localizedCaseInsensitiveContains(q) }
      .prefix(40)
      .map { ABSSearchSeriesRow(id: $0.id, name: $0.name, books: $0.books) }
    searchTags = []
    searchGenres = []
  }

  /// Offline: nur heruntergeladene Titel innerhalb einer Entity-Detailansicht anzeigen.
  private func offlineFilteredIfNeeded(_ books: [ABSBook]) -> [ABSBook] {
    guard offlineHomeUIActive else { return books }
    return books.filter { downloadedItemIds.contains($0.id) }
  }

  private func applyEntityDetailFromLocalCache(for nav: BooksEntityDetailNav) {
    ensureLocalCatalogCachesInMemory()
    entityDetailDescription = nil
    entityDetailAuthorSeriesSections = []
    entityDetailAuthorStandaloneBooks = []
    entityDetailUsesLibraryItemFilter = false
    switch nav.kind {
    case .author:
      if let context = currentLocalLibraryMainContext() {
        entityDetailDescription = LocalLibraryQueries.authorDescription(
          context: context, authorId: nav.entityId)
      }
      let rows = offlineFilteredIfNeeded(
        mergedLocalAuthorDetailBooks().filter {
          bookMatchesAuthor($0, authorId: nav.entityId, displayName: nav.title)
        })
      entityDetailBooks = entityDetailSortBooksBySeriesOrder(rows)
      // Autor-Detail rendert gruppiert (Serien + Einzeltitel) — ohne diese Zuweisung zeigte die
      // lokale Kopie (offline / vor der Server-Antwort) trotz Treffern „No books found.“.
      entityDetailAuthorStandaloneBooks = entityDetailBooks
      entityDetailTotal = rows.count
    case .series:
      let rows = entityDetailSortBooksBySeriesOrder(
        offlineFilteredIfNeeded(
          booksInLocalSeries(
            seriesId: nav.entityId, displayName: nav.title, libraryId: nav.libraryId)),
        seriesId: nav.entityId,
        seriesName: nav.title)
      entityDetailBooks = rows
      entityDetailTotal = rows.count
    case .narrator:
      let rows = offlineFilteredIfNeeded(
        mergedLocalCatalogBooks().filter { bookMatchesNarrator($0, narratorName: nav.entityId) })
      entityDetailBooks = rows
      entityDetailTotal = rows.count
    case .collection:
      applyCollectionDetailBooks(collectionId: nav.entityId)
      entityDetailDescription = collectionDescription(for: nav.entityId)
    case .genre:
      let rows = offlineFilteredIfNeeded(
        mergedLocalCatalogBooks().filter { bookMatchesGenre($0, genreName: nav.entityId) })
      entityDetailBooks = rows
      entityDetailTotal = rows.count
    case .tag:
      let rows = offlineFilteredIfNeeded(
        mergedLocalCatalogBooks().filter { bookMatchesTag($0, tagName: nav.entityId) })
      entityDetailBooks = rows
      entityDetailTotal = rows.count
    }
  }

  private func collectionDescription(for collectionId: String) -> String? {
    browseCollections.first(where: { $0.id == collectionId })?.description
  }

  private func applyCollectionDetailBooks(collectionId: String) {
    let rows = offlineFilteredIfNeeded(
      (browseCollectionBooksById[collectionId] ?? []).filter(\.isUsableLibraryCatalogRow))
    entityDetailBooks = rows
    entityDetailTotal = rows.count
  }

  private func applyCollectionDetailFromFetched(_ detail: ABSLibraryCollectionListItem) {
    let books = detail.books ?? []
    browseCollectionBooksById[detail.id] = books
    let rows = books.filter(\.isUsableLibraryCatalogRow)
    entityDetailBooks = rows
    entityDetailTotal = rows.count
  }

  /// Bibliotheken der Bücher-Suche: aktive Audiobook- und eBook-Bibliotheken (je einmal), sonst die
  /// Katalog-Bibliotheken der beiden Tabs. Doppeltreffer fasst `mergeBookSearchResponses` per Item-ID zusammen.
  private var searchBookLibraryIds: [String] {
    var ids: [String] = []
    func add(_ id: String?) {
      guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, !ids.contains(id) else { return }
      ids.append(id)
    }
    activeBookLibraries.forEach { add($0.id) }
    ebooksPickerLibraries.forEach { add($0.id) }
    if ids.isEmpty {
      add(booksCatalogLibrary?.id)
      add(ebooksCatalogLibrary?.id)
    }
    return ids
  }

  /// Server-Antworten mehrerer Bibliotheken zusammenführen (Reihenfolge der ersten Fundstelle,
  /// Zähler addiert, Serien-Bücher dedupliziert) — wie Android `SearchLogic.mergeBookResponses`.
  private static func mergeBookSearchResponses(_ responses: [ABSSearchResponse]) -> (
    books: [ABSBook], authors: [ABSSearchAuthorRow], narrators: [ABSSearchNarratorRow],
    series: [ABSSearchSeriesRow], tags: [ABSSearchNamedCount], genres: [ABSSearchNamedCount]
  ) {
    if responses.count == 1, let res = responses.first {
      return (res.bookSearchLibraryItems(), res.authors, res.narrators, res.series, res.tags, res.genres)
    }
    func sumCounts(_ a: Int?, _ b: Int?) -> Int? {
      if a == nil, b == nil { return nil }
      return (a ?? 0) + (b ?? 0)
    }
    func mergeBooks(_ a: [ABSBook]?, _ b: [ABSBook]?) -> [ABSBook]? {
      guard let a else { return b }
      guard let b else { return a }
      var seen = Set<String>()
      return (a + b).filter { seen.insert($0.id).inserted }
    }
    func upsert<T>(_ list: inout [T], _ index: inout [String: Int], key: String, _ value: T, merge: (T, T) -> T) {
      if let i = index[key] {
        list[i] = merge(list[i], value)
      } else {
        index[key] = list.count
        list.append(value)
      }
    }
    var books: [ABSBook] = [], bookIdx: [String: Int] = [:]
    var authors: [ABSSearchAuthorRow] = [], authorIdx: [String: Int] = [:]
    var narrators: [ABSSearchNarratorRow] = [], narratorIdx: [String: Int] = [:]
    var series: [ABSSearchSeriesRow] = [], seriesIdx: [String: Int] = [:]
    var tags: [ABSSearchNamedCount] = [], tagIdx: [String: Int] = [:]
    var genres: [ABSSearchNamedCount] = [], genreIdx: [String: Int] = [:]
    for res in responses {
      for b in res.bookSearchLibraryItems() {
        upsert(&books, &bookIdx, key: b.id, b) { old, new in old.preferringRicherListMetadata(than: new) }
      }
      for a in res.authors {
        upsert(&authors, &authorIdx, key: a.id, a) { old, new in
          ABSSearchAuthorRow(id: old.id, name: old.name, numBooks: sumCounts(old.numBooks, new.numBooks))
        }
      }
      for n in res.narrators {
        upsert(&narrators, &narratorIdx, key: n.name, n) { old, new in
          ABSSearchNarratorRow(name: old.name, numBooks: sumCounts(old.numBooks, new.numBooks))
        }
      }
      for sr in res.series {
        upsert(&series, &seriesIdx, key: sr.id, sr) { old, new in
          ABSSearchSeriesRow(id: old.id, name: old.name, books: mergeBooks(old.books, new.books))
        }
      }
      for t in res.tags {
        upsert(&tags, &tagIdx, key: t.name, t) { old, new in
          ABSSearchNamedCount(name: old.name, numItems: sumCounts(old.numItems, new.numItems))
        }
      }
      for g in res.genres {
        upsert(&genres, &genreIdx, key: g.name, g) { old, new in
          ABSSearchNamedCount(name: old.name, numItems: sumCounts(old.numItems, new.numItems))
        }
      }
    }
    return (books, authors, narrators, series, tags, genres)
  }

  private func performSearch(query: String) async {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.count < 3 {
      clearSearchResults()
      return
    }
    guard !searchBookLibraryIds.isEmpty else { return }
    // Lokale DB ist mit dem Server synchronisiert — sofort lokal anzeigen, kein Warten auf den
    // Netzwerk-Roundtrip. Der Server-Abruf unten (wenn online) verfeinert/ergänzt danach nur noch
    // (vollständige Bibliotheksabdeckung + Autoren/Serien/Tags/Genres-Abschnitte).
    applyLocalSearchResults(query: q)
    if !mayUseServerNetwork || !isNetworkReachable || client == nil {
      return
    }
    guard let c = client else { return }
    let libraryIds = searchBookLibraryIds
    guard !libraryIds.isEmpty else { return }
    isSearchingBooks = true
    defer { isSearchingBooks = false }
    do {
      // Alle aktiven Hörbuch-Bibliotheken durchsuchen; einzelne Fehler überspringen, solange eine antwortet.
      var responses: [ABSSearchResponse] = []
      var firstError: Error?
      for libId in libraryIds {
        do {
          responses.append(try await c.search(libraryId: libId, query: q))
        } catch {
          if firstError == nil { firstError = error }
        }
        // Inzwischen neue Eingabe oder Tab verlassen → ältere Antwort verwerfen.
        guard isCurrentBooksSearchQuery(q) else { return }
      }
      if responses.isEmpty, let firstError { throw firstError }
      guard !responses.isEmpty else { return }
      let merged = Self.mergeBookSearchResponses(responses)
      searchBooks = merged.books
      searchAuthors = merged.authors
      searchNarrators = merged.narrators
      searchSeries = merged.series
      searchTags = merged.tags
      searchGenres = merged.genres
      // Cross-Media-Treffer bleiben die lokalen (Server-Suche ist pro Bibliothek/Medientyp getrennt).
    } catch {
      // Lokale Treffer aus `applyLocalSearchResults` oben bleiben stehen — nur bei komplett leeren
      // lokalen Treffern zusätzlich eine Fehlermeldung zeigen.
      if searchBooks.isEmpty, searchAuthors.isEmpty, searchNarrators.isEmpty, searchSeries.isEmpty {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  private func setBooksLibraryFilterSummary(prefix: String, detail: String?) {
    let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    activeLibraryFilterSummary = d.isEmpty ? prefix : "\(prefix): \(d)"
  }

  func openAuthorDetail(authorId: String, displayName: String? = nil, numBooks: Int? = nil) {
    let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .author,
        entityId: authorId,
        title: name.isEmpty ? String(localized: "Author") : name,
        numBooks: numBooks
      ))
  }

  func openSeriesDetail(seriesId: String, displayName: String? = nil, numBooks: Int? = nil) {
    let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .series,
        entityId: seriesId,
        title: name.isEmpty ? String(localized: "Series") : name,
        numBooks: numBooks
      ))
  }

  func openNarratorDetail(narratorName: String, numBooks: Int? = nil) {
    let name = narratorName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .narrator,
        entityId: name,
        title: name,
        numBooks: numBooks
      ))
  }

  func openCollectionDetail(collectionId: String, displayName: String? = nil, numBooks: Int? = nil) {
    let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .collection,
        entityId: collectionId,
        title: name.isEmpty ? String(localized: "Collection") : name,
        numBooks: numBooks
      ))
  }

  func openGenreDetail(genreName: String, numBooks: Int? = nil) {
    let name = genreName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .genre,
        entityId: name,
        title: name,
        numBooks: numBooks
      ))
  }

  func openTagDetail(tagName: String, numBooks: Int? = nil) {
    let name = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    presentEntityDetailNav(
      BooksEntityDetailNav(
        kind: .tag,
        entityId: name,
        title: name,
        numBooks: numBooks
      ))
  }

  /// Leert gemeinsamen Detail-State synchron — verhindert Flash der vorherigen Entity vor `.task`.
  func entityDetailMatches(_ nav: BooksEntityDetailNav) -> Bool {
    entityDetailNavKey == nav.id
  }

  /// Bibliothek für Entity-Detail — ohne Bibliothek in der Navigation die des aktuellen Tabs.
  private func libraryForEntityDetail(for nav: BooksEntityDetailNav) -> ABSLibrary? {
    if let lib = resolvedLibrary(forLibraryId: nav.libraryId) { return lib }
    if mainTab == .ebooks, let lib = ebooksCatalogLibrary { return lib }
    return booksCatalogLibrary
  }

  private func resolvedLibrary(forLibraryId libraryId: String?) -> ABSLibrary? {
    guard let raw = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    if booksCatalogLibrary?.id == raw { return booksCatalogLibrary }
    if selectedBooksLibrary?.id == raw { return selectedBooksLibrary }
    if ebooksCatalogLibrary?.id == raw { return ebooksCatalogLibrary }
    return libraries.first { $0.id == raw }
  }

  private func bookMatchesEntityDetailLibrary(_ book: ABSBook, libraryId: String?) -> Bool {
    guard let want = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !want.isEmpty else {
      return true
    }
    guard let lid = book.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty else {
      return true
    }
    return lid == want
  }

  /// Entity-Detail-Listen: Hörbücher plus eBooks (nicht nur `isUsableLibraryCatalogRow`).
  private func isUsableEntityDetailCatalogRow(_ book: ABSBook) -> Bool {
    book.isUsableAuthorDetailRow
  }

  private func mergedLocalBooksForEntityDetail(libraryId: String?) -> [ABSBook] {
    mergedLocalCatalogBooks().filter { bookMatchesEntityDetailLibrary($0, libraryId: libraryId) }
  }

  func prepareEntityDetail(for nav: BooksEntityDetailNav) {
    entityDetailNavKey = nav.id
    entityDetailPage = 0
    entityDetailBooks = []
    entityDetailTotal = 0
    entityDetailDescription = nil
    entityDetailMetaReady = false
    entityDetailAuthorSeriesSections = []
    entityDetailAuthorStandaloneBooks = []
    entityDetailUsesLibraryItemFilter = false
    entityDetailLoading = true
  }

  /// Entity-Detail nur im aktuellen Tab pushen — Tabs bleiben unabhängig.
  private func presentEntityDetailNav(_ nav: BooksEntityDetailNav) {
    prepareEntityDetail(for: nav)
    switch mainTab {
    case .start:
      homeEntityDetailNav = nav
    case .library:
      mediaCatalogKind = .audiobooks
      libraryEntityDetailNav = nav
    case .ebooks:
      mediaCatalogKind = .audiobooks
      ebooksEntityDetailNav = nav
    case .podcasts:
      break
    case .search:
      mediaCatalogKind = .audiobooks
      searchEntityDetailNav = nav
    }
  }

  func applyAuthorFilter(authorId: String, displayName: String? = nil) {
    let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    applyCatalogFilter(
      Self.catalogFilterKey(group: "authors", value: authorId),
      summaryPrefix: String(localized: "Author"),
      summaryDetail: name.isEmpty ? nil : name
    )
  }

  func applySeriesFilter(seriesId: String, displayName: String? = nil) {
    let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    applyCatalogFilter(
      Self.catalogFilterKey(group: "series", value: seriesId),
      summaryPrefix: String(localized: "Series"),
      summaryDetail: name.isEmpty ? nil : name
    )
  }

  func applyNarratorFilter(narratorName: String) {
    let name = narratorName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    applyCatalogFilter(
      Self.catalogFilterKey(group: "narrators", value: name),
      summaryPrefix: String(localized: "Narrator"),
      summaryDetail: name
    )
  }

  /// Detailseite: Entity-API wo vorhanden (`/api/authors/:id`, `/api/series/:id`), sonst gefilterte Library-Items.
  /// Local-DB-First: lokale Server-Kopie sofort anzeigen, Netzwerk verfeinert danach still.
  func reloadEntityDetail(for nav: BooksEntityDetailNav, reset: Bool) async {
    guard libraryForEntityDetail(for: nav) != nil else { return }
    let key = nav.id
    if reset {
      prepareEntityDetail(for: nav)
      // Sofort aus Server-Kopie — nicht erst nach Netzwerk (Paging-Folgeseiten: kein erneutes Seed).
      applyEntityDetailFromLocalCache(for: nav)
      let hasLocalContent =
        !entityDetailBooks.isEmpty
        || !entityDetailAuthorStandaloneBooks.isEmpty
        || !entityDetailAuthorSeriesSections.isEmpty
        || entityDetailDescription != nil
      if hasLocalContent {
        entityDetailMetaReady = true
      }
    }
    guard entityDetailNavKey == key else { return }
    if !mayUseServerNetwork || !isNetworkReachable || client == nil {
      if !reset {
        applyEntityDetailFromLocalCache(for: nav)
      }
      entityDetailMetaReady = true
      entityDetailLoading = false
      return
    }
    let hasLocalContent =
      !entityDetailBooks.isEmpty
      || !entityDetailAuthorStandaloneBooks.isEmpty
      || !entityDetailAuthorSeriesSections.isEmpty
      || entityDetailDescription != nil
    // Loading nur sichtbar, solange lokal noch nichts da ist (siehe Entity-Detail-Views).
    entityDetailLoading = !hasLocalContent
    defer {
      if entityDetailNavKey == key {
        entityDetailLoading = false
        entityDetailMetaReady = true
      }
    }
    guard let c = client, let lib = libraryForEntityDetail(for: nav) else {
      if entityDetailBooks.isEmpty {
        applyEntityDetailFromLocalCache(for: nav)
      }
      return
    }
    do {
      switch nav.kind {
      case .author:
        let detail = try await c.authorDetail(
          authorId: nav.entityId,
          libraryId: lib.id,
          includeItems: true,
          includeSeries: true
        )
        guard entityDetailNavKey == key else { return }
        entityDetailDescription = detail.description
        applyAuthorDetailBooksLayout(detail: detail)
        entityDetailUsesLibraryItemFilter = false
        persistAuthorDetail(detail, libraryId: lib.id)
      case .series:
        entityDetailDescription = nil
        if let cached = browseSeries.first(where: { $0.id == nav.entityId })?.books {
          let rows = cached
            .filter(isUsableEntityDetailCatalogRow)
            .filter { bookMatchesEntityDetailLibrary($0, libraryId: nav.libraryId) }
          if !rows.isEmpty {
            entityDetailBooks = entityDetailSortBooksBySeriesOrder(
              rows, seriesId: nav.entityId, seriesName: nav.title)
            entityDetailTotal = rows.count
            entityDetailUsesLibraryItemFilter = false
          } else {
            entityDetailUsesLibraryItemFilter = true
            try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: true, key: key)
          }
        } else {
          entityDetailUsesLibraryItemFilter = true
          try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: true, key: key)
        }
      case .narrator:
        entityDetailDescription = nil
        entityDetailUsesLibraryItemFilter = true
        try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: true, key: key)
      case .collection:
        entityDetailUsesLibraryItemFilter = false
        if !isNetworkReachable {
          applyCollectionDetailBooks(collectionId: nav.entityId)
          entityDetailDescription = collectionDescription(for: nav.entityId)
        } else {
          do {
            let detail = try await c.collectionDetail(collectionId: nav.entityId)
            guard entityDetailNavKey == key else { return }
            entityDetailDescription = detail.description
            applyCollectionDetailFromFetched(detail)
          } catch {
            if browseCollectionBooksById[nav.entityId] == nil {
              await loadBrowseCollections(force: true)
            }
            guard entityDetailNavKey == key else { return }
            applyCollectionDetailBooks(collectionId: nav.entityId)
            entityDetailDescription = collectionDescription(for: nav.entityId)
          }
        }
      case .genre:
        entityDetailDescription = nil
        entityDetailUsesLibraryItemFilter = true
        try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: true, key: key)
      case .tag:
        entityDetailDescription = nil
        entityDetailUsesLibraryItemFilter = true
        try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: true, key: key)
      }
    } catch {
      guard entityDetailNavKey == key else { return }
      applyEntityDetailFromLocalCache(for: nav)
      if entityDetailBooks.isEmpty {
        publishErrorUnlessBenignCancellation(error)
      }
    }
  }

  private func applyAuthorDetailBooksLayout(detail: ABSAuthorDetail) {
    let allItems = (detail.libraryItems ?? []).filter(\.isUsableAuthorDetailRow)
    var inSeriesIds = Set<String>()
    var sections: [EntityDetailAuthorSeriesSection] = []
    for series in detail.series ?? [] {
      let books = entityDetailSortBooksBySeriesOrder(
        (series.items ?? []).filter(\.isUsableAuthorDetailRow),
        seriesId: series.id,
        seriesName: series.name)
      guard !books.isEmpty else { continue }
      inSeriesIds.formUnion(books.map(\.id))
      sections.append(
        EntityDetailAuthorSeriesSection(id: series.id, name: series.name, books: books))
    }
    let standalone = entityDetailSortBooksBySeriesOrder(
      allItems.filter { !inSeriesIds.contains($0.id) })
    entityDetailAuthorSeriesSections = sections
    entityDetailAuthorStandaloneBooks = standalone
    entityDetailBooks = allItems
    entityDetailTotal = allItems.count
  }

  /// Sortiert nach Series-Sequence. Fehlen brauchbare Nummern, bleibt die Eingangsreihenfolge
  /// (Series-API / `LocalSeries.bookIds` sind bereits korrekt geordnet — Titel-Fallback würde sie zerstören).
  private func entityDetailSortBooksBySeriesOrder(
    _ books: [ABSBook], seriesId: String? = nil, seriesName: String? = nil
  ) -> [ABSBook] {
    guard books.count > 1 else { return books }
    let keyed = books.map { book -> (ABSBook, Double, String) in
      let key = entityDetailSeriesSortKey(for: book, seriesId: seriesId, seriesName: seriesName)
      return (book, key.number, key.text)
    }
    let sequencedCount = keyed.reduce(into: 0) { count, row in
      if row.1.isFinite { count += 1 }
    }
    // Ohne mindestens zwei echte Sequence-Nummern nicht umsortieren — sonst Alphabet statt Lesereihenfolge.
    guard sequencedCount >= 2 else { return books }
    return keyed.sorted { lhs, rhs in
      if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
      if lhs.2 != rhs.2 { return lhs.2.localizedStandardCompare(rhs.2) == .orderedAscending }
      return lhs.0.displayTitle.localizedStandardCompare(rhs.0.displayTitle) == .orderedAscending
    }.map(\.0)
  }

  private func entityDetailSeriesSortKey(
    for book: ABSBook, seriesId: String? = nil, seriesName: String? = nil
  ) -> (number: Double, text: String) {
    let allSeries = book.media.metadata.series ?? []
    let wantId = seriesId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let wantName = seriesName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    // Bücher können in mehreren Serien sein. Nie blind `.first` nehmen, wenn eine Ziel-Serie
    // vorgegeben ist — sonst sortiert die falsche Sequence die Lesereihenfolge kaputt.
    let series: ABSSeries?
    if !wantId.isEmpty || !wantName.isEmpty {
      if !wantId.isEmpty, let byId = allSeries.first(where: { $0.id == wantId }) {
        series = byId
      } else if !wantName.isEmpty,
        let byName = allSeries.first(where: {
          $0.name.localizedCaseInsensitiveCompare(wantName) == .orderedSame
        })
      {
        series = byName
      } else {
        return (.infinity, book.displayTitle)
      }
    } else {
      series = allSeries.first
    }
    guard let series else {
      return (.infinity, book.displayTitle)
    }
    let seq = series.sequence?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if let n = Self.parseSeriesSequenceNumber(seq) { return (n, seq) }
    if !seq.isEmpty { return (.infinity, seq) }
    return (.infinity, series.name)
  }

  /// `"1"`, `"1.5"`, `"01"`, optional mit Suffix — führende Zahl für Series-Sortierung.
  static func parseSeriesSequenceNumber(_ raw: String) -> Double? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let n = Double(trimmed) { return n }
    // z. B. "1.0 (ebook)" / "2a" → führende Zahl
    var num = ""
    var sawDot = false
    for ch in trimmed {
      if ch.isNumber {
        num.append(ch)
      } else if ch == ".", !sawDot, !num.isEmpty {
        num.append(ch)
        sawDot = true
      } else if num.isEmpty {
        continue
      } else {
        break
      }
    }
    if num.hasSuffix(".") { num.removeLast() }
    return Double(num)
  }

  private func reloadEntityDetailBooksViaLibraryFilter(
    for nav: BooksEntityDetailNav, reset: Bool, key: String
  ) async throws {
    guard let c = client, let lib = libraryForEntityDetail(for: nav) else { return }
    if reset {
      entityDetailPage = 0
      entityDetailBooks = []
      entityDetailTotal = 0
      entityDetailAuthorSeriesSections = []
      entityDetailAuthorStandaloneBooks = []
    } else {
      guard entityDetailTotal > 0, entityDetailBooks.count < entityDetailTotal else { return }
    }
    // Series-Filter: ABS unterstützt `sort=sequence` für die Lesereihenfolge — nicht Katalog-Titel.
    let ascending: Bool
    let sortKey: String
    if nav.kind == .series {
      ascending = true
      sortKey = "sequence"
    } else {
      ascending = catalogSortField == .random ? true : !catalogSortDescending
      sortKey = catalogSortField.apiSortParameter
    }
    let pageIndex = entityDetailPage
    let (page, _) = try await c.libraryItems(
      libraryId: lib.id,
      page: pageIndex,
      limit: Self.libraryCatalogPageLimit,
      sort: sortKey,
      ascending: ascending,
      minified: true,
      filter: nav.libraryFilter
    )
    guard entityDetailNavKey == key else { return }
    let rawRows = page.results.filter(isUsableEntityDetailCatalogRow)
    // Series: API liefert bereits Sequence-Order; clientseitige Sortierung nur wenn Sequences greifen,
    // sonst Eingangsreihenfolge behalten (siehe `entityDetailSortBooksBySeriesOrder`).
    let rows = nav.kind == .series
      ? entityDetailSortBooksBySeriesOrder(
        rawRows, seriesId: nav.entityId, seriesName: nav.title)
      : rawRows
    if reset || pageIndex == 0 {
      entityDetailBooks = rows
    } else {
      entityDetailBooks.append(contentsOf: rows)
    }
    entityDetailTotal = page.total
    entityDetailPage = page.page + 1
  }

  func loadMoreEntityDetailIfNeeded(nav: BooksEntityDetailNav, currentItemId: String?) async {
    guard entityDetailUsesLibraryItemFilter else { return }
    guard nav.id == entityDetailNavKey else { return }
    guard shouldPrefetchNextCatalogPage(currentItemId: currentItemId, in: entityDetailBooks, id: \.id) else {
      return
    }
    guard entityDetailBooks.count < entityDetailTotal else { return }
    let key = nav.id
    entityDetailLoading = true
    defer {
      if entityDetailNavKey == key {
        entityDetailLoading = false
      }
    }
    do {
      try await reloadEntityDetailBooksViaLibraryFilter(for: nav, reset: false, key: key)
    } catch {
      guard entityDetailNavKey == key else { return }
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func entityDetailCoverURL(for nav: BooksEntityDetailNav) -> URL? {
    switch nav.kind {
    case .author:
      return authorImageURL(authorId: nav.entityId)
    case .narrator, .genre, .tag, .collection:
      return nil
    case .series:
      if let first = entityDetailBooks.first {
        return coverURL(for: first.id)
      }
      return nil
    }
  }

  func applyTagFilter(tagName: String) {
    let name = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    applyCatalogFilter(
      Self.catalogFilterKey(group: "tags", value: name),
      summaryPrefix: String(localized: "Tag"),
      summaryDetail: name
    )
  }

  func applyGenreFilter(genreName: String) {
    let name = genreName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    applyCatalogFilter(
      Self.catalogFilterKey(group: "genres", value: name),
      summaryPrefix: String(localized: "Genre"),
      summaryDetail: name
    )
  }

  func clearCatalogFilter() {
    guard activeLibraryFilter != nil || libraryCatalogQuickFilter != nil else { return }
    requestLibraryCatalogScrollToTop()
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    libraryCatalogQuickFilter = nil
    booksBrowseSection = .books
    Task { await reloadLibrary(reset: true) }
  }

  var isLibraryCatalogFiltered: Bool {
    libraryCatalogQuickFilter != nil
      || !(activeLibraryFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
  }

  /// Suche nach freiem Autor-String (z. B. nur `authorName` ohne `authors`-IDs): Bücher-Tab.
  func openBooksSearchFromText(_ raw: String) {
    let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, q != "—" else { return }
    searchTask?.cancel()
    podcastLibrarySearchTask?.cancel()
    activeLibraryFilter = nil
    activeLibraryFilterSummary = nil
    searchText = q
    podcastLibrarySearchText = q
    mainTab = .search
    Task { await performSearch(query: q) }
    Task { await performPodcastLibrarySearch(query: q) }
  }

  /// Katalog durchsuchender Sprung: Podcast-Tab, passende Sendung wählen oder Suche nach Show.
  func openPodcastSearchFromText(_ raw: String) {
    let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty, q != "—", showPodcastsTab, selectedPodcastLibrary != nil else { return }
    podcastSearchTask?.cancel()
    podcastSearchText = ""
    navigateToMedia(.podcasts)
    Task { await navigatePodcastsToShowMatchingQuery(q) }
  }

  /// Folgen-Detail → Podcasts-Tab mit Episodenliste dieser Sendung (wie Strip-Auswahl).
  func openPodcastShowCatalog(showId: String) async {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty, showPodcastsTab, selectedPodcastLibrary != nil else { return }
    navigateToMedia(.podcasts)
    podcastCatalogStripSectionId = sid
    await selectPodcastShowFilter(sid)
  }

  private func navigatePodcastsToShowMatchingQuery(_ query: String) async {
    if podcastShows.isEmpty { await reloadPodcastShowsCatalog() }
    let folded = { (s: String) -> String in
      s.folding(options: .diacriticInsensitive, locale: .current).lowercased()
    }
    let ql = folded(query)
    if let show = podcastShows.first(where: {
      let t = folded($0.displayTitle)
      return t.contains(ql) || (!t.isEmpty && ql.contains(t))
    }) {
      await selectPodcastShowFilter(show.id)
      return
    }
    guard let c = client, let lib = podcastCatalogLibrary else {
      await selectPodcastShowFilter(nil)
      return
    }
    do {
      let res = try await c.search(libraryId: lib.id, query: query, limit: 32)
      let shows = res.podcastSearchShowLibraryItemsIncludingEpisodeMatches()
      if let first = shows.first {
        await selectPodcastShowFilter(first.id)
      } else {
        await selectPodcastShowFilter(nil)
      }
    } catch {
      publishErrorUnlessBenignCancellation(error)
      await selectPodcastShowFilter(nil)
    }
  }

  /// Lädt den zuletzt relevanten Fortschritt (`mediaProgress`) in den Player — pausiert (Hörbuch oder Podcast-Folge).
  /// Nutzt Authorize-Fortschritt; Katalog/Home dürfen parallel noch laden.
  func restoreLastPlayedOnLaunch() async {
    let sp = AppLog.launchSignposter.beginInterval("restorePlayback")
    defer { AppLog.launchSignposter.endInterval("restorePlayback", sp) }
    isRestoringLaunchPlayback = true
    defer {
      isRestoringLaunchPlayback = false
      if player.activeBook == nil {
        player.setMiniPlayerPlaceholder(false)
      }
    }
    // Offline-Home: `client` ist suspendiert (`prepareForOfflineHomeMode`), lokale Wiedergabe
    // braucht ihn trotzdem als Träger von baseURL/Token — kein Server-Request daran gebunden.
    guard let c = client ?? (offlineHomeUIActive ? clientForOfflineLocalPlayback() : nil) else {
      return
    }
    // Fortschritt kommt beim Offline-Kaltstart aus dem LocalStore — sonst gibt es nichts zu resumen.
    ensureLocalProgressLoaded()
    guard let progress = launchResumeProgress(), !progress.isFinished else {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
      return
    }
    let libraryItemId = progress.libraryItemId
    if let live = progressByItemId[progress.progressLookupKey], live.isFinished {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
      return
    }
    UserDefaults.standard.set(libraryItemId, forKey: Keys.lastPlayedItemId)
    let trimmedEp = (progress.episodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let epId: String? = trimmedEp.isEmpty ? nil : trimmedEp
    if player.activeBook?.id == libraryItemId, player.activePlaybackEpisodeId == epId {
      return
    }

    if let bareEpisode = ABSPodcastEpisodeListItem.forResumePlayback(
      progress: progress,
      libraryId: selectedPodcastLibrary?.id
    ) {
      // Der Fortschritt kennt keinen Titel: aus Download oder lokalem Katalog ergänzen,
      // sonst stünde beim Offline-Start nur der Ersatztitel im Player.
      let known =
        podcastEpisodeForDownloadedStorageId(podcastEpisodeOfflineStorageId(bareEpisode))
        ?? mergedLocalPodcastEpisodes().first { $0.canonicalDedupeKey == bareEpisode.canonicalDedupeKey }
      let episode = known?.preferringRicherMetadata(than: bareEpisode) ?? bareEpisode
      errorMessage = nil
      let resume = progressByItemId[episode.progressLookupKey]?.currentTime ?? progress.currentTime
      let stub = episode.playbackStubBook(libraryId: selectedPodcastLibrary?.id)
      let local = localDownloadRoot(for: podcastEpisodeOfflineStorageId(episode))
      // Offline nur resumen, was auch lokal liegt — sonst hängt der Player im Ladezustand.
      if local == nil, !mayUseServerNetwork || !isNetworkReachable { return }
      do {
        try await player.playBook(
          client: c,
          book: stub,
          resumeAt: resume,
          localDownloadRoot: local,
          episodeId: episode.episodeId,
          transcriptionLanguageOverride: podcastShowTranscriptionLanguage(for: episode.libraryItemId),
          autoPlay: false,
          attemptServerPlaySession: mayUseServerNetwork && isNetworkReachable
        )
      } catch {
        // Überholt vom Nutzer-Tap: der neue Titel hat den Key schon gesetzt — nicht löschen.
        if !AbstandErrorFilter.isBenignCancellation(error) {
          UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
        }
        publishErrorUnlessBenignCancellation(error)
      }
      return
    }

    let local = localDownloadRoot(for: libraryItemId)
    let resume = progress.currentTime
    do {
      let book: ABSBook
      if let root = local, let manifest = ABSDownloadManifest.load(from: root) {
        book = ABSBook.fromDownloadManifest(manifest)
      } else if mayUseServerNetwork, isNetworkReachable {
        book = try await c.item(id: libraryItemId, expanded: true)
      } else {
        return
      }
      // Während des Netzwerk-Abrufs hat der Nutzer evtl. schon selbst gestartet (Continue listening):
      // dann nicht mit dem alten, pausierten Stand darüberladen.
      guard player.activeBook == nil else { return }
      try await player.playBook(
        client: c,
        book: book,
        resumeAt: resume,
        localDownloadRoot: local,
        episodeId: nil,
        autoPlay: false,
        attemptServerPlaySession: mayUseServerNetwork && isNetworkReachable
      )
    } catch {
      if !AbstandErrorFilter.isBenignCancellation(error) {
        UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
      }
    }
  }

  private func cachedBookFallback(id: String) -> ABSBook? {
    let lookupId = normalizedStatsLibraryItemId(id)
    guard !lookupId.isEmpty else { return nil }
    if let book = allInMemoryBooksForIdLookup().first(where: { $0.id == lookupId }) { return book }
    if let book = podcastShows.first(where: { $0.id == lookupId }) { return book }
    if let book = podcastSearchBooks.first(where: { $0.id == lookupId }) { return book }
    if let episode = podcastEpisodes.first(where: { $0.libraryItemId == lookupId }) {
      return episode.playbackStubBook(libraryId: selectedPodcastLibrary?.id)
    }
    if let book = bookFromLocalStore(libraryItemId: lookupId) { return book }
    return nil
  }

  /// Podcast-Folge aus Stats-Session (Katalog-Treffer oder Stub aus Session-Feldern).
  func podcastEpisodeForStatsSession(_ session: ABSListeningStatsRecentSession) -> ABSPodcastEpisodeListItem? {
    guard session.isPodcastEpisodeSession else { return nil }
    let lid = normalizedStatsLibraryItemId(session.libraryItemId)
    let eid = session.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !lid.isEmpty, !eid.isEmpty else { return nil }

    func find(in list: [ABSPodcastEpisodeListItem]) -> ABSPodcastEpisodeListItem? {
      list.first { $0.libraryItemId == lid && $0.episodeId == eid }
    }
    if let hit = find(in: podcastEpisodes) ?? find(in: podcastFilteredEpisodes) {
      return hit
    }

    let showTitle: String = {
      if let show = podcastShows.first(where: { $0.id == lid }) {
        return show.displayTitle
      }
      if let show = podcastSearchBooks.first(where: { $0.id == lid }) {
        return show.displayTitle
      }
      let auth = session.displayAuthor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return auth.isEmpty ? "—" : auth
    }()
    let rawEpisodeTitle = session.displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let episodeTitle = rawEpisodeTitle.isEmpty ? String(localized: "Episode") : rawEpisodeTitle
    let author = session.displayAuthor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let authorLine = author.isEmpty ? showTitle : author
    return ABSPodcastEpisodeListItem(
      libraryItemId: lid,
      libraryId: selectedPodcastLibrary?.id,
      episodeId: eid,
      episodeTitle: episodeTitle,
      showTitle: showTitle,
      authorLine: authorLine,
      duration: 0,
      publishedAt: session.startedAt > 0 ? session.startedAt : nil
    )
  }

  /// Katalog-Treffer oder Stats-Metadaten-Stub für Anzeige/Navigation aus dem Stats-Tab.
  func bookForStatsNavigation(
    libraryItemId: String,
    metadata: ABSListeningStatsMetadata?
  ) -> ABSBook {
    let id = normalizedStatsLibraryItemId(libraryItemId)
    if !id.isEmpty, let cached = cachedBookFallback(id: id) {
      return cached
    }
    if !id.isEmpty, let metadata {
      return metadata.stubBook(libraryItemId: id)
    }
    let title = metadata?.displayTitle ?? "—"
    let author = metadata?.displayAuthorLine ?? "—"
    return ABSBook(
      id: id.isEmpty ? UUID().uuidString : id,
      libraryId: nil,
      media: ABSBookMedia(
        metadata: ABSBookMediaMetadata(offlineTitle: title, authorLine: author),
        duration: nil,
        numTracks: nil,
        chapters: nil,
        tracks: nil
      ),
      addedAt: nil,
      updatedAt: nil
    )
  }

  /// Sofort verfügbare Detaildaten ohne Netz: Detail-Cache, sonst Download-Manifest.
  func immediateBookDetail(id: String) -> ABSBook? {
    if let cached = cachedBookDetail(id: id) { return cached }
    guard let root = localDownloadRoot(for: id), let manifest = ABSDownloadManifest.load(from: root) else {
      return nil
    }
    return ABSBook.fromDownloadManifest(manifest)
  }

  func loadBookDetail(id: String) async -> ABSBook? {
    if let root = localDownloadRoot(for: id),
      let manifest = ABSDownloadManifest.load(from: root)
    {
      let fromManifest = ABSBook.fromDownloadManifest(manifest)
      let cachedDetail = cachedBookDetail(id: id)
      if !isNetworkReachable {
        return cachedDetail ?? fromManifest
      }
      guard let c = client else { return cachedDetail ?? fromManifest }
      if let expanded = try? await c.item(id: id, expanded: true) {
        let merged = expanded.mergingLocalDownloadPlayback(fromManifest)
        persistBookDetail(merged)
        return merged
      }
      return cachedDetail ?? fromManifest
    }
    guard let c = client else { return cachedBookDetail(id: id) ?? cachedBookFallback(id: id) }
    do {
      let expanded = try await c.item(id: id, expanded: true)
      persistBookDetail(expanded)
      return expanded
    } catch {
      return cachedBookDetail(id: id) ?? cachedBookFallback(id: id)
    }
  }

  // MARK: - Metadata Match (absorb-style)

  /// Verfügbare Metadaten-Provider (`GET /api/search/providers`).
  func loadMetadataProviders() async throws -> [ABSMetadataProvider] {
    guard let c = client else { throw ABSAPIError.emptyBody }
    let resp = try await c.metadataProviders()
    return resp.books
  }

  /// Online-Suche nach Metadaten-Treffern (`GET /api/search/books`).
  func searchMetadataBooks(title: String, author: String?, provider: String, region: String?) async throws -> [ABSMetadataMatch] {
    guard let c = client else { throw ABSAPIError.emptyBody }
    return try await c.searchBooks(title: title, author: author, provider: provider, region: region)
  }

  /// Wendet ausgewählte Match-Felder an (`PATCH /api/items/:id/media` + optional `POST /api/items/:id/cover`).
  /// Detail-Refresh übernimmt die aufrufende View per Sheet-`onDismiss` — hier kein `loadBookDetail`, um
  /// parallele SwiftData-Schreibvorgänge und doppelte Netzwerk-Loads zu vermeiden.
  @discardableResult
  /// - Returns: `nil` bei Erfolg, sonst Fehlertext für den Alert **im Sheet**. Bewusst kein globales
  ///   `errorMessage`: dessen Root-Alert (`MainRootView`) würde über den offenen Metadaten-Sheets
  ///   gleichzeitig mit dem Sheet-Alert präsentieren — UIKit bricht dann mit einer Alert-Assertion ab.
  func applyMetadataMatch(itemId: String, patch: ABSItemMediaMetadataPatch, coverURL: String?) async -> String? {
    guard let c = client else { return String(localized: "Not connected to the server.") }
    guard isNetworkReachable else { return String(localized: "No network connection.") }
    do {
      try await c.updateItemMedia(itemId: itemId, patch: patch, coverURL: coverURL)
      if let coverURL, !coverURL.isEmpty {
        clearCoverImageCache()
      }
      // Im Hintergrund: das Sheet soll direkt nach dem Speichern schließen, nicht auf den Reload warten.
      Task { await refreshEditedBookEverywhere(itemId: itemId) }
      return nil
    } catch {
      if AbstandErrorFilter.isBenignCancellation(error) { return nil }
      return error.localizedDescription
    }
  }

  /// Nach Metadaten-/Cover-Änderung: frischen Serverstand in alle geladenen Listen, Home-Regale und
  /// den lokalen Store übernehmen — sonst zeigen Karten bis zum nächsten Katalog-Reload Titel, Autor
  /// und Cover von vorher. Neues `updatedAt` erneuert zugleich den Cover-Cache-Key der Karten.
  func refreshEditedBookEverywhere(itemId: String) async {
    guard let c = client, let fresh = try? await c.item(id: itemId, expanded: true) else { return }
    applyUpdatedBookToLoadedLists(fresh)
    player.refreshActiveBookMetadata(fresh)
    persistBookDetail(fresh)
    if let store = currentLocalLibraryStore() {
      do { try await store.upsertBooks([fresh]) } catch {
        AppLog.library.warning("LocalStore upsertBooks failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func applyUpdatedBookToLoadedLists(_ fresh: ABSBook) {
    let id = fresh.id
    func patched(_ list: [ABSBook]) -> [ABSBook]? {
      guard let i = list.firstIndex(where: { $0.id == id }) else { return nil }
      var copy = list
      copy[i] = fresh
      return copy
    }
    if let l = patched(books) { books = l }
    if let l = patched(searchBooks) { searchBooks = l }
    if let l = patched(downloadedShelfBooks) { downloadedShelfBooks = l }
    if let l = patched(browseEbooks) { browseEbooks = l }
    if let l = patched(browseEbooksSupplementary) { browseEbooksSupplementary = l }
    if let l = patched(entityDetailBooks) { entityDetailBooks = l }
    if let l = patched(entityDetailAuthorStandaloneBooks) { entityDetailAuthorStandaloneBooks = l }
    if startShelves.contains(where: { $0.books.contains { $0.id == id } }) {
      startShelves = startShelves.map { section in
        guard let books = patched(section.books) else { return section }
        return ABSStartShelfSection(
          id: section.id,
          category: section.category,
          displayTitle: section.displayTitle,
          books: books,
          podcastEpisodes: section.podcastEpisodes,
          authors: section.authors,
          series: section.series
        )
      }
      recomputeStartBooksUnion(from: startShelves)
      persistHomeShelvesSnapshot()
    }
  }

  // MARK: - Audible chapters lookup (Audnexus via `/api/search/chapters`)

  /// Audible-Kapitel für eine ASIN abrufen (`GET /api/search/chapters?asin=&region=`).
  func searchAudibleChapters(asin: String, region: String) async throws -> ABSAudibleChaptersResponse {
    guard let c = client else { throw ABSAPIError.emptyBody }
    return try await c.searchChapters(asin: asin, region: region)
  }

  // MARK: - Cover online search & apply (`/api/search/covers`, `/api/items/:id/cover`)

  /// Online-Cover-Suche (`GET /api/search/covers?title=&author=&provider=`).
  func searchCoversOnline(title: String, author: String?, provider: String) async throws -> [String] {
    guard let c = client else { throw ABSAPIError.emptyBody }
    return try await c.searchCovers(title: title, author: author, provider: provider)
  }

  /// Serien-Vorschläge für Metadaten-Editor (`GET /api/libraries/:id/search` → `series`).
  func searchLibrarySeries(query: String, libraryId: String? = nil) async throws -> [ABSSearchSeriesRow] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 3 else { return [] }
    guard let c = client else { throw ABSAPIError.emptyBody }
    let resolvedLibraryId =
      libraryId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      ?? booksCatalogLibrary?.id
      ?? selectedBooksLibrary?.id
    guard let resolvedLibraryId, !resolvedLibraryId.isEmpty else { return [] }
    let res = try await c.search(libraryId: resolvedLibraryId, query: q, limit: 24)
    let needle = q.lowercased()
    var seen = Set<String>()
    var out: [ABSSearchSeriesRow] = []
    for row in res.series {
      let name = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      let key = name.lowercased()
      guard key.contains(needle), !seen.contains(key) else { continue }
      seen.insert(key)
      out.append(row)
      if out.count >= 12 { break }
    }
    return out
  }

  /// Setzt ein Cover per Remote-URL (`POST /api/items/:id/cover` mit `{ url }`) und aktualisiert das Detail.
  @discardableResult
  /// - Returns: `nil` bei Erfolg, sonst Fehlertext für den Sheet-Alert (kein globales `errorMessage`,
  ///   siehe `applyMetadataMatch`).
  func applyCoverURL(itemId: String, url: String) async -> String? {
    guard let c = client else { return String(localized: "Not connected to the server.") }
    guard isNetworkReachable else { return String(localized: "No network connection.") }
    do {
      try await c.applyCoverURL(itemId: itemId, url: url)
      // Cache löschen + Detail-Refresh, damit das neue Cover sofort erscheint.
      clearCoverImageCache()
      _ = await loadBookDetail(id: itemId)
      // Im Hintergrund: das Sheet soll direkt nach dem Speichern schließen, nicht auf den Reload warten.
      Task { await refreshEditedBookEverywhere(itemId: itemId) }
      return nil
    } catch {
      if AbstandErrorFilter.isBenignCancellation(error) { return nil }
      return error.localizedDescription
    }
  }

  /// Kapitel speichern (`POST /api/items/:id/chapters`) und Detail anschließend aktualisieren.
  /// Ist das Buch im Player geladen, werden dessen Kapitel sofort mitgezogen (Mini-/Vollplayer).
  /// - Returns: `nil` bei Erfolg, sonst Fehlertext für den Sheet-Alert (kein globales `errorMessage`,
  ///   siehe `applyMetadataMatch`).
  func applyItemChapters(itemId: String, chapters: [ABSItemChaptersPayload.Chapter]) async -> String? {
    guard let c = client else { return String(localized: "Not connected to the server.") }
    guard isNetworkReachable else { return String(localized: "No network connection.") }
    do {
      try await c.updateItemChapters(itemId: itemId, chapters: chapters)
      _ = await loadBookDetail(id: itemId)
      let absChapters = chapters.map {
        ABSChapter(id: $0.id, start: $0.start, end: $0.end, title: $0.title)
      }
      player.refreshActiveBookChapters(libraryItemId: itemId, chapters: absChapters)
      return nil
    } catch {
      if AbstandErrorFilter.isBenignCancellation(error) { return nil }
      return error.localizedDescription
    }
  }

  /// Sofort verfügbare, zuletzt geladene Detail-Antwort (Beschreibung, Kapitel, volle Tracks, …) — lässt
  /// `BookDetailView` beim Öffnen direkt mit vollen Metadaten starten, statt auf den Server-Refresh zu warten.
  func cachedBookDetail(id: String) -> ABSBook? {
    guard let context = currentLocalLibraryMainContext() else { return cachedBookFallback(id: id) }
    return LocalLibraryQueries.bookDetail(context: context, id: id) ?? cachedBookFallback(id: id)
  }

  /// Erweiterte Antwort im Hintergrund persistieren — Detail-View muss nicht auf den Schreibvorgang warten.
  func persistBookDetail(_ book: ABSBook) {
    guard let store = currentLocalLibraryStore() else { return }
    Task {
      do { try await store.upsertBookDetail(book) } catch {
        AppLog.library.warning("LocalStore upsertBookDetail failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Hör-Sitzungen zu einem **Hörbuch** (ohne Podcast-Folgen). Nutzt `GET /api/me/item/listening-sessions/:id`, mit Fallback auf die globale Liste (ältere Server, leere Antwort, oder Sessions nur per `bookId`/`mediaId` zuordenbar).
  func loadBookListeningSessions(
    libraryItemId: String,
    bookMediaId: String? = nil,
    maxPages: Int = 20
  ) async -> [ABSListeningSession] {
    let bid = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !bid.isEmpty else { return [] }
    let cached = cachedListeningSessions(libraryItemId: bid, episodeId: nil)
    guard let c = client, isNetworkReachable, mayUseServerNetwork else {
      return cached ?? []
    }
    let mediaKey = bookMediaId
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .flatMap { $0.isEmpty ? nil : $0 }

    func collectPaged(_ load: (Int) async throws -> ABSListeningSessionsPayload) async throws
      -> [ABSListeningSession]
    {
      var collected: [ABSListeningSession] = []
      collected.reserveCapacity(32)
      var page = 0
      while page < maxPages {
        let res = try await load(page)
        collected.append(contentsOf: res.sessions)
        page += 1
        if page >= res.numPages || res.sessions.isEmpty { break }
      }
      return collected
    }

    func legacy() async -> [ABSListeningSession] {
      await loadBookListeningSessionsLegacyFiltered(
        client: c, libraryItemId: bid, bookMediaId: mediaKey, maxPages: maxPages)
    }

    do {
      let rows = try await collectPaged { p in
        try await c.listeningSessionsForLibraryItem(
          libraryItemId: bid, episodeId: nil, itemsPerPage: 100, page: p)
      }
      let sorted: [ABSListeningSession]
      if !rows.isEmpty {
        sorted = rows.sorted { $0.startedAt > $1.startedAt }
      } else {
        sorted = await legacy()
      }
      persistListeningSessions(libraryItemId: bid, episodeId: nil, sessions: sorted)
      return sorted
    } catch {
      let legacyRows = await legacy()
      if !legacyRows.isEmpty {
        persistListeningSessions(libraryItemId: bid, episodeId: nil, sessions: legacyRows)
        return legacyRows
      }
      return cached ?? []
    }
  }

  private func loadBookListeningSessionsLegacyFiltered(
    client: ABSAPIClient,
    libraryItemId bid: String,
    bookMediaId: String?,
    maxPages: Int
  ) async -> [ABSListeningSession] {
    var collected: [ABSListeningSession] = []
    collected.reserveCapacity(32)
    var page = 0
    let mid = bookMediaId
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .flatMap { $0.isEmpty ? nil : $0 }
    while page < maxPages {
      do {
        let res = try await client.listeningSessionsMe(itemsPerPage: 100, page: page)
        let filtered = res.sessions.filter { s in
          let ep = s.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          guard ep.isEmpty else { return false }
          if s.libraryItemId == bid { return true }
          if let mid, let raw = s.bookId {
            let b = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !b.isEmpty, b == mid { return true }
          }
          return false
        }
        collected.append(contentsOf: filtered)
        page += 1
        if page >= res.numPages { break }
      } catch {
        break
      }
    }
    return collected.sorted { $0.startedAt > $1.startedAt }
  }

  /// Hör-Sitzungen zu **einer Podcast-Folge** (`libraryItemId` = Sendung, `episodeId` = Folge).

  /// Sofort verfügbare Episoden-/Show-Beschreibung aus der zuletzt gecachten Show-Detail-Antwort (`LocalBook.detailBlob`)
  /// — lässt `PodcastEpisodeDetailView` beim Öffnen direkt mit voller Beschreibung starten.
  func cachedPodcastEpisodeDetail(_ episode: ABSPodcastEpisodeListItem) -> ABSPodcastEpisodeExpandedDetail? {
    guard let context = currentLocalLibraryMainContext(),
      let show = LocalLibraryQueries.bookDetail(context: context, id: episode.libraryItemId)
    else { return nil }
    return Self.makePodcastEpisodeDetail(episode: episode, show: show)
  }

  static func makePodcastEpisodeDetail(
    episode: ABSPodcastEpisodeListItem, show: ABSBook
  ) -> ABSPodcastEpisodeExpandedDetail {
    let dto = show.media.podcastEpisodes?.first { $0.id == episode.episodeId }
    let showMeta = show.media.metadata
    return ABSPodcastEpisodeExpandedDetail(
      episode: episode,
      subtitle: dto?.subtitle,
      episodeDescriptionHTML: dto?.description,
      showDescriptionHTML: showMeta.descriptionPlain ?? showMeta.description,
      pubDate: dto?.pubDate,
      showGenres: showMeta.genres,
      showAuthors: showMeta.authors ?? []
    )
  }

  static func emptyPodcastEpisodeDetail(_ episode: ABSPodcastEpisodeListItem)
    -> ABSPodcastEpisodeExpandedDetail
  {
    ABSPodcastEpisodeExpandedDetail(
      episode: episode,
      subtitle: nil,
      episodeDescriptionHTML: nil,
      showDescriptionHTML: nil,
      pubDate: nil,
      showGenres: nil,
      showAuthors: []
    )
  }

  func requestPresentNowPlayingSheet() {
    nowPlayingSheetRequests.send(true)
  }

  func requestDismissNowPlayingSheet() {
    Self.debugLog.log("requestDismissNowPlayingSheet CALLED")
    if continuesAfterTitleEnd { return }
    nowPlayingSheetRequests.send(false)
  }

  /// Vom `FullScreenOverlayPresenter` nach abgeschlossener Dismiss-Animation gemeldet.
  func notifyNowPlayingSheetDismissCompleted() {
    nowPlayingSheetDismissCompleted.send()
  }

  /// Nach `play` / `playPodcastEpisode`: nur wenn online und Setting aktiv.
  private func presentNowPlayingSheetOnAutoPlayIfNeeded() {
    guard !offlineHomeUIActive, openPlayerWhenStartPlaying else { return }
    requestPresentNowPlayingSheet()
  }

  /// Sofort „Continue listening“ mit lokalem Fortschritt füllen; `loadStartDashboard()` gleicht später mit dem Server ab.
  private func applyOptimisticProgressOnly(_ p: ABSUserMediaProgress) {
    // Bewusst neu gestartet → Discard-Schutz aufheben.
    clearDiscardedProgressKey(p.progressLookupKey)
    progressByItemId[p.progressLookupKey] = p
  }

  /// Zeitpunkt einer lokalen Fortschrittszeile. Ohne Bewegung gilt der bisherige: Ein nur geladener Titel darf
  /// nicht neuer wirken als das, was inzwischen auf einem anderen Gerät gehört wurde.
  private func progressTimestamp(key: String, position: Double, keepsTimeWhenUnmoved: Bool) -> Int64 {
    let row = progressByItemId[key]
    let previous = row?.lastUpdate ?? 0
    if keepsTimeWhenUnmoved, let row, previous > 0, !row.isFinished, abs(row.currentTime - position) < 1 {
      return previous
    }
    return max(Int64(Date().timeIntervalSince1970 * 1000), previous + 1)
  }

  private func progressForOptimisticAudiobook(
    _ book: ABSBook, resumeAt: Double, keepsTimeWhenUnmoved: Bool = false
  ) -> ABSUserMediaProgress {
    let dur = max(book.media.duration ?? 0, resumeAt, 1)
    let progVal = dur > 0 ? min(1, max(0, resumeAt / dur)) : 0
    let lastUp = progressTimestamp(
      key: book.id, position: resumeAt, keepsTimeWhenUnmoved: keepsTimeWhenUnmoved)
    return ABSUserMediaProgress(
      mediaProgressServerId: progressByItemId[book.id]?.mediaProgressServerId,
      libraryItemId: book.id,
      episodeId: nil,
      duration: dur,
      progress: progVal,
      currentTime: resumeAt,
      isFinished: false,
      lastUpdate: lastUp,
      ebookProgress: progressByItemId[book.id]?.ebookProgress,
      ebookLocation: progressByItemId[book.id]?.ebookLocation
    )
  }

  private func progressForOptimisticPodcastEpisode(
    _ episode: ABSPodcastEpisodeListItem,
    resumeAt: Double,
    keepsTimeWhenUnmoved: Bool = false
  ) -> ABSUserMediaProgress {
    let dur = max(episode.duration, resumeAt, 1)
    let progVal = dur > 0 ? min(1, max(0, resumeAt / dur)) : 0
    let lastUp = progressTimestamp(
      key: episode.progressLookupKey, position: resumeAt, keepsTimeWhenUnmoved: keepsTimeWhenUnmoved)
    return ABSUserMediaProgress(
      mediaProgressServerId: progressByItemId[episode.progressLookupKey]?.mediaProgressServerId,
      libraryItemId: episode.libraryItemId,
      episodeId: episode.episodeId,
      duration: dur,
      progress: progVal,
      currentTime: resumeAt,
      isFinished: false,
      lastUpdate: lastUp
    )
  }

  private func mergeOptimisticAudiobookIntoContinueShelves(_ book: ABSBook) {
    if startShelves.isEmpty {
      startShelves = [
        makeContinueListeningShelf(
          id: "optimistic-continue-seed-book",
          books: [book],
          podcastEpisodes: []
        )
      ]
      return
    }
    guard let idx = startShelves.firstIndex(where: { isHomeContinueCategory($0.category) }) else { return }
    var newShelves = startShelves
    let shelf = newShelves[idx]
    var books = shelf.books.filter { $0.id != book.id }
    books.append(book)
    books.sort {
      (progressByItemId[$0.id]?.lastUpdate ?? 0) > (progressByItemId[$1.id]?.lastUpdate ?? 0)
    }
    newShelves[idx] = ABSStartShelfSection(
      id: shelf.id,
      category: shelf.category,
      displayTitle: shelf.displayTitle,
      books: books,
      podcastEpisodes: shelf.podcastEpisodes,
      authors: shelf.authors,
      series: shelf.series
    )
    startShelves = newShelves
  }

  private func mergeOptimisticPodcastEpisodeIntoContinueShelves(_ episode: ABSPodcastEpisodeListItem) {
    if startShelves.isEmpty {
      startShelves = [
        makeContinueListeningShelf(
          id: "optimistic-continue-seed-pod",
          books: [],
          podcastEpisodes: [episode]
        )
      ]
      return
    }
    guard let idx = startShelves.firstIndex(where: { isHomeContinueCategory($0.category) }) else { return }
    var newShelves = startShelves
    let shelf = newShelves[idx]
    var eps = shelf.podcastEpisodes.filter { $0.progressLookupKey != episode.progressLookupKey }
    eps.append(episode)
    eps = dedupePodcastEpisodesForHomeContinueList(eps)
    newShelves[idx] = ABSStartShelfSection(
      id: shelf.id,
      category: shelf.category,
      displayTitle: shelf.displayTitle,
      books: shelf.books,
      podcastEpisodes: eps,
      authors: shelf.authors,
      series: shelf.series
    )
    startShelves = newShelves
  }

  private func bumpOptimisticContinueListeningForAudiobook(_ book: ABSBook, resumeAt: Double) {
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    if !bookBelongsToActiveContinueListeningLibrary(book) {
      applyOptimisticProgressOnly(progressForOptimisticAudiobook(book, resumeAt: resumeAt))
      return
    }
    let p = progressForOptimisticAudiobook(book, resumeAt: resumeAt)
    progressByItemId[p.progressLookupKey] = p
    mergeOptimisticAudiobookIntoContinueShelves(book)
    recomputeStartBooksUnion(from: startShelves)
    applyContinueListeningFinishedFilter()
  }

  private func bumpOptimisticContinueListeningForPodcastEpisode(
    _ episode: ABSPodcastEpisodeListItem,
    resumeAt: Double
  ) {
    guard isStartCategoryEnabled(Self.homeContinueCategory) else { return }
    if !episodeBelongsToActiveContinueListeningLibrary(episode) {
      applyOptimisticProgressOnly(progressForOptimisticPodcastEpisode(episode, resumeAt: resumeAt))
      return
    }
    let p = progressForOptimisticPodcastEpisode(episode, resumeAt: resumeAt)
    progressByItemId[p.progressLookupKey] = p
    mergeOptimisticPodcastEpisodeIntoContinueShelves(episode)
    recomputeStartBooksUnion(from: startShelves)
    applyContinueListeningFinishedFilter()
  }

  /// Wie die Continue-Kandidaten: alle aktiven Bibliotheken, nicht nur die gerade gewählte.
  private func bookBelongsToActiveContinueListeningLibrary(_ book: ABSBook) -> Bool {
    guard let lid = book.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty else {
      return true
    }
    let active = activeBooksLibraryIdSet
    if !active.isEmpty { return active.contains(lid) }
    let selected = selectedBooksLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if selected.isEmpty { return true }
    return lid == selected
  }

  private func episodeBelongsToActiveContinueListeningLibrary(_ episode: ABSPodcastEpisodeListItem) -> Bool {
    guard let lid = episode.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty else {
      return true
    }
    let active = activePodcastLibraryIdSet
    if !active.isEmpty { return active.contains(lid) }
    let selected = selectedPodcastLibrary?.id.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if selected.isEmpty { return true }
    return lid == selected
  }

  func play(book: ABSBook, resumeAtOverride: Double? = nil, autoPlay: Bool = true) async {
    if autoPlay { playlists.noteStarted(key: book.id) }
    let localInfo = resolvedLocalDownloadForPlayback(book: book)
    let local = localInfo?.root
    if offlineHomeUIActive, local == nil {
      errorMessage = String(localized: "Download this title to play it offline.")
      return
    }
    guard let c = clientForOfflineLocalPlayback() else { return }
    isPreparingPlayback = true
    defer { isPreparingPlayback = false }
    errorMessage = nil
    let playbackItemId = localInfo?.libraryItemId ?? book.id
    let manifestEpisodeId = localInfo?.episodeId
    let progressKey: String = {
      if let ep = manifestEpisodeId, !ep.isEmpty { return "\(playbackItemId)-\(ep)" }
      return playbackItemId
    }()
    let (resume, restartFromBeginning) = resolvedPlaybackStart(
      progressKey: progressKey,
      resumeAtOverride: resumeAtOverride
    )
    if restartFromBeginning {
      await preparePlaybackRestartFromBeginning(
        libraryItemId: playbackItemId,
        episodeId: manifestEpisodeId,
        progressKey: progressKey
      )
    }
    do {
      var resolved = book
      if let root = local, let manifest = ABSDownloadManifest.load(from: root) {
        let fromManifest = ABSBook.fromDownloadManifest(manifest)
        // Download liegt vor: Metadaten nur kurz nachladen — schlechter Empfang darf den Start nicht blockieren.
        if mayUseServerNetwork, isNetworkReachable, !book.media.metadata.hasRichMetadata,
          let expanded = await AbstandDeadline.value(within: 2, { try? await c.item(id: playbackItemId, expanded: true) })
        {
          resolved = expanded.mergingLocalDownloadPlayback(fromManifest)
        } else {
          resolved = book.mergingLocalDownloadPlayback(fromManifest)
        }
      } else if mayUseServerNetwork, isNetworkReachable {
        let needsExpanded =
          local != nil
          || book.media.tracks == nil || book.media.tracks?.isEmpty == true
          || book.media.chapters == nil || book.media.chapters?.isEmpty == true
        if needsExpanded {
          do {
            resolved = try await c.item(id: playbackItemId, expanded: true)
          } catch {
            AppLog.playback.warning(
              "Server item resolve failed, keeping local fallback: \(error.localizedDescription, privacy: .public)"
            )
          }
        }
      }
      try await player.playBook(
        client: c,
        book: resolved,
        resumeAt: resume,
        localDownloadRoot: local,
        episodeId: manifestEpisodeId,
        autoPlay: autoPlay,
        attemptServerPlaySession: mayUseServerNetwork && isNetworkReachable,
        // Explizites Sprungziel (Session-/Lesezeichen-Sprung, Umschalten auf Download) gewinnt —
        // sonst nimmt der Player den neueren Stand von Gerät und Server und der Sprung verpufft.
        preferClientResumePosition: restartFromBeginning || resumeAtOverride != nil
      )
      UserDefaults.standard.set(resolved.id, forKey: Keys.lastPlayedItemId)
      if autoPlay {
        upNext.remove(id: progressKey)
        if let ep = manifestEpisodeId, !ep.isEmpty {
          let showLine = resolved.displayAuthors.trimmingCharacters(in: .whitespacesAndNewlines)
          let episode = ABSPodcastEpisodeListItem(
            libraryItemId: playbackItemId,
            libraryId: selectedPodcastLibrary?.id,
            episodeId: ep,
            episodeTitle: resolved.displayTitle,
            showTitle: showLine.isEmpty || showLine == "—" ? resolved.displayTitle : showLine,
            authorLine: resolved.displayAuthorsCardLine,
            duration: resolved.media.duration ?? 0,
            publishedAt: nil
          )
          bumpOptimisticContinueListeningForPodcastEpisode(episode, resumeAt: player.startPosition)
        } else {
          bumpOptimisticContinueListeningForAudiobook(resolved, resumeAt: player.startPosition)
        }
        presentNowPlayingSheetOnAutoPlayIfNeeded()
        if mayUseServerNetwork {
          Task { await loadStartDashboard() }
        }
      }
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func playPodcastEpisode(
    _ episode: ABSPodcastEpisodeListItem,
    autoPlay: Bool = true,
    resumeAtOverride: Double? = nil
  ) async {
    if autoPlay { playlists.noteStarted(key: episode.progressLookupKey) }
    let offlineKey = podcastEpisodeOfflineStorageId(episode)
    let local = localDownloadRoot(for: offlineKey)
    if offlineHomeUIActive, local == nil {
      errorMessage = String(localized: "Download this episode to play it offline.")
      return
    }
    guard let c = clientForOfflineLocalPlayback() else { return }
    isPreparingPlayback = true
    defer { isPreparingPlayback = false }
    errorMessage = nil
    let progressKey = episode.progressLookupKey
    let (resume, restartFromBeginning) = resolvedPlaybackStart(
      progressKey: progressKey,
      resumeAtOverride: resumeAtOverride
    )
    if restartFromBeginning {
      await preparePlaybackRestartFromBeginning(
        libraryItemId: episode.libraryItemId,
        episodeId: episode.episodeId,
        progressKey: progressKey
      )
    }
    let stub = episode.playbackStubBook(libraryId: selectedPodcastLibrary?.id)
    do {
      try await player.playBook(
        client: c,
        book: stub,
        resumeAt: resume,
        localDownloadRoot: local,
        episodeId: episode.episodeId,
        transcriptionLanguageOverride: podcastShowTranscriptionLanguage(for: episode.libraryItemId),
        autoPlay: autoPlay,
        attemptServerPlaySession: mayUseServerNetwork && isNetworkReachable,
        // Explizites Sprungziel (Session-/Lesezeichen-Sprung, Umschalten auf Download) gewinnt —
        // sonst nimmt der Player den neueren Stand von Gerät und Server und der Sprung verpufft.
        preferClientResumePosition: restartFromBeginning || resumeAtOverride != nil
      )
      UserDefaults.standard.set(stub.id, forKey: Keys.lastPlayedItemId)
      if autoPlay {
        upNext.remove(id: progressKey)
        bumpOptimisticContinueListeningForPodcastEpisode(episode, resumeAt: player.startPosition)
        presentNowPlayingSheetOnAutoPlayIfNeeded()
        if mayUseServerNetwork {
          Task { await loadStartDashboard() }
        }
      }
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Fertige Hörbücher / Podcast-Folgen aus `progressByItemId` (für Stats-Achievements).
  private func listeningAchievementFinishedCounts() -> (books: Int, episodes: Int) {
    ensureLocalProgressLoaded()
    var books = 0
    var episodes = 0
    for progress in progressByItemId.values where progress.isFinished {
      let ep = progress.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty {
        books += 1
      } else {
        episodes += 1
      }
    }
    return (books, episodes)
  }

  /// Beim Öffnen des Stats-Tabs: leere Platzhalter oder letzter SwiftData-Snapshot.
  func prepareListeningAchievementsForStatsTab() {
    listeningAchievementsRebuildTask?.cancel()
    guard let context = currentLocalLibraryMainContext() else {
      listeningAchievementsSnapshot = .empty
      return
    }
    listeningAchievementsSnapshot = LocalLibraryQueries.achievementsSnapshot(context: context) ?? .empty
  }

  /// Nach geladenen Stats: Level-Achievements im Hintergrund berechnen und cachen.
  func scheduleListeningAchievementsRebuild() {
    listeningAchievementsRebuildTask?.cancel()
    listeningAchievementsRebuildTask = Task { @MainActor [weak self] in
      guard let self else { return }
      guard !Task.isCancelled else { return }
      guard let stats = self.listeningStats else { return }
      let finished = self.listeningAchievementFinishedCounts()
      guard !Task.isCancelled else { return }
      let cal = Calendar(identifier: .gregorian)
      let snap = ListeningAchievementsSnapshot.make(
        stats: stats,
        calendar: cal,
        finishedBooks: finished.books,
        finishedEpisodes: finished.episodes
      )
      self.listeningAchievementsSnapshot = snap
      if let store = self.currentLocalLibraryStore() {
        Task.detached(priority: .utility) {
          do { try await store.replaceAchievementsSnapshot(snap) } catch {
            AppLog.library.warning("LocalStore replaceAchievementsSnapshot failed: \(error.localizedDescription, privacy: .public)")
          }
        }
      }
    }
  }

  /// Gespeicherter Stats-Stand eines Accounts: Achievements + Rohstatistik (Tageswerte für die Woche).
  struct CachedListeningStats: Sendable {
    let snapshot: ListeningAchievementsSnapshot?
    let stats: ABSListeningStatsResponse?
    let fetchedAt: Date?
  }

  /// Liest den Stats-Stand aus dem SwiftData-Store (Store-Actor) und dekodiert off-MainActor — kein Netz.
  nonisolated static func readCachedListeningStats(from store: LocalLibraryStore?) async -> CachedListeningStats? {
    guard let store else { return nil }
    let snapshot = await store.fetchAchievementsSnapshot()
    let raw = await store.fetchListeningStatsResponse()
    let stats = raw.flatMap { try? ABSListeningStatsResponse.decodeAPIPayload($0.data) }
    guard snapshot != nil || stats != nil else { return nil }
    return CachedListeningStats(snapshot: snapshot, stats: stats, fetchedAt: stats == nil ? nil : raw?.fetchedAt)
  }

  /// Gecachten Stats-Stand übernehmen — nur für den noch aktiven Account-Store und ohne frischere Werte zu
  /// überschreiben (Server-Ergebnis oder Rebuild kann schon da sein).
  func applyCachedListeningStats(_ cached: CachedListeningStats?, store: LocalLibraryStore?) {
    guard let cached, let store, currentLocalLibraryStore() === store else { return }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      if listeningAchievementsSnapshot.savedAt == nil, let snapshot = cached.snapshot {
        listeningAchievementsSnapshot = snapshot
      }
      if listeningStats == nil, let stats = cached.stats {
        serverListeningStats = stats
        listeningStatsFetchedAt = cached.fetchedAt
      }
    }
  }

  /// Home-Level-Zeile: gespeicherten Achievement-Snapshot sofort zeigen (SwiftData, kein Netz), Server-Stats
  /// erst verzögert und höchstens alle 15 min still auffrischen. Offline bleibt es beim letzten Stand.
  func refreshHomeListeningLevelsIfStale() async {
    if listeningAchievementsSnapshot.savedAt == nil, let context = currentLocalLibraryMainContext(),
      let cached = LocalLibraryQueries.achievementsSnapshot(context: context)
    {
      listeningAchievementsSnapshot = cached
    }
    // Rohdaten (Tageswerte) für die Wochenspalten der Home-Karte ebenfalls aus dem Cache — Fallback,
    // falls der Kaltstart-Restore sie nicht schon gesetzt hat.
    if listeningStats == nil, let store = currentLocalLibraryStore() {
      applyCachedListeningStats(await Self.readCachedListeningStats(from: store), store: store)
    }
    guard !offlineHomeUIActive else { return }
    let minInterval: TimeInterval = 15 * 60
    if let last = lastHomeListeningStatsRefreshAttempt, Date().timeIntervalSince(last) < minInterval {
      return
    }
    // Start nicht ausbremsen: erst nach dem ersten Home-Render ans Netz.
    try? await Task.sleep(for: .seconds(3))
    guard !Task.isCancelled, !listeningStatsLoading, !offlineHomeUIActive else { return }
    lastHomeListeningStatsRefreshAttempt = Date()
    await loadListeningStats(surfacesErrors: false)
  }

  /// `surfacesErrors: false` — Hintergrund-Auffrischung (Home): weder `errorMessage` leeren noch Fehler zeigen.
  func loadListeningStats(surfacesErrors: Bool = true) async {
    listeningStatsLoading = true
    defer { listeningStatsLoading = false }
    ensureLocalProgressLoaded()

    // Zuerst Cache — Stats-Tab sofort aufbauen, Netzwerk danach.
    if listeningStats == nil, let store = currentLocalLibraryStore(),
      let cachedResponse = await store.fetchListeningStatsResponse(),
      let cached = try? ABSListeningStatsResponse.decodeAPIPayload(cachedResponse.data)
    {
      serverListeningStats = cached
      listeningStatsFetchedAt = cachedResponse.fetchedAt
    }

    guard let c = client else {
      scheduleListeningAchievementsRebuild()
      return
    }

    if !isNetworkReachable {
      scheduleListeningAchievementsRebuild()
      return
    }

    if surfacesErrors { errorMessage = nil }
    // Account vor dem Request festhalten: eine späte Antwort darf nach einem Wechsel weder die
    // Anzeige noch den SwiftData-Store des neuen Accounts befüllen.
    let epoch = accountSessionEpoch
    let storeAtRequest = currentLocalLibraryStore()
    let listeningKey = offlineListeningStorageKey()
    let sentWhenRequested = Self.loadOfflineListeningLog(storageKey: listeningKey).sentSecondsById
    do {
      let result = try await c.listeningStats()
      guard epoch == accountSessionEpoch else { return }
      mutateOfflineListeningLog(storageKey: listeningKey, refreshesDisplay: false) {
        $0.markCounted(sentWhenRequested: sentWhenRequested)
        $0.prune()
      }
      serverListeningStats = result.stats
      listeningStatsFetchedAt = Date()
      if let store = storeAtRequest {
        do { try await store.replaceListeningStatsResponse(rawData: result.rawData) } catch {
          AppLog.library.warning("LocalStore replaceListeningStatsResponse failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      scheduleListeningAchievementsRebuild()
    } catch {
      if listeningStats == nil, let store = currentLocalLibraryStore(),
        let cachedResponse = await store.fetchListeningStatsResponse(),
        let cached = try? ABSListeningStatsResponse.decodeAPIPayload(cachedResponse.data)
      {
        serverListeningStats = cached
        listeningStatsFetchedAt = cachedResponse.fetchedAt
      }
      if listeningStats == nil {
        if surfacesErrors { publishErrorUnlessBenignCancellation(error) }
      } else {
        scheduleListeningAchievementsRebuild()
      }
    }
  }

  /// Wiedergabe beenden. `idlePlaceholder: false` entfernt die Mini-Player-Leiste vollständig (z. B. nach „Fertig“).
  func dismissPlayer(idlePlaceholder: Bool = true) async {
    Self.debugLog.log("dismissPlayer START idlePlaceholder=\(idlePlaceholder) activeBook=\(player.activeBook?.id ?? "nil") episodes=\(podcastEpisodes.count) chromeVisible=\(floatingChrome.gate.chromeVisible)")
    await player.closeSessionIfNeeded()
    await pushPendingEbookProgressSyncIfSafe()
    player.tearDownPlayer()
    // Gate + Inset sofort synchron leeren — tearDownPlayer setzt activeBook=nil, aber
    // floatingChrome wird sonst erst im nächsten Runloop-Tick via Combine-Sink aktualisiert.
    // In diesem stale-chrome Fenster (chromeVisible=true bei activeBook=nil) entsteht die
    // White-View beim Podcast „Fertig"-Flow.
    floatingChrome.syncChrome()
    player.setMiniPlayerPlaceholder(idlePlaceholder)
    // Floating-Bar-Visibility synchron nach dem Placeholder-Update aktualisieren.
    floatingChrome.syncChrome()
    Self.debugLog.log("dismissPlayer END activeBook=\(player.activeBook?.id ?? "nil") episodes=\(podcastEpisodes.count) chromeVisible=\(floatingChrome.gate.chromeVisible) inset=\(nowPlayingAccessoryScrollBottomInset)")
  }

  /// Hörbuch bis zum Ende gehört: lokal fertig (Offline) bzw. inkl. Server-Sync.
  private func handleAudiobookPlaybackCompleted() async {
    guard let book = player.activeBook, player.activePlaybackEpisodeId == nil else { return }
    let bookId = book.id
    await withPlaybackCompletionBackgroundTask {
      let sleepTimer = player.sleepTimerSnapshot()
      await markFinished(bookId: bookId)
      await continueListening(after: .book(book), sleepTimer: sleepTimer)
    }
  }

  /// Weiter mit Warteschlange, Playlist oder Automatik. Ein Kapitel-Sleep-Timer endet mit dem Titel,
  /// ein Zeit-Timer läuft weiter.
  private func continueListening(
    after finished: UpcomingTitle, sleepTimer: PlaybackController.SleepTimerSnapshot?
  ) async {
    if sleepTimer?.chapterTarget != nil { return }
    // Inzwischen etwas anderes gestartet: nicht dazwischenfunken.
    guard player.activeBook == nil else { return }
    guard await startUpcomingTitle(after: finished), let sleepTimer else { return }
    player.restoreSleepTimer(sleepTimer)
  }

  /// Podcast-Folge bis zum Ende gehört: lokal fertig (Offline) bzw. inkl. Server-Sync.
  private func handlePodcastEpisodePlaybackCompleted() async {
    Self.debugLog.log("handlePodcastEpisodePlaybackCompleted CALLED episodeId=\(player.activePlaybackEpisodeId ?? "nil") activeBook=\(player.activeBook?.id ?? "nil")")
    guard player.activePlaybackEpisodeId != nil,
      let episode = podcastEpisodeForActivePlayback()
    else {
      Self.debugLog.log("handlePodcastEpisodePlaybackCompleted GUARD FAILED — no active episode")
      return
    }
    await withPlaybackCompletionBackgroundTask {
      let sleepTimer = player.sleepTimerSnapshot()
      await markPodcastEpisodeFinished(episode)
      await continueListening(after: .episode(episode), sleepTimer: sleepTimer)
    }
  }

  private func wasCurrentPlaybackForBook(_ bookId: String) -> Bool {
    player.activeBook?.id == bookId && player.activePlaybackEpisodeId == nil
  }

  /// Lokale Dateien entfernen, wenn „Download nach Fertigstellung löschen“ aktiv ist.
  private func removeLocalDownloadIfFinishedSetting(bookId: String) {
    guard smartDownloadRemoveWhenFinished, downloadedItemIds.contains(bookId) else { return }
    removeLocalDownload(bookId: bookId)
    refreshDownloadedShelfFromManifests()
  }

  /// Aktuelle Position + ggf. Hörzeit lokal sichern (wie Pause / Offline-Modus betreten).
  private func flushActivePlaybackBeforeLocalProgressWrite() async {
    guard player.activeBook != nil else { return }
    recordActivePlaybackProgressLocally(markPendingServerSync: true)
    await player.flushPendingPlaySessionSync()
  }

  private func finishMarkFinishedLocally(
    downloadRemovalStorageId: String,
    wasPlaying: Bool,
    clearLastPlayedIfBookId: String?
  ) async {
    if wasPlaying {
      await dismissPlayer(idlePlaceholder: false)
    }
    requestDismissNowPlayingSheet()
    // Argumente direkt in der Autoclosure — bei abgeschaltetem Sammeln kostet der Aufruf nichts.
    Self.debugLog.log("finishMarkFinishedLocally AFTER dismiss wasPlaying=\(wasPlaying) episodes=\(self.podcastEpisodes.count) filtered=\(self.podcastFilteredEpisodes.count) chromeVisible=\(self.floatingChrome.gate.chromeVisible) inset=\(self.nowPlayingAccessoryScrollBottomInset) activeBook=\(self.player.activeBook?.id ?? "nil")")
    if let bid = clearLastPlayedIfBookId,
      UserDefaults.standard.string(forKey: Keys.lastPlayedItemId) == bid
    {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
    }
    removeLocalDownloadIfFinishedSetting(bookId: downloadRemovalStorageId)
    await refreshStartDashboardIfNeeded()
  }

  func markFinished(bookId: String) async {
    ensureLocalProgressLoaded()
    let wasCurrentPlayback = wasCurrentPlaybackForBook(bookId)
    if wasCurrentPlayback {
      await flushActivePlaybackBeforeLocalProgressWrite()
    }
    applyLocalMarkFinished(libraryItemId: bookId, episodeId: nil)
    patchBooksCatalogAfterAudiobookProgressChange(bookId: bookId, finished: true)
    pendingLocalProgressSyncKeys.insert(bookId)
    syncContinueListeningShelvesWithProgress()
    if defersProgressSyncToServer {
      persistHomeShelvesSnapshot()
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: bookId,
        wasPlaying: wasCurrentPlayback,
        clearLastPlayedIfBookId: bookId
      )
      return
    }
    restoreServerClientIfNeeded()
    guard let c = client else {
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: bookId,
        wasPlaying: wasCurrentPlayback,
        clearLastPlayedIfBookId: bookId
      )
      return
    }
    let epoch = accountSessionEpoch
    do {
      if wasCurrentPlayback {
        // Play-Session VOR dem PATCH schließen: `closeSessionIfNeeded` schickt einen letzten
        // `syncPlaySession(currentTime:)` + `closePlaySession` — liefe das erst nach
        // `markFinished` (wie früher via `finishMarkFinishedLocally`), würde der Server den
        // Media-Progress wieder mit currentTime < duration überschreiben und `isFinished`
        // zurücksetzen (Folge/Buch taucht nach Reload wieder als „neu"/angefangen auf).
        await dismissPlayer(idlePlaceholder: false)
        requestDismissNowPlayingSheet()
      }
      try await c.markFinished(libraryItemId: bookId)
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeUser(auth.user)
      clearLocallyFinishedProgressKey(bookId)
      pendingLocalProgressSyncKeys.remove(bookId)
      reconcileProgressAfterMarkFinished(libraryItemId: bookId, episodeId: nil)
      syncContinueListeningShelvesWithProgress()
      persistHomeShelvesSnapshot()
      if needsFullLibraryReloadAfterAudiobookProgressChange(bookId: bookId, finished: true) {
        await reloadLibrary(reset: true)
      }
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: bookId,
        wasPlaying: wasCurrentPlayback,
        clearLastPlayedIfBookId: bookId
      )
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func markUnfinished(bookId: String) async {
    await applyMarkUnfinished(
      libraryItemId: bookId,
      episodeId: nil,
      patchCatalog: { [weak self] in
        self?.patchBooksCatalogAfterAudiobookProgressChange(bookId: bookId, finished: false)
      },
      reloadLibraryIfNeeded: { [weak self] in
        guard let self else { return }
        if self.needsFullLibraryReloadAfterAudiobookProgressChange(bookId: bookId, finished: false) {
          await self.reloadLibrary(reset: true)
        }
      }
    )
  }

  func markPodcastEpisodeUnfinished(_ episode: ABSPodcastEpisodeListItem) async {
    await applyMarkUnfinished(
      libraryItemId: episode.libraryItemId,
      episodeId: episode.episodeId,
      patchCatalog: { },
      reloadLibraryIfNeeded: { [weak self] in
        guard let self else { return }
        if self.mainTab == .podcasts {
          await self.reloadPodcastLibrary(reset: true)
        }
      }
    )
  }

  /// Gemeinsamer Rumpf für „Mark as not finished" (Hörbücher & Podcast-Folgen).
  /// `patchCatalog` wird nach `patchProgress` (vor `authorize`) aufgerufen, `reloadLibraryIfNeeded`
  /// nach `authorize` (awaited).
  private func applyMarkUnfinished(
    libraryItemId: String,
    episodeId: String?,
    patchCatalog: @escaping () -> Void,
    reloadLibraryIfNeeded: @escaping () async -> Void
  ) async {
    ensureLocalProgressLoaded()
    let key: String = {
      let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return ep.isEmpty ? libraryItemId : "\(libraryItemId)-\(ep)"
    }()
    applyLocalMarkUnfinished(libraryItemId: libraryItemId, episodeId: episodeId)
    pendingLocalProgressSyncKeys.insert(key)
    syncContinueListeningShelvesWithProgress()
    if defersProgressSyncToServer {
      await refreshStartDashboardIfNeeded()
      return
    }
    restoreServerClientIfNeeded()
    guard let c = client else {
      await refreshStartDashboardIfNeeded()
      return
    }
    let epoch = accountSessionEpoch
    do {
      try await c.patchProgress(
        libraryItemId: libraryItemId,
        episodeId: episodeId,
        patch: ABSProgressPatch(currentTime: nil, duration: nil, progress: nil, isFinished: false)
      )
      patchCatalog()
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeSession(auth)
      pendingLocalProgressSyncKeys.remove(key)
      syncContinueListeningShelvesWithProgress()
      await reloadLibraryIfNeeded()
      await refreshStartDashboardIfNeeded()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Hörbuch: Fortschritt UND Hör-Sitzungen vollständig löschen (`DELETE /api/me/progress/:id`
  /// + `DELETE /api/sessions/:id` je Sitzung). Läuft der Titel gerade, wird die Wiedergabe
  /// beendet — sonst legt der nächste Play-Session-Sync sofort wieder einen 0%-Progress an
  /// („Reset wirkt erst beim zweiten Mal").
  func discardBookProgress(bookId: String) async {
    guard let c = client else { return }
    let epoch = accountSessionEpoch
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    guard let row = progressByItemId[bookId] else { return }
    let playing = player.activeBook?.id == bookId && player.activePlaybackEpisodeId == nil
    let preferredDeleteIds = [
      row.mediaProgressServerId,
      row.idForMediaProgressDeleteRequest,
      bookId,
    ].compactMap { $0 }
    markProgressKeyDiscarded(bookId)
    suppressedContinueListeningKeys.insert(bookId)
    progressByItemId.removeValue(forKey: bookId)
    pendingLocalProgressSyncKeys.remove(bookId)
    clearLocallyFinishedProgressKey(bookId)
    if UserDefaults.standard.string(forKey: Keys.lastPlayedItemId) == bookId {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
    }
    removeAudiobookFromContinueListeningShelves(bookId: bookId)
    syncContinueListeningShelvesWithProgress()
    await persistProgressToLocalStoreNow()
    persistHomeShelvesSnapshot()
    patchBooksCatalogAfterAudiobookProgressDiscard(bookId: bookId)
    do {
      if playing {
        // Wiedergabe VOR dem Löschen beenden: schließt die offene Play-Session — sonst
        // erzeugt deren nächster `syncPlaySession(currentTime:)` den Media-Progress direkt neu.
        await dismissPlayer(idlePlaceholder: false)
        requestDismissNowPlayingSheet()
      }
      clearPendingOfflineListeningSeconds(progressKey: bookId)
      await deleteAllListeningSessions(client: c, libraryItemId: bookId, episodeId: nil)
      try await c.deleteMediaProgressForLibraryItem(
        libraryItemId: bookId,
        episodeId: nil,
        preferredRowIds: preferredDeleteIds
      )
      progressByItemId.removeValue(forKey: bookId)
      removeAudiobookFromContinueListeningShelves(bookId: bookId)
      syncContinueListeningShelvesWithProgress()
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeSession(auth)
      // Stale authorize darf den Key nicht zurückbringen — Discard-Set filtert in applyUserProgress.
      progressByItemId.removeValue(forKey: bookId)
      removeAudiobookFromContinueListeningShelves(bookId: bookId)
      syncContinueListeningShelvesWithProgress()
      await persistProgressToLocalStoreNow()
      persistHomeShelvesSnapshot()
      if needsFullLibraryReloadAfterAudiobookProgressDiscard(bookId: bookId) {
        await reloadLibrary(reset: true)
      }
      await refreshStartDashboardIfNeeded()

      // Wenn der Server den Eintrag noch hat: einmal mit frischer UUID nachlöschen.
      let verified = try await verifyProgressDiscardedOnServer(
        client: c,
        progressKey: bookId,
        libraryItemId: bookId,
        episodeId: nil,
        mediaProgress: auth.user.mediaProgress
      )
      if !verified {
        clearDiscardedProgressKey(bookId)
        let fresh = try? await c.authorize()
        guard accountSessionEpoch == epoch, client === c else { return }
        if let fresh, isAuthorizeResponseCurrent(fresh.user, epoch: epoch, client: c) {
          applyAuthorizeSession(fresh)
        } else {
          applyUserProgress(auth.user.mediaProgress)
        }
        errorMessage = String(localized: "Could not reset progress on the server.")
        suppressedContinueListeningKeys.remove(bookId)
        await persistProgressToLocalStoreNow()
        persistHomeShelvesSnapshot()
        return
      }
      progressByItemId.removeValue(forKey: bookId)
      await persistProgressToLocalStoreNow()
      persistHomeShelvesSnapshot()
      suppressedContinueListeningKeys.remove(bookId)
    } catch {
      // Discard-Schutz aufheben — sonst bleibt der Server-Stand lokal dauerhaft unsichtbar.
      clearDiscardedProgressKey(bookId)
      suppressedContinueListeningKeys.remove(bookId)
      if let auth = try? await c.authorize(), isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) {
        applyAuthorizeSession(auth)
      }
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func markPodcastEpisodeFinished(_ episode: ABSPodcastEpisodeListItem) async {
    // Argumente direkt in der Autoclosure — bei abgeschaltetem Sammeln kostet der Aufruf nichts.
    Self.debugLog.log("markPodcastEpisodeFinished START wasPlaying=\(self.player.activeBook?.id == episode.libraryItemId && self.player.activePlaybackEpisodeId == episode.episodeId) episodes=\(self.podcastEpisodes.count) filtered=\(self.podcastFilteredEpisodes.count) tab=\(String(describing: self.mainTab)) chromeVisible=\(self.floatingChrome.gate.chromeVisible) inset=\(self.nowPlayingAccessoryScrollBottomInset)")
    ensureLocalProgressLoaded()
    let wasPlaying =
      player.activeBook?.id == episode.libraryItemId && player.activePlaybackEpisodeId == episode.episodeId
    if wasPlaying {
      await flushActivePlaybackBeforeLocalProgressWrite()
    }
    let storageId = podcastEpisodeOfflineStorageId(episode)
    applyLocalMarkFinished(libraryItemId: episode.libraryItemId, episodeId: episode.episodeId)
    pendingLocalProgressSyncKeys.insert(episode.progressLookupKey)
    syncContinueListeningShelvesWithProgress()
    // „New“-Feed sofort erleichtern (nicht erst beim nächsten Listen-Refresh) — Sendungs-Listen
    // bleiben unangetastet, dort steht die Folge wie bei Hörbüchern mit Häkchen weiter drin.
    removeFinishedPodcastEpisodeFromNewFeed(episode)
    if defersProgressSyncToServer {
      // Gerät gesperrt / kein Netz: New-Feed wurde lokal um die fertige Folge erleichtert;
      // beim nächsten Vordergrund-Wechsel Liste nachladen (sonst bleibt sie u. U. leer) und
      // Server-Sync durchführen. Siehe `applyPendingPodcastRefreshIfNeeded()`.
      pendingPodcastRefreshOnResume = true
      persistHomeShelvesSnapshot()
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: storageId,
        wasPlaying: wasPlaying,
        clearLastPlayedIfBookId: nil
      )
      return
    }
    restoreServerClientIfNeeded()
    guard let c = client else {
      persistHomeShelvesSnapshot()
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: storageId,
        wasPlaying: wasPlaying,
        clearLastPlayedIfBookId: nil
      )
      return
    }
    let epoch = accountSessionEpoch
    do {
      if wasPlaying {
        // Play-Session VOR dem PATCH schließen — sonst überschreibt der Session-Sync/-Close
        // aus `dismissPlayer` (bisher erst nach der Server-Antwort in
        // `finishMarkFinishedLocally`) den frisch gesetzten `isFinished`-Status auf dem Server
        // wieder mit currentTime < duration, und die Folge bleibt in „New".
        await dismissPlayer(idlePlaceholder: false)
        requestDismissNowPlayingSheet()
      }
      try await c.markFinished(libraryItemId: episode.libraryItemId, episodeId: episode.episodeId)
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeUser(auth.user)
      clearLocallyFinishedProgressKey(episode.progressLookupKey)
      pendingLocalProgressSyncKeys.remove(episode.progressLookupKey)
      reconcileProgressAfterMarkFinished(
        libraryItemId: episode.libraryItemId, episodeId: episode.episodeId)
      syncContinueListeningShelvesWithProgress()
      persistHomeShelvesSnapshot()
      await finishMarkFinishedLocally(
        downloadRemovalStorageId: storageId,
        wasPlaying: wasPlaying,
        clearLastPlayedIfBookId: nil
      )
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Podcast-Folge: Fortschritt UND Hör-Sitzungen vollständig löschen (wie beim Hörbuch).
  func discardPodcastEpisodeProgress(_ episode: ABSPodcastEpisodeListItem) async {
    guard let c = client else { return }
    let epoch = accountSessionEpoch
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    let key = episode.progressLookupKey
    let legacyKey = "\(episode.libraryItemId)/ep/\(episode.episodeId)"
    guard let row = progressByItemId[key] ?? progressByItemId[legacyKey]
    else { return }
    let playing =
      player.activeBook?.id == episode.libraryItemId && player.activePlaybackEpisodeId == episode.episodeId
    let preferredDeleteIds = [
      row.mediaProgressServerId,
      row.idForMediaProgressDeleteRequest,
      key,
      "\(episode.libraryItemId)-\(episode.episodeId)",
    ].compactMap { $0 }
    markProgressKeyDiscarded(key)
    markProgressKeyDiscarded(legacyKey)
    suppressedContinueListeningKeys.insert(key)
    purgeLocalProgressForPodcastEpisode(episode)
    removePodcastEpisodeFromContinueListeningShelves(episode)
    syncContinueListeningShelvesWithProgress()
    await persistProgressToLocalStoreNow()
    persistHomeShelvesSnapshot()
    do {
      if playing {
        // Wiedergabe VOR dem Löschen beenden: schließt die offene Play-Session — sonst
        // erzeugt deren nächster `syncPlaySession(currentTime:)` den Media-Progress direkt neu.
        await dismissPlayer(idlePlaceholder: false)
        requestDismissNowPlayingSheet()
      }
      clearPendingOfflineListeningSeconds(progressKey: key)
      await deleteAllListeningSessions(
        client: c, libraryItemId: episode.libraryItemId, episodeId: episode.episodeId)
      try await c.deleteMediaProgressForLibraryItem(
        libraryItemId: episode.libraryItemId,
        episodeId: episode.episodeId,
        preferredRowIds: preferredDeleteIds
      )
      purgeLocalProgressForPodcastEpisode(episode)
      removePodcastEpisodeFromContinueListeningShelves(episode)
      syncContinueListeningShelvesWithProgress()
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeSession(auth)
      purgeLocalProgressForPodcastEpisode(episode)
      removePodcastEpisodeFromContinueListeningShelves(episode)
      syncContinueListeningShelvesWithProgress()
      await persistProgressToLocalStoreNow()
      persistHomeShelvesSnapshot()
      await refreshStartDashboardIfNeeded()

      let verified = try await verifyProgressDiscardedOnServer(
        client: c,
        progressKey: key,
        libraryItemId: episode.libraryItemId,
        episodeId: episode.episodeId,
        mediaProgress: auth.user.mediaProgress
      )
      if !verified {
        clearDiscardedProgressKey(key)
        clearDiscardedProgressKey(legacyKey)
        let fresh = try? await c.authorize()
        guard accountSessionEpoch == epoch, client === c else { return }
        if let fresh, isAuthorizeResponseCurrent(fresh.user, epoch: epoch, client: c) {
          applyAuthorizeSession(fresh)
        } else {
          applyUserProgress(auth.user.mediaProgress)
        }
        errorMessage = String(localized: "Could not reset progress on the server.")
        suppressedContinueListeningKeys.remove(key)
        await persistProgressToLocalStoreNow()
        persistHomeShelvesSnapshot()
        return
      }
      clearDiscardedProgressKey(legacyKey)
      purgeLocalProgressForPodcastEpisode(episode)
      await persistProgressToLocalStoreNow()
      persistHomeShelvesSnapshot()
      suppressedContinueListeningKeys.remove(key)
    } catch {
      clearDiscardedProgressKey(key)
      clearDiscardedProgressKey(legacyKey)
      suppressedContinueListeningKeys.remove(key)
      if let auth = try? await c.authorize(), isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) {
        applyAuthorizeSession(auth)
      }
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Nach Reset: prüfen ob Progress auf dem Server wirklich weg ist; ggf. einmal mit UUID nachlöschen.
  /// - Returns: `true` wenn der Key auf dem Server nicht mehr existiert.
  private func verifyProgressDiscardedOnServer(
    client c: ABSAPIClient,
    progressKey: String,
    libraryItemId: String,
    episodeId: String?,
    mediaProgress: [ABSUserMediaProgress]?
  ) async throws -> Bool {
    let key = progressKey.trimmingCharacters(in: .whitespacesAndNewlines)
    let epoch = accountSessionEpoch
    func stillPresent(_ list: [ABSUserMediaProgress]?) -> ABSUserMediaProgress? {
      (list ?? []).first { $0.progressLookupKey == key }
    }

    if stillPresent(mediaProgress) == nil {
      // Zusätzlich GET — authorize kann kurz stale sein; GET ist die Quelle für libraryItemId-Lookup.
      if try await c.fetchMediaProgress(libraryItemId: libraryItemId, episodeId: episodeId) == nil {
        clearDiscardedProgressKey(key)
        return true
      }
    }

    var still = stillPresent(mediaProgress)
    if still == nil {
      still = try await c.fetchMediaProgress(libraryItemId: libraryItemId, episodeId: episodeId)
    }
    if let still {
      try await c.deleteMediaProgressForLibraryItem(
        libraryItemId: libraryItemId,
        episodeId: episodeId,
        preferredRowIds: [
          still.mediaProgressServerId,
          still.idForMediaProgressDeleteRequest,
        ].compactMap { $0 }
      )
      let auth2 = try await c.authorize()
      // Account gewechselt: abbrechen — der Aufrufer behandelt das wie einen abgebrochenen Request.
      guard isAuthorizeResponseCurrent(auth2.user, epoch: epoch, client: c) else { throw CancellationError() }
      applyAuthorizeSession(auth2)
      progressByItemId.removeValue(forKey: key)
      if stillPresent(auth2.user.mediaProgress) == nil,
        try await c.fetchMediaProgress(libraryItemId: libraryItemId, episodeId: episodeId) == nil
      {
        clearDiscardedProgressKey(key)
        return true
      }
      return false
    }

    clearDiscardedProgressKey(key)
    return true
  }

  /// Alle Hör-Sitzungen eines Buchs / einer Folge auf dem Server löschen (Reset Progress).
  /// Fehler einzelner Löschungen sind nicht fatal — der Progress-Delete läuft trotzdem weiter.
  private func deleteAllListeningSessions(
    client c: ABSAPIClient,
    libraryItemId: String,
    episodeId: String?
  ) async {
    let sessions: [ABSListeningSession]
    if let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty {
      let episode = podcastEpisodes.first {
        $0.libraryItemId == libraryItemId && $0.episodeId == eid
      }
      let showMid =
        podcastShows.first(where: { $0.id == libraryItemId })?.mediaId
        ?? podcastSearchBooks.first(where: { $0.id == libraryItemId })?.mediaId
      if let episode {
        sessions = await loadPodcastEpisodeListeningSessions(episode, showMediaId: showMid)
      } else {
        sessions = (try? await c.listeningSessionsForLibraryItem(
          libraryItemId: libraryItemId, episodeId: eid, itemsPerPage: 100, page: 0))?.sessions ?? []
      }
    } else {
      let mediaId =
        books.first(where: { $0.id == libraryItemId })?.mediaId
        ?? startBooks.first(where: { $0.id == libraryItemId })?.mediaId
      sessions = await loadBookListeningSessions(libraryItemId: libraryItemId, bookMediaId: mediaId)
    }
    for session in sessions {
      try? await c.deleteListeningSession(sessionId: session.id)
    }
    persistListeningSessions(libraryItemId: libraryItemId, episodeId: episodeId, sessions: [])
  }

  /// Reset Progress: aufgelaufene Offline-Hörsekunden für diesen Key verwerfen — sonst legt
  /// `flushPendingOfflineListeningTime` beim nächsten Sync wieder eine Server-Session an.
  private func clearPendingOfflineListeningSeconds(progressKey: String) {
    mutateOfflineListeningLog(storageKey: offlineListeningStorageKey()) { $0.remove(progressKey: progressKey) }
  }

  private func endDownloadBackgroundExecution() {
    guard downloadBackgroundTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(downloadBackgroundTaskId)
    downloadBackgroundTaskId = .invalid
  }

  private func endPlaybackCompletionBackgroundExecution() {
    guard playbackCompletionBackgroundTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(playbackCompletionBackgroundTaskId)
    playbackCompletionBackgroundTaskId = .invalid
  }

  /// Der Fertig-Pfad braucht im Hintergrund ausdrücklich Laufzeit: Mit dem letzten Sample endet
  /// die Audio-Ausnahme, die App verliert ihren Grund zu laufen und wird binnen Sekunden
  /// suspendiert. `markFinished` besteht aber aus mehreren await-Schritten (Position sichern,
  /// Play-Session schließen, PATCH, `authorize`) — ohne Background-Task bricht das mittendrin ab:
  /// das Buch bleibt „angefangen" und der Player zeigt es weiter an.
  private func withPlaybackCompletionBackgroundTask(_ body: () async -> Void) async {
    if playbackCompletionBackgroundTaskId == .invalid {
      playbackCompletionBackgroundTaskId = UIApplication.shared.beginBackgroundTask(
        withName: "de.letzgo.abstand.playback-completion"
      ) { [weak self] in
        Task { @MainActor [weak self] in
          self?.endPlaybackCompletionBackgroundExecution()
        }
      }
    }
    continuesAfterTitleEnd = true
    await body()
    continuesAfterTitleEnd = false
    if player.activeBook == nil { requestDismissNowPlayingSheet() }
    endPlaybackCompletionBackgroundExecution()
  }

  private func beginDownloadBackgroundExecution() {
    // BG-Task für die gesamte Download-Queue offenhalten (nicht pro Item neu starten).
    guard downloadBackgroundTaskId == .invalid else { return }
    downloadBackgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "de.letzgo.abstand.media-download") {
      [weak self] in
      Task { @MainActor [weak self] in
        self?.endDownloadBackgroundExecution()
      }
    }
  }

  /// Nach abgeschlossenem Download auf lokale Dateien umschalten, wenn noch derselbe Titel aus dem Stream läuft.
  private func applyLocalPlaybackIfDownloadMatchesCurrent(storageId: String) async {
    guard let c = client else { return }
    guard let folder = try? downloads.downloadFolder(for: storageId),
      let manifest = ABSDownloadManifest.load(from: folder)
    else { return }
    let stub = ABSBook.fromDownloadManifest(manifest)
    guard !player.isPlaybackFromOfflineDownload else { return }
    guard player.activeBook?.id == manifest.libraryItemId else { return }
    let curEp = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let manEp = manifest.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard curEp == manEp else { return }
    guard PlaybackController.allLocalTracksPresentForOfflinePlayback(root: folder, book: stub) else { return }
    if player.isAudiblyPlaying {
      // Mitten im Hören nie neu laden: Das wäre als Aussetzer zu hören. Klappt die Übergabe nicht, läuft
      // der Stream weiter, bis der Titel das nächste Mal geladen wird.
      let bookId = player.activeBook?.id
      for attempt in 0..<6 {
        if attempt > 0 { try? await Task.sleep(for: .seconds(5)) }
        guard player.activeBook?.id == bookId, (player.activePlaybackEpisodeId ?? "") == curEp,
          downloadedItemIds.contains(storageId), !player.isPlaybackFromOfflineDownload
        else { return }
        // Inzwischen still (Pause): unten in Ruhe neu laden.
        guard player.isAudiblyPlaying else { break }
        if await player.handOverToLocalFiles(root: folder) { return }
      }
      if player.isAudiblyPlaying { return }
    }
    let resume = player.globalPosition
    let auto = player.isPlaying
    // `playBook` → `tearDownPlayer` löscht den Sleep-Timer — über das Umschalten retten.
    let sleepTimer = player.sleepTimerSnapshot()
    let ep: String? = manEp.isEmpty ? nil : manEp
    do {
      try await player.playBook(
        client: c,
        book: stub,
        resumeAt: resume,
        localDownloadRoot: folder,
        episodeId: ep,
        transcriptionLanguageOverride: ep == nil
          ? nil
          : podcastShowTranscriptionLanguage(for: manifest.libraryItemId),
        autoPlay: auto,
        attemptServerPlaySession: mayUseServerNetwork && isNetworkReachable,
        preferClientResumePosition: true
      )
      if let sleepTimer { player.restoreSleepTimer(sleepTimer) }
    } catch {
      AppLog.playback.error(
        "playBook failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Ordnername unter `Documents/Downloads` für eine Podcast-Folge (nicht `libraryItemId` allein).
  func podcastEpisodeOfflineStorageId(_ episode: ABSPodcastEpisodeListItem) -> String {
    episode.progressLookupKey.replacingOccurrences(of: "/", with: "_")
  }

  /// Lokaler Download-Ordner für den aktuell laufenden Titel (`nil` ohne aktives Medium).
  func currentPlaybackOfflineStorageId() -> String? {
    offlineStorageIdForActivePlayback()
  }

  func startDownloadForActivePlayback() {
    guard client != nil, let book = player.activeBook else { return }
    let epRaw = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if epRaw.isEmpty {
      startDownload(book: book)
      return
    }
    guard let episode = podcastEpisodeForSmartDownloadFromActivePlayback() else { return }
    startDownloadPodcastEpisode(episode)
  }

  func removeLocalDownloadForActivePlayback() {
    guard let id = offlineStorageIdForActivePlayback() else { return }
    removeLocalDownload(bookId: id)
    refreshDownloadedShelfFromManifests()
  }

  /// - Parameter automatic: Smart Download — nur im WLAN und ohne Meldungen.
  func startDownloadPodcastEpisode(_ episode: ABSPodcastEpisodeListItem, automatic: Bool = false) {
    let book = episode.playbackStubBook(libraryId: selectedPodcastLibrary?.id)
    beginOfflineItemDownload(
      book: book,
      episodeId: episode.episodeId,
      storageItemId: podcastEpisodeOfflineStorageId(episode),
      wifiOnly: automatic,
      silent: automatic
    )
  }

  /// Entfernt Buch inkl. Dateien vom Server (`DELETE /api/items/:id?hard=1`). Nur Root.
  /// Kein `reloadLibrary(reset:)` danach — der würde die Liste auf Seite 0 schrumpfen und bei
  /// erhaltener Scroll-Position den bekannten weißen Katalog-Viewport auslösen.
  /// Nach lokalem Entfernen: Scroll an den Anfang klemmen — sonst bleibt ein point-basierter
  /// Offset unterhalb der verkürzten Liste (nach mehreren Deletes oft: kein Scrollen mehr).
  @discardableResult
  func deleteFromServer(bookId: String, hardDelete: Bool = true) async -> Bool {
    guard isServerRoot else {
      errorMessage = String(localized: "Only the root user can delete books.")
      return false
    }
    guard isNetworkReachable, let c = client else {
      errorMessage = String(localized: "No network connection.")
      return false
    }
    let id = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return false }
    do {
      try await c.deleteLibraryItem(id: id, hardDelete: hardDelete)
      errorMessage = nil
      downloads.deleteDownload(itemId: id)
      downloadedItemIds.remove(id)
      persistDownloads()
      refreshDownloadedShelfFromManifests()
      progressByItemId[id] = nil
      let removedFromCatalog = books.contains { $0.id == id }
      books.removeAll { $0.id == id }
      if removedFromCatalog {
        libraryTotal = max(books.count, libraryTotal - 1)
        requestLibraryCatalogScrollToTop()
      }
      podcastEpisodes.removeAll { $0.libraryItemId == id }
      startBooks.removeAll { $0.id == id }
      searchBooks.removeAll { $0.id == id }
      podcastSearchBooks.removeAll { $0.id == id }
      browseEbooks.removeAll { $0.id == id }
      browseEbooksSupplementary.removeAll { $0.id == id }
      if let store = currentLocalLibraryStore() {
        do { try await store.deleteBook(id: id) } catch {
          AppLog.library.warning("LocalStore deleteBook failed: \(error.localizedDescription, privacy: .public)")
        }
      }
      if player.activeBook?.id == id {
        await dismissPlayer(idlePlaceholder: false)
      }
      if UserDefaults.standard.string(forKey: Keys.lastPlayedItemId) == id {
        UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
      }
      await refreshProgressFromServer()
      await loadStartDashboard()
      return true
    } catch {
      publishErrorUnlessBenignCancellation(error)
      return false
    }
  }

  /// - Parameter automatic: Smart Download — nur im WLAN und ohne Meldungen.
  func startDownload(book: ABSBook, automatic: Bool = false) {
    beginOfflineItemDownload(
      book: book, episodeId: nil, storageItemId: book.id, wifiOnly: automatic, silent: automatic)
  }

  /// Einheitlicher Download-Einstieg für Hörbücher und Podcast-Folgen (`DownloadManager` löst Tracks auf).
  /// - Parameter silent: ohne Meldungen (Smart Download, automatisches Fortsetzen).
  func beginOfflineItemDownload(
    book: ABSBook,
    episodeId: String?,
    storageItemId: String,
    wifiOnly: Bool = false,
    silent: Bool = false
  ) {
    guard let c = client else { return }
    guard downloads.activeItemId != storageItemId, !downloads.queuedItemIds.contains(storageItemId) else { return }
    // Anzeige-Metadaten für den Download-Manager cachen — BEVOR der Download startet.
    // Das Manifest existiert erst nach Abschluss; Podcast-Folgen sind oft nicht im In-Memory-Katalog.
    let epId = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines)
    pendingDownloadCatalog[storageItemId] = DownloadCatalogEntry(
      libraryItemId: book.id,
      title: book.displayTitle,
      subtitle: book.displayAuthors,
      isPodcastEpisode: (epId?.isEmpty == false)
    )
    let accountKey = activeAccountKey
    noteDownloadStarted(
      book: book, episodeId: episodeId, storageItemId: storageItemId, wifiOnly: wifiOnly)
    beginDownloadBackgroundExecution()
    let reuse = player.playSessionIdForReuseWhenDownloadingSameItem(
      libraryItemId: book.id,
      episodeId: episodeId
    )
    let reuseTracks = reuse != nil ? player.audioTracksForActiveSessionReuse() : []
    downloads.startDownload(
      client: c,
      book: book,
      episodeId: episodeId,
      storageItemId: storageItemId,
      reusePlaySessionId: reuse,
      reusePlaySessionTracks: reuseTracks.isEmpty ? nil : reuseTracks,
      wifiOnly: wifiOnly
    ) { [weak self] outcome in
      Task { @MainActor [weak self] in
        guard let model = self else { return }
        // BG-Task erst beenden, wenn die komplette Queue leer ist (kein aktiver/wartender Download).
        if model.downloads.activeItemId == nil, model.downloads.queuedItemIds.isEmpty {
          model.endDownloadBackgroundExecution()
        }
        // Inzwischen neu gestartet (Abbrechen → gleich wieder laden)? Dann gehört der Stand dem neuen Lauf.
        guard model.downloads.activeItemId != storageItemId,
          !model.downloads.queuedItemIds.contains(storageItemId)
        else { return }
        // Cache-Eintrag aufräumen — nach Abschluss liefert das Manifest die Metadaten.
        model.pendingDownloadCatalog.removeValue(forKey: storageItemId)
        model.noteDownloadEnded(storageItemId: storageItemId, outcome: outcome, silent: silent)
        // Account gewechselt: Dateien gehören dem anderen Account, dessen Disk-Scan findet sie.
        if case .finished = outcome, model.activeAccountKey == accountKey {
          model.downloadedItemIds.insert(storageItemId)
          model.persistDownloads()
          // Neuer Download → in die Transkript-Warteschlange (läuft sofort, falls die App offen ist).
          model.transcriptPrefetcher.scheduleIfNeeded()
          await model.applyLocalPlaybackIfDownloadMatchesCurrent(storageId: storageItemId)
        }
      }
    }
  }

  func removeLocalDownload(bookId: String) {
    // Gezielter Cancel: entfernt das Item aus der Queue oder bricht nur es ab, falls aktiv.
    downloads.cancel(itemId: bookId)
    forgetUnfinishedDownload(storageItemId: bookId)
    downloads.deleteDownload(itemId: bookId)
    downloadedItemIds.remove(bookId)
    pendingDownloadCatalog.removeValue(forKey: bookId)
    // Read-Along-Transkripte gehören zum Download — ohne Audio sind sie nicht mehr nutzbar.
    PlayerTranscriptCacheStore.removeAll(
      account: PlayerTranscriptCacheStore.activeAccount, bookId: bookId)
    persistDownloads()
  }

  func localDownloadRoot(for itemId: String) -> URL? {
    guard downloadedItemIds.contains(itemId) else { return nil }
    return try? downloads.downloadFolder(for: itemId)
  }

  func coverURL(for itemId: String, tier: CoverImageTier = .thumbnail) -> URL? {
    guard let url = activeServerURL else { return nil }
    return ABSAPIClient.itemCoverURL(baseURL: url, itemId: itemId, tier: tier)
  }

  func coverImageCacheScopeId(for itemId: String, tier: CoverImageTier = .thumbnail) -> String {
    if let suffix = tier.cacheScopeSuffix { return "\(itemId)#\(suffix)" }
    return itemId
  }

  /// Kombiniert den globalen Revision-Zähler (manuelles „Clear cache") mit `updatedAt` eines Items,
  /// damit ein geändertes Server-Cover automatisch erkannt wird — nicht erst nach manueller Cache-Leerung.
  /// Ohne `updatedAt` (z. B. Autorenbild, generische IDs ohne Katalog-Objekt) bleibt es beim globalen Zähler.
  func coverImageCacheRevision(forItemUpdatedAt updatedAt: Date?) -> Int {
    guard let updatedAt else { return coverImageCacheRevision }
    return coverImageCacheRevision &+ Int(updatedAt.timeIntervalSince1970)
  }

  /// Cache-Key wie in der Books-Liste: `updatedAt` aus Katalog/LocalStore bevorzugen, damit Series/
  /// Search/Home dieselben gecachten Buchcover treffen (nicht Revision 0 vs. `#r<updatedAt>`).
  func coverImageCacheRevision(forBookId bookId: String) -> Int {
    let id = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return coverImageCacheRevision }
    // Synthetische Keys (Autorenfoto, Platzhalter) — kein Buch-Cover.
    if id.hasPrefix("author:") || id.hasPrefix("series-ph:") || id.hasPrefix("narrator-ph:")
      || id.hasPrefix("search:")
    {
      return coverImageCacheRevision
    }
    if let book = bookForCoverCacheRevision(id: id) {
      return coverImageCacheRevision(forItemUpdatedAt: book.updatedAt)
    }
    return coverImageCacheRevision
  }

  /// Katalog-/LocalStore-Zeilen zuerst (haben `updatedAt`); Serien-Stubs oft ohne und würden den Key verfehlen.
  private func bookForCoverCacheRevision(id: String) -> ABSBook? {
    if let book = books.first(where: { $0.id == id }) { return book }
    if let book = startBooks.first(where: { $0.id == id }) { return book }
    if let book = searchBooks.first(where: { $0.id == id }) { return book }
    if let book = browseEbooks.first(where: { $0.id == id }) { return book }
    if let book = browseEbooksSupplementary.first(where: { $0.id == id }) { return book }
    if let book = downloadedShelfBooks.first(where: { $0.id == id }) { return book }
    if let book = entityDetailBooks.first(where: { $0.id == id }) { return book }
    if let book = podcastShows.first(where: { $0.id == id }) { return book }
    if let book = podcastSearchBooks.first(where: { $0.id == id }) { return book }
    if let book = bookFromLocalStore(libraryItemId: id) { return book }
    for series in browseSeries {
      if let book = series.books?.first(where: { $0.id == id }) { return book }
    }
    for series in searchSeries {
      if let book = series.books?.first(where: { $0.id == id }) { return book }
    }
    return nil
  }

  /// Autorenfoto (`GET /api/authors/:id/image`).
  func authorImageURL(authorId: String) -> URL? {
    guard let url = activeServerURL else { return nil }
    return url.appendingPathComponent("api/authors/\(authorId)/image")
  }

  /// Erstes Hörbuch in einer Serie/Sammlung für das Cover.
  func browseRepresentativeBookItemId(from books: [ABSBook]?) -> String? {
    browseSeriesCoverBookIds(from: books, maxCount: 1).first
  }

  /// Bis zu vier Bücher einer Serie für das Multi-Cover in Listen.
  func browseSeriesCoverBookIds(from books: [ABSBook]?, maxCount: Int = 4) -> [String] {
    guard let books, maxCount > 0 else { return [] }
    var ids: [String] = []
    ids.reserveCapacity(min(maxCount, books.count))
    for book in books {
      guard !book.id.isEmpty else { continue }
      ids.append(book.id)
      if ids.count == maxCount { break }
    }
    return ids
  }

  /// Ordner für Library-Cache inkl. Cover (`AccountCacheDirectory.accountDir`); nil ohne Login/URL.
  func coverImageCacheAccountDirectory() -> URL? {
    cacheAccountURL()
  }

  func coverImageCacheByteCount() -> Int64 {
    guard let account = cacheAccountURL() else { return 0 }
    return CoverImageCache.totalByteCount(account: account)
  }

  func clearCoverImageCache() {
    guard let account = cacheAccountURL() else { return }
    CoverImageCache.clearAll(account: account)
    ContinueHeroTintCache.clearAll(account: account)
    DetailCoverAverageRGBCache.clearAll(account: account)
    coverImageCacheRevision &+= 1
  }

  func applySleepTimer(seconds: TimeInterval?) {
    if let seconds, seconds > 0 {
      player.applySleepTimerRemaining(seconds)
    } else {
      player.clearSleepTimer()
      player.sleepTimerMode = .off
      sleepAutomation.timerTurnedOffByUser()
    }
  }

  func applySleepTimer(minutes: Int) {
    if minutes <= 0 {
      applySleepTimer(seconds: nil)
    } else {
      player.sleepTimerMode = .minutes(minutes)
      applySleepTimer(seconds: TimeInterval(minutes * 60))
    }
  }

  @discardableResult
  func applySleepTimer(chapters: Int) -> Bool {
    guard chapters >= 1, let targetIndex = player.chapterTargetIndex(forCount: chapters) else {
      return false
    }
    player.sleepTimerMode = .chapters(chapters)
    player.applySleepTimerChapterTarget(targetIndex)
    return player.isSleepTimerActive
  }

  /// Client-Validierung für Passwort-Änderung; `nil` = ok.
  func validateAccountPasswordChange(current: String, new: String, confirm: String) -> String? {
    if new != confirm {
      return String(localized: "New password and confirmation do not match.")
    }
    if !new.isEmpty, current == new {
      return String(localized: "New password must be different from the current password.")
    }
    if !isServerRoot, new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return String(localized: "Please enter a new password.")
    }
    return nil
  }

  /// Passwort am Server ändern; bei Erfolg `nil`, sonst Fehlermeldung.
  func changeAccountPassword(current: String, new: String, confirm: String) async -> String? {
    guard mayUseServerNetwork, let c = client else {
      return String(localized: "Password change is not available in offline mode.")
    }
    if let validation = validateAccountPasswordChange(current: current, new: new, confirm: confirm) {
      return validation
    }
    do {
      try await c.changePassword(current: current, new: new)
      return nil
    } catch let ABSAPIError.httpStatus(_, body) {
      let trimmed = body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return trimmed.isEmpty ? String(localized: "Could not change password.") : trimmed
    } catch {
      return error.localizedDescription
    }
  }

  func applyPlaybackSpeed(_ rate: Float) {
    player.setPlaybackRate(rate)
  }

  /// EQ-Preset für die laufende Wiedergabe setzen (Voice Focus etc.).
  func applyEQPreset(_ preset: AudioEQPreset) {
    player.setEQPreset(preset)
  }

  func applyEQCustomGains(_ gains: [Double], persist: Bool) {
    player.setEQCustomGains(gains, persist: persist)
  }

  /// Schreibt die aktuelle Player-Position in `progressByItemId` und in LocalStore (vor Server-PATCH).
  /// - Parameter markPendingServerSync: `nil` = nur markieren, wenn keine Play-Session synct. Läuft eine
  ///   Session, bringt deren Sync den Stand zum Server — ein dauerhafter Pending-Key würde sonst beim
  ///   nächsten Offline→Online-Sync neuere Stände anderer Geräte per PATCH überschreiben.
  func recordActivePlaybackProgressLocally(markPendingServerSync: Bool? = nil) {
    guard let book = player.activeBook else { return }
    let dur = player.totalDuration
    guard dur > 0 else { return }
    let pos = player.globalPosition
    let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let p: ABSUserMediaProgress
    if ep.isEmpty {
      p = progressForOptimisticAudiobook(book, resumeAt: pos, keepsTimeWhenUnmoved: true)
    } else if let episode = podcastEpisodeForSmartDownloadFromActivePlayback() {
      p = progressForOptimisticPodcastEpisode(episode, resumeAt: pos, keepsTimeWhenUnmoved: true)
    } else {
      p = progressForOptimisticAudiobook(book, resumeAt: pos, keepsTimeWhenUnmoved: true)
    }
    progressByItemId[p.progressLookupKey] = p
    clearDiscardedProgressKey(p.progressLookupKey)
    if markPendingServerSync ?? !player.isRemotePlaySessionActive {
      pendingLocalProgressSyncKeys.insert(p.progressLookupKey)
    }
    persistProgressRowToLocalStore(p)
    syncContinueListeningShelvesWithProgress()
    // Offline: `syncContinueListeningShelvesWithProgress()` filtert nur — ein gerade gestarteter
    // Download-Titel käme sonst erst nach einem kompletten Regal-Neuaufbau in „Continue listening“.
    if offlineHomeUIActive, !isContinueListeningShelfContainingProgress(p) {
      applyOfflineStartDashboard()
    }
  }

  /// Liegt genau dieser Fortschritt bereits im Continue-Regal?
  private func isContinueListeningShelfContainingProgress(_ progress: ABSUserMediaProgress) -> Bool {
    guard let idx = preferredHomeContinueShelfIndex() else { return false }
    let shelf = startShelves[idx]
    let ep = progress.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ep.isEmpty {
      return shelf.books.contains { $0.id == progress.libraryItemId }
    }
    return shelf.podcastEpisodes.contains { $0.progressLookupKey == progress.progressLookupKey }
  }

  private func maybeRecordActivePlaybackProgressPeriodically() {
    guard player.activeBook != nil, player.totalDuration > 0 else { return }
    let now = Date()
    if let last = lastPeriodicPlaybackProgressSaveAt,
      now.timeIntervalSince(last) < Self.periodicPlaybackProgressSaveInterval
    {
      return
    }
    lastPeriodicPlaybackProgressSaveAt = now
    recordActivePlaybackProgressLocally()
  }

  /// Pause / Offline: immer lokal sichern; Server nur wenn online (Absorb: `saveLocal` zuerst).
  func handlePlaybackPaused() async {
    Self.debugLog.log("handlePlaybackPaused CALLED mainTab=\(String(describing: mainTab)) activeBook=\(player.activeBook?.id ?? "nil")")
    recordActivePlaybackProgressLocally()
    if mayUseServerNetwork {
      if player.isRemotePlaySessionActive {
        await player.flushPendingPlaySessionSync()
      } else {
        await syncProgressToServer()
      }
      // eBook-PATCH erst nach Hörbuch-Session-Sync — sonst setzt ABS `currentTime` zurück.
      await pushPendingEbookProgressSyncIfSafe()
      if mainTab == .start {
        await loadStartDashboard()
      }
    }
  }

  /// Fortschritt per PATCH, wenn kein Stream-Session-Sync läuft (z. B. nur lokale Dateien).
  func syncProgressToServer() async {
    recordActivePlaybackProgressLocally()
    guard mayUseServerNetwork, let c = client, let book = player.activeBook else { return }
    if player.isRemotePlaySessionActive {
      await player.flushPendingPlaySessionSync()
      return
    }
    let dur = player.totalDuration
    guard dur > 0 else { return }
    let pos = player.globalPosition
    let prog = min(1, max(0, pos / dur))
    let key: String = {
      let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty { return book.id }
      return "\(book.id)-\(ep)"
    }()
    do {
      try await c.patchProgress(
        libraryItemId: book.id,
        episodeId: player.activePlaybackEpisodeId,
        patch: ABSProgressPatch(currentTime: pos, duration: dur, progress: prog, isFinished: nil)
      )
      pendingLocalProgressSyncKeys.remove(key)
    } catch {
      // Key bleibt in `pendingLocalProgressSyncKeys` → nächster Flush wiederholt den Sync.
      AppLog.library.error(
        "Audio progress sync failed, kept pending: \(error.localizedDescription, privacy: .public)"
      )
    }
  }

  /// Lokale Download-Wiedergabe: Fortschritt lokal, dann Session-Sync oder PATCH / Offline-Hörzeit.
  /// Titel und Werte kommen explizit aus dem Snapshot — beim Abriss ist der Player schon geleert.
  func syncLocalDownloadedPlaybackToServer(_ snapshot: PlaybackController.LocalPlaybackSyncSnapshot) async {
    // Session wird gerade geleert: Rest-Hörzeit und Position hat `parkLocalPlaybackBeforeSessionClear`
    // vorher im alten Account-Scope abgelegt — hier nichts mehr in den halb geleerten Zustand schreiben.
    guard !isClearingSessionState else { return }
    let itemId = snapshot.libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !itemId.isEmpty else { return }
    let epRaw = snapshot.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let ep: String? = epRaw.isEmpty ? nil : epRaw
    // Gleicher Trenner wie `ABSUserMediaProgress.progressLookupKey`.
    let progressKey = ep.map { "\(itemId)-\($0)" } ?? itemId
    let isStillActive =
      player.activeBook?.id.trimmingCharacters(in: .whitespacesAndNewlines) == itemId
      && (player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == epRaw
    if isStillActive {
      recordActivePlaybackProgressLocally(markPendingServerSync: true)
    }
    let dur = snapshot.duration > 0 ? snapshot.duration : (isStillActive ? player.totalDuration : 0)
    let pos = max(0, snapshot.position)
    // Erst merken, dann senden: Hörzeit geht auch dann nicht verloren, wenn der Server gleich ausfällt.
    // Scope vor dem ersten `await` festhalten — ein Account-Wechsel darf sie nicht umbuchen.
    let storageKey = offlineListeningStorageKey()
    let epoch = accountSessionEpoch
    logOfflineListening(
      seconds: snapshot.timeListened, libraryItemId: itemId, episodeId: ep, position: pos, duration: dur,
      storageKey: storageKey)

    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return }
    // Inzwischen läuft für denselben Titel eine Play-Session — die übernimmt die Position.
    if !(isStillActive && player.isRemotePlaySessionActive), dur > 0 {
      do {
        try await c.patchProgress(
          libraryItemId: itemId,
          episodeId: ep,
          patch: ABSProgressPatch(
            currentTime: pos, duration: dur, progress: min(1, max(0, pos / dur)), isFinished: nil)
        )
        // Pending-Keys sind je Account persistiert — nach einem Wechsel nicht im neuen Set löschen.
        if epoch == accountSessionEpoch, storageKey == offlineListeningStorageKey() {
          pendingLocalProgressSyncKeys.remove(progressKey)
        }
      } catch {
        if PlaybackController.isTransientNetworkError(error) { verifyServerReachable() }
        return
      }
    }
    // Während der Wiedergabe minutenweise, bei Pause oder Titelwechsel sofort.
    let unsent = Self.loadOfflineListeningLog(storageKey: storageKey).unsentSeconds
    if unsent >= 60 || !isStillActive || !player.isPlaying { await flushPendingOfflineListeningTime() }
  }

  /// Vor dem Leeren der Session (Logout, Account-Wechsel): Position und Rest-Hörzeit einer lokalen
  /// Wiedergabe ohne Play-Session noch im Scope des alten Accounts sichern. Der spätere Abriss des
  /// Players liefe erst nach dem Leeren von Client, `sessionUserId` und Fortschritt — die Sekunden
  /// würden sonst einem anderen Account gutgeschrieben.
  private func parkLocalPlaybackBeforeSessionClear() {
    guard player.activeBook != nil, player.isPlaybackFromOfflineDownload, !player.isRemotePlaySessionActive
    else { return }
    recordActivePlaybackProgressLocally(markPendingServerSync: true)
    logPendingPlayerListening()
  }

  func activePlaybackProgressLookupKey() -> String? {
    guard let book = player.activeBook else { return nil }
    let ep = player.activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if ep.isEmpty { return book.id }
    if let episode = podcastEpisodeForSmartDownloadFromActivePlayback() {
      return episode.progressLookupKey
    }
    // Gleicher Trenner wie `ABSUserMediaProgress.progressLookupKey` (`libraryItemId-episodeId`).
    return "\(book.id)-\(ep)"
  }

  /// Nach Offline-Modus: Session-Sync, dann die lokal geänderten Einträge (`pendingLocalProgressSyncKeys` + lokal
  /// „Fertig“) per PATCH; zuletzt `/authorize` zum Abgleich.
  /// - Returns: `true` nur bei vollständig sauberem Sync (alle Patches erfolgreich). Bei `false` bleiben betroffene
  ///   Keys in `pendingLocalProgressSyncKeys` — der Aufrufer setzt `pendingPostOfflineModeProgressSync`, sodass der
  ///   nächste `isNetworkReachable`-Wechsel (`pathMonitor.pathUpdateHandler`) automatisch erneut synct.
  @discardableResult
  func syncOfflineProgressToServer() async -> Bool {
    guard !isSyncingOfflineProgress else { return false }
    isSyncingOfflineProgress = true
    defer { isSyncingOfflineProgress = false }
    guard mayUseServerNetwork, isNetworkReachable,
      ABSAPIClient.normalizeServerURL(serverURL) != nil,
      !token.isEmpty
    else { return false }
    ensureLocalProgressLoaded()
    restoreServerClientIfNeeded()
    guard let c = client else { return false }
    // Stand des Servers, bevor die Hörzeit unten ihn verändert: Inzwischen kann ein anderes Gerät weiter sein.
    var serverRows: [String: ABSUserMediaProgress] = [:]
    var unknownKeys: Set<String> = []
    let locallyFinishedBefore = localFinishedProgressKeys.filter { progressByItemId[$0]?.isFinished == true }
    for key in pendingLocalProgressSyncKeys.union(locallyFinishedBefore) {
      guard let p = progressByItemId[key] else { continue }
      do {
        serverRows[key] = try await c.fetchMediaProgress(libraryItemId: p.libraryItemId, episodeId: p.episodeId)
      } catch {
        unknownKeys.insert(key)
      }
      guard mayUseServerNetwork else { return false }
    }
    await player.flushPendingPlaySessionSync()
    guard mayUseServerNetwork else { return false }
    await flushPendingOfflineListeningTime()
    guard mayUseServerNetwork else { return false }
    // Nur wirklich lokal geänderte Einträge — nie den ganzen Cache: der kann älter sein als der Server
    // (auf anderem Gerät weitergehört) und würde dort Positionen zurücksetzen bzw. „Fertig“ aufheben.
    let locallyFinished = localFinishedProgressKeys.filter { progressByItemId[$0]?.isFinished == true }
    let keysToSync = pendingLocalProgressSyncKeys.union(locallyFinished)
    var syncedFinishedKeys: [String] = []
    var finishedSnapshots: [String: ABSUserMediaProgress] = [:]
    var hadFailure = false
    for key in keysToSync {
      guard mayUseServerNetwork else { return false }
      guard let p = progressByItemId[key] else {
        // Kein lokaler Stand mehr (z. B. verworfen) — nichts zu syncen, Key nicht ewig mitschleppen.
        pendingLocalProgressSyncKeys.remove(key)
        continue
      }
      if unknownKeys.contains(key) {
        hadFailure = true
        continue
      }
      if let row = serverRows[key],
        !ListeningPositionRule.mayOverwrite(
          localUpdatedAt: p.lastUpdate, localPosition: p.currentTime, localFinished: p.isFinished,
          server: serverListeningState(row))
      {
        pendingLocalProgressSyncKeys.remove(key)
        clearLocallyFinishedProgressKey(key)
        progressByItemId[key] = row
        persistProgressRowToLocalStore(row)
        continue
      }
      if p.isFinished {
        finishedSnapshots[key] = p
      }
      do {
        if p.isFinished {
          try await c.markFinished(libraryItemId: p.libraryItemId, episodeId: p.episodeId)
          syncedFinishedKeys.append(key)
        } else {
          let dur = max(p.duration, 0)
          let pos = max(0, p.currentTime)
          let prog: Double = {
            if dur > 0 { return min(1, max(0, pos / dur)) }
            return min(1, max(0, p.progress))
          }()
          try await c.patchProgress(
            libraryItemId: p.libraryItemId,
            episodeId: p.episodeId,
            patch: ABSProgressPatch(
              currentTime: pos,
              duration: dur > 0 ? dur : nil,
              progress: prog,
              isFinished: false,
              lastUpdate: p.lastUpdate.map { min($0, Int64(Date().timeIntervalSince1970 * 1000)) }
            )
          )
          // Während des PATCH lokal weitergeschrieben? Dann bleibt der Key für den nächsten Sync stehen.
          let now = progressByItemId[key]
          if now?.currentTime == p.currentTime, now?.isFinished == p.isFinished {
            pendingLocalProgressSyncKeys.remove(p.progressLookupKey)
          }
        }
      } catch {
        // Key bleibt in `pendingLocalProgressSyncKeys` (nie hier entfernt) — nächster Versuch holt ihn nach.
        hadFailure = true
      }
    }
    await refreshProgressFromServer()
    for key in syncedFinishedKeys {
      guard let snapshot = finishedSnapshots[key] else { continue }
      let lid = snapshot.libraryItemId
      let ep = snapshot.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if progressByItemId[key]?.isFinished == true {
        clearLocallyFinishedProgressKey(key)
        pendingLocalProgressSyncKeys.remove(key)
        reconcileProgressAfterMarkFinished(libraryItemId: lid, episodeId: ep.isEmpty ? nil : ep)
      } else {
        progressByItemId[key] = snapshot
        markProgressKeyLocallyFinished(key)
        pendingLocalProgressSyncKeys.insert(key)
      }
      if ep.isEmpty {
        removeBookFromCatalogList(lid)
      }
    }
    persistHomeShelvesSnapshot()
    syncContinueListeningShelvesWithProgress()
    persistProgressToLocalStore()
    return !hadFailure
  }

  func persistDownloads(skipRefresh: Bool = false) {
    UserDefaults.standard.set(Array(downloadedItemIds), forKey: downloadsUserDefaultsKey())
    if !skipRefresh {
      refreshDownloadedShelfFromManifests()
    }
  }

  private func downloadsUserDefaultsKey() -> String {
    if let key = activeAccountKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
      return "\(Keys.downloads).\(key)"
    }
    return Keys.downloads
  }

  func loadDownloadedItemIdsForActiveAccount() {
    migrateLegacyDownloadsIfNeeded()
    downloadedItemIds = Set(UserDefaults.standard.stringArray(forKey: downloadsUserDefaultsKey()) ?? [])
  }

  /// Einmalig: globale Download-Liste dem aktiven Account zuordnen.
  private func migrateLegacyDownloadsIfNeeded() {
    let accountKey = downloadsUserDefaultsKey()
    guard UserDefaults.standard.object(forKey: accountKey) == nil else { return }
    guard let legacy = UserDefaults.standard.stringArray(forKey: Keys.downloads), !legacy.isEmpty else { return }
    UserDefaults.standard.set(legacy, forKey: accountKey)
  }

  private func activeLibraryIdSet() -> Set<String> {
    activeBooksLibraryIdSet.union(activePodcastLibraryIdSet)
  }

  func downloadManifestBelongsToActiveAccount(_ manifest: ABSDownloadManifest) -> Bool {
    // Während Account-Wechsel / Bootstrap sind `libraries` noch leer — dann nicht
    // alle Downloads blind akzeptieren, sondern anhand der gespeicherten Account-Library-IDs filtern.
    let activeLibs = activeLibraryIdSet()
    guard let lid = manifest.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty else {
      return true
    }
    if activeLibs.isEmpty {
      // Fallback: Library-IDs aus dem aktiven Stored Account.
      let stored = activeAccountKey.flatMap { key in
        storedAccounts.first(where: { $0.accountKey == key })
      }
      var storedLibIds = Set<String>()
      for libId in [
        stored?.booksLibraryId, stored?.podcastsLibraryId, stored?.ebooksLibraryId
      ] {
        if let lid2 = libId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid2.isEmpty {
          storedLibIds.insert(lid2)
        }
      }
      for id in (stored?.activeBooksLibraryIds ?? []) + (stored?.activePodcastLibraryIds ?? []) {
        let lid2 = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lid2.isEmpty { storedLibIds.insert(lid2) }
      }
      if storedLibIds.isEmpty { return true }
      return storedLibIds.contains(lid)
    }
    return activeLibs.contains(lid)
  }

  private func downloadBookBelongsToActiveAccount(_ book: ABSBook) -> Bool {
    guard downloadedShelfBooks.contains(where: { $0.id == book.id }) else { return true }
    let activeLibs = activeLibraryIdSet()
    guard let lid = book.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty else {
      // Manifest ohne `libraryId` (ältere Downloads): nicht zuordenbar, aber der Disk-Scan hat den
      // Download bereits akzeptiert (`downloadManifestBelongsToActiveAccount`). Gleiche Antwort geben —
      // sonst steht der Titel in „Downloads“, fehlt aber offline in „Continue listening“.
      return true
    }
    guard !activeLibs.isEmpty else { return true }
    return activeLibs.contains(lid)
  }

  /// Continue-Regale: Downloads anderer Server/User nicht anzeigen (gemeinsamer Download-Ordner).
  private func purgeForeignContinueListeningItems() {
    guard !startShelves.isEmpty else { return }
    let activeLibs = activeLibraryIdSet()
    let activeBooks = activeBooksLibraryIdSet
    let activePods = activePodcastLibraryIdSet
    var changed = false
    let newShelves = startShelves.map { shelf -> ABSStartShelfSection in
      guard isHomeContinueCategory(shelf.category) else { return shelf }
      let books = shelf.books.filter { book in
        if downloadedShelfBooks.contains(where: { $0.id == book.id }) {
          return downloadBookBelongsToActiveAccount(book)
        }
        if let lid = book.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty {
          if !activeBooks.isEmpty { return activeBooks.contains(lid) }
          if !activeLibs.isEmpty { return activeLibs.contains(lid) }
        }
        return true
      }
      let episodes = shelf.podcastEpisodes.filter { episode in
        if let lid = episode.libraryId?.trimmingCharacters(in: .whitespacesAndNewlines), !lid.isEmpty {
          if !activePods.isEmpty { return activePods.contains(lid) }
          if !activeLibs.isEmpty { return activeLibs.contains(lid) }
        }
        if !activePods.isEmpty {
          return episode.libraryId == nil || episode.libraryId?.isEmpty == true
        }
        return true
      }
      if books.count == shelf.books.count, episodes.count == shelf.podcastEpisodes.count { return shelf }
      changed = true
      return ABSStartShelfSection(
        id: shelf.id,
        category: shelf.category,
        displayTitle: shelf.displayTitle,
        books: books,
        podcastEpisodes: episodes,
        authors: shelf.authors,
        series: shelf.series
      )
    }
    if changed {
      startShelves = newShelves
      recomputeStartBooksUnion(from: newShelves)
    }
  }

  /// Web-Adresse des Titels auf dem eigenen Audiobookshelf-Server (`/item/<id>`) — für `ShareLink`.
  /// `nil` ohne konfigurierten Server; der Link ist nur für Nutzer desselben Servers sinnvoll.
  func serverWebURL(forLibraryItemId libraryItemId: String) -> URL? {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty, let base = ABSAPIClient.normalizeServerURL(serverURL) else { return nil }
    return ServerAddressRouter.shared.publicURL(for: base)
      .appendingPathComponent("item").appendingPathComponent(id)
  }

  func cacheAccountURL() -> URL? {
    guard let u = ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString, !token.isEmpty else { return nil }
    return AccountCacheDirectory.accountDir(serverURL: u, userId: resolvedLocalStoreUserId())
  }

  /// SwiftData-"Server-Kopie" für den aktiven Account (siehe Migrationsplan „SwiftData-Vollmigration“).
  /// Lazy geöffnet/gewechselt bei Server-/User-Wechsel, `nil` vor Login.
  func currentLocalLibraryStore() -> LocalLibraryStore? {
    guard ABSAPIClient.normalizeServerURL(serverURL) != nil, !token.isEmpty else { return nil }
    return LocalLibraryStoreManager.store(serverURL: serverURL, userId: resolvedLocalStoreUserId())
  }

  /// Synchroner Main-Actor-Zugriff auf dieselbe SwiftData-"Server-Kopie" — für schnelle Einzel-Lookups
  /// (Existenz-Checks, reaktive Bibliothekswechsel), die bisher einen synchronen LocalStore-Read gemacht haben.
  func currentLocalLibraryMainContext() -> ModelContext? {
    guard ABSAPIClient.normalizeServerURL(serverURL) != nil, !token.isEmpty else { return nil }
    return LocalLibraryStoreManager.mainContext(serverURL: serverURL, userId: resolvedLocalStoreUserId())
  }

  /// Bibliotheksliste in Memory + SwiftData übernehmen (Local-DB-First für den Library-Picker).
  func applyLibrariesFromServer(_ list: [ABSLibrary]) {
    libraries = list
    persistLibrariesToLocalStore(list)
    enrichSelectedLibrariesFromCachedList()
  }

  private func persistLibrariesToLocalStore(_ list: [ABSLibrary]) {
    guard let store = currentLocalLibraryStore() else { return }
    librariesPersistGeneration &+= 1
    let generation = librariesPersistGeneration
    Task { [weak self] in
      guard let self, self.librariesPersistGeneration == generation else { return }
      do { try await store.replaceLibraries(list) } catch {
        AppLog.library.warning("LocalStore replaceLibraries failed: \(error.localizedDescription, privacy: .public)")
      }
      guard self.librariesPersistGeneration == generation else {
        // Neuerer Apply während Write — aktuellen Memory-Stand nachziehen.
        self.persistLibrariesToLocalStore(self.libraries)
        return
      }
    }
  }

  /// Kaltstart: Bibliotheksliste aus der lokalen Server-Kopie, bevor der Netzwerk-Fetch läuft.
  /// Nicht überschreiben, wenn bereits eine Liste im Speicher ist — sonst kann ein Catalog-Restore
  /// (z. B. `selectBooksLibrary` → Home-Restore) direkt nach `applyLibrariesFromServer` einen
  /// veralteten LocalStore-Snapshot zurückspielen (nur Primary / „Audiobook Main“).
  @discardableResult
  private func restoreLibrariesFromLocalStore() -> Bool {
    guard libraries.isEmpty else { return true }
    guard let context = currentLocalLibraryMainContext(),
      let cached = LocalLibraryQueries.libraries(context: context), !cached.isEmpty
    else { return false }
    libraries = cached
    enrichSelectedLibrariesFromCachedList()
    return true
  }

  private func enrichSelectedLibrariesFromCachedList() {
    if let sel = selectedBooksLibrary,
      let full = libraries.first(where: { $0.id == sel.id && $0.isBookLibrary })
    {
      selectedBooksLibrary = full
    }
    if let sel = selectedPodcastLibrary,
      let full = libraries.first(where: { $0.id == sel.id && $0.isPodcastLibrary })
    {
      selectedPodcastLibrary = full
    }
    if let focused = focusedBooksLibrary,
      let full = libraries.first(where: { $0.id == focused.id && $0.isBookLibrary })
    {
      focusedBooksLibrary = full
    }
    if let focused = focusedPodcastLibrary,
      let full = libraries.first(where: { $0.id == focused.id && $0.isPodcastLibrary })
    {
      focusedPodcastLibrary = full
    }
    if let sel = selectedEbooksLibrary,
      let full = libraries.first(where: { $0.id == sel.id && $0.isBookLibrary })
    {
      selectedEbooksLibrary = full
    }
    if let focused = focusedEbooksLibrary,
      let full = libraries.first(where: { $0.id == focused.id && $0.isBookLibrary })
    {
      focusedEbooksLibrary = full
    }
  }

  private func persistAuthorDetail(_ detail: ABSAuthorDetail, libraryId: String) {
    guard let store = currentLocalLibraryStore() else { return }
    Task {
      do { try await store.upsertAuthorDetail(
        authorId: detail.id, libraryId: libraryId, description: detail.description)
      } catch {
        AppLog.library.warning(
          "LocalStore upsertAuthorDetail failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  func cachedListeningSessions(libraryItemId: String, episodeId: String?) -> [ABSListeningSession]? {
    guard let context = currentLocalLibraryMainContext() else { return nil }
    return LocalLibraryQueries.listeningSessions(
      context: context, libraryItemId: libraryItemId, episodeId: episodeId)
  }

  func persistListeningSessions(
    libraryItemId: String, episodeId: String?, sessions: [ABSListeningSession]
  ) {
    guard let store = currentLocalLibraryStore() else { return }
    Task {
      do { try await store.replaceListeningSessions(
        libraryItemId: libraryItemId, episodeId: episodeId, sessions: sessions)
      } catch {
        AppLog.library.warning(
          "LocalStore replaceListeningSessions failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Lädt gespeicherten RSS-Feed in den Memory-Cache. `true`, wenn Drafts verfügbar sind.
  @discardableResult
  private func hydratePodcastRssFeedCacheFromLocalStore(showId: String) -> Bool {
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return false }
    if let existing = podcastRssFeedCacheByShowId[sid], !existing.isEmpty { return true }
    guard let context = currentLocalLibraryMainContext(),
      let raw = LocalLibraryQueries.podcastRssFeedRaw(context: context, showId: sid),
      let drafts = try? ABSPodcastRssFeedEpisodeDraft.episodesFromFeedApiResponse(raw),
      !drafts.isEmpty
    else { return false }
    podcastRssFeedCacheByShowId[sid] = drafts
    return true
  }

  private func persistPodcastRssFeed(showId: String, rawFeedData: Data) {
    guard let store = currentLocalLibraryStore() else { return }
    Task {
      do { try await store.replacePodcastRssFeed(showId: showId, rawFeedData: rawFeedData) } catch {
        AppLog.library.warning("LocalStore replacePodcastRssFeed failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// UserId für LocalStore — auch zwischen Authorize und gespeichertem Account-Wechsel.
  private func resolvedLocalStoreUserId() -> String? {
    let fromSession = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !fromSession.isEmpty { return fromSession }
    if let key = activeAccountKey,
      let account = storedAccounts.first(where: { $0.accountKey == key })
    {
      let uid = account.userId.trimmingCharacters(in: .whitespacesAndNewlines)
      if !uid.isEmpty { return uid }
    }
    return nil
  }

  /// Vor dem ersten LocalStore-Zugriff: UserId aus UserDefaults/Account setzen (sonst falsches Store-Verzeichnis).
  private func hydrateSessionUserIdForLocalStore() {
    guard sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let fromDefaults =
      UserDefaults.standard.string(forKey: Keys.sessionUserId)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !fromDefaults.isEmpty {
      sessionUserId = fromDefaults
      return
    }
    if let uid = resolvedLocalStoreUserId() {
      sessionUserId = uid
    }
  }

  /// eBook-Lesesession — erst bei Reader/eBook-Refresh, nicht beim Kaltstart.
  private func ensureEbookLocalSessionIfNeeded() {
    let uid =
      UserDefaults.standard.string(forKey: Keys.sessionUserId)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !uid.isEmpty, let account = cacheAccountURL() else { return }
    sessionUserId = uid
    EbookLocalStore.updateActiveSession(account: account, userId: uid)
    PlayerTranscriptCacheStore.updateActiveAccount(account)
  }

  /// Bücher-Katalog + Home-Regale aus dem letzten Server-Stand (Tab-Wechsel / Bibliothekswahl).
  private func restoreBooksCatalogAndHomeFromLocalStore(libraryIdOverride: String? = nil) {
    restoreHomeLaunchStateFromLocalStore(libraryIdOverride: libraryIdOverride)
    restoreBooksCatalogPagesFromLocalStore(libraryIdOverride: libraryIdOverride)
  }

  /// Lädt gespeicherte Podcast-Folgen (recent-episodes oder Expand-Fallback) aus der lokalen Server-Kopie.
  private func applyPodcastListFromLocalStore(libraryId: String) {
    let lid = libraryId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty, let context = currentLocalLibraryMainContext() else { return }
    guard let cached = LocalLibraryQueries.podcastEpisodes(context: context, libraryId: lid), !cached.items.isEmpty
    else { return }
    podcastEpisodes = unplayedEpisodesForNewFeed(ABSPodcastEpisodeListItem.dedupeRows(cached.items))
    podcastLibraryTotal = max(cached.total, podcastEpisodes.count)
    podcastEpisodesPagingFromRecentAPI = cached.pagingFromRecentAPI
    podcastLibraryPage = cached.pagingFromRecentAPI ? (podcastEpisodes.count + 39) / 40 : 1
  }

  /// Podcast-Bibliothek aus UserDefaults (Kaltstart, vor Katalog-Restore).
  private func restorePodcastLibrarySelectionFromLocalStore(libraryIdOverride: String? = nil) {
    if !libraries.isEmpty, sortedPodcastLibraries.isEmpty {
      clearPodcastLibraryStateWithoutPersistingNone()
      return
    }
    let libId =
      (libraryIdOverride ?? UserDefaults.standard.string(forKey: Keys.podcastsLibrary))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone {
      selectedPodcastLibrary = nil
      return
    }
    guard !libId.isEmpty else { return }
    if selectedPodcastLibrary == nil || selectedPodcastLibrary?.id != libId {
      selectedPodcastLibrary =
        libraries.first(where: { $0.id == libId && $0.isPodcastLibrary })
        ?? ABSLibrary(id: libId, name: String(localized: "Podcasts"), mediaType: "podcast", displayOrder: nil)
    } else {
      enrichSelectedLibrariesFromCachedList()
    }
  }

  func restorePodcastCatalogFromLocalStore(libraryIdOverride: String? = nil) {
    if !libraries.isEmpty, sortedPodcastLibraries.isEmpty {
      clearPodcastLibraryStateWithoutPersistingNone()
      return
    }
    let libId =
      (libraryIdOverride ?? UserDefaults.standard.string(forKey: Keys.podcastsLibrary))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if libId == Keys.librarySelectionNone {
      selectedPodcastLibrary = nil
      podcastEpisodes = []
      podcastLibraryPage = 0
      podcastLibraryTotal = 0
      return
    }
    guard !libId.isEmpty else {
      podcastEpisodes = []
      podcastLibraryPage = 0
      podcastLibraryTotal = 0
      return
    }
    if selectedPodcastLibrary == nil || selectedPodcastLibrary?.id != libId {
      selectedPodcastLibrary = ABSLibrary(id: libId, name: String(localized: "Podcasts"), mediaType: "podcast", displayOrder: nil)
      podcastEpisodes = []
      podcastLibraryPage = 0
      podcastLibraryTotal = 0
      applyPodcastListFromLocalStore(libraryId: libId)
    } else if podcastEpisodes.isEmpty {
      applyPodcastListFromLocalStore(libraryId: libId)
    }
    if let context = currentLocalLibraryMainContext(),
      let rows = LocalLibraryQueries.podcastShows(context: context, libraryId: libId)
    {
      podcastShows = sortedPodcastShows(rows)
    }
    if !startShelves.isEmpty, !isNetworkReachable, !offlineHomeUIActive {
      repairContinueListeningShelfFromLocalProgressOnly()
    }
  }

  /// Vereinigt **alle** lokalen Quellen (wie `mergedLocalCatalogBooks()` für Bücher) statt nur eine
  /// einzelne `@Published`-Liste zurückzugeben — sonst fehlt eine Folge, sobald `podcastEpisodes` gerade
  /// einen (Show-)Ausschnitt statt der vollen Menge hält.
  private func continuePodcastEpisodeMetadataPool() -> [ABSPodcastEpisodeListItem] {
    var byKey: [String: ABSPodcastEpisodeListItem] = [:]
    func add(_ list: [ABSPodcastEpisodeListItem]) {
      for episode in list {
        let key = episode.canonicalDedupeKey
        if let existing = byKey[key] {
          byKey[key] = episode.preferringRicherMetadata(than: existing)
        } else {
          byKey[key] = episode
        }
      }
    }
    add(mergedLocalPodcastEpisodes())
    // Downloads immer dazu — verlässliche Metadaten auch offline, bevor die Folgenliste je geladen/gecacht wurde.
    add(podcastEpisodesFromLocalDownloadManifests(showId: nil))
    if let context = currentLocalLibraryMainContext(),
      let cached = LocalLibraryQueries.itemsInProgressPayload(context: context, limit: 200)?.podcastEpisodes
    {
      add(cached)
    }
    return Array(byKey.values)
  }

  /// Wie `localContinueAudiobookBookCandidates()`: die Bibliotheks-ID grenzt nur zusätzlich ein, wenn sie
  /// aufgelöst werden konnte — sie ist nie ein Total-Blocker (z. B. Kaltstart offline vor Podcasts-Tab-Besuch).
  private func localContinuePodcastEpisodeCandidates() -> [ABSPodcastEpisodeListItem] {
    var pool: [ABSPodcastEpisodeListItem] = []
    for e in continuePodcastEpisodeMetadataPool() {
      guard let p = progressByItemId[e.progressLookupKey], !p.isFinished, p.currentTime > 2 else { continue }
      pool.append(e)
    }
    if let plid = resolvedPodcastLibraryId() {
      let activePods = activePodcastLibraryIdSet
      pool = pool.filter { row in
        guard let rowLib = Self.normalizedLibraryId(row.libraryId) else { return true }
        if !activePods.isEmpty { return activePods.contains(rowLib) }
        return rowLib == plid
      }
    }
    return dedupePodcastEpisodesForHomeContinueList(pool)
  }

  func applyAuthorizeSession(_ auth: ABSLoginResponse, persistToDisk: Bool = true) {
    // Server hat die Session akzeptiert.
    resetSessionExpiry()
    applyAuthorizeUser(auth.user, persistToDisk: persistToDisk)
    if let settings = auth.serverSettings {
      serverSettings = settings
    }
    if let libId = auth.userDefaultLibraryId?.trimmingCharacters(in: .whitespacesAndNewlines),
      !libId.isEmpty
    {
      UserDefaults.standard.set(libId, forKey: Keys.userDefaultLibraryId)
    }
    if persistToDisk {
      syncStoredAccountFromSession()
    }
    loadM4BEncodeJobs()
  }

  var isSessionGuest: Bool {
    sessionUserType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "guest"
  }

  var sessionAccountTypeLabel: String {
    let t = sessionUserType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !t.isEmpty else { return String(localized: "User") }
    return t.prefix(1).uppercased() + t.dropFirst()
  }

  /// Nach `await c.authorize()` in Aktionen (Fertig markieren, Reset, eBook-Sync): nur übernehmen,
  /// wenn Account-Epoche und Client noch dieselben sind und die Antwort zum aktiven User gehört —
  /// sonst landet Fortschritt von Account A im Zustand (und SwiftData) von Account B.
  /// Login/Bootstrap prüfen selbst (dort ist `sessionUserId` noch leer bzw. der alte Wert).
  func isAuthorizeResponseCurrent(_ user: ABSUser, epoch: UInt, client c: ABSAPIClient) -> Bool {
    guard accountSessionEpoch == epoch, client === c else { return false }
    let active = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    return active.isEmpty || active == user.id
  }

  func applyAuthorizeUser(_ user: ABSUser, persistToDisk: Bool = true) {
    isServerRoot = user.isRoot
    isServerAdmin = user.isAdmin
    canUpdateLibrary = user.canUpdate
    canDeleteLibrary = user.canDelete
    canUploadToLibrary = user.canUpload && user.canUpdate
    if transcriptPrefetcher.sharing.wouldGainFromAnotherRun { transcriptPrefetcher.restart() }
    sessionUserId = user.id
    sessionUsername = user.username
    sessionUserType = user.type ?? "user"
    UserDefaults.standard.set(user.id, forKey: Keys.sessionUserId)
    EbookLocalStore.updateActiveSession(account: cacheAccountURL(), userId: user.id)
    PlayerTranscriptCacheStore.updateActiveAccount(cacheAccountURL())
    // `/authorize`/Login liefern die vollständige Liste — serverseitig gelöschte Keys entfernen.
    applyUserProgress(user.mediaProgress, persistToDisk: persistToDisk, isCompleteServerList: true)
    // `sessionUserId` steht erst hier sicher fest — Ausstehendes dieses Accounts vor dem Merge laden.
    loadPendingBookmarkChanges()
    applyUserBookmarks(user.bookmarks, persistToDisk: persistToDisk)
    // Server hat geantwortet: guter Moment, Ausstehendes nachzuschicken.
    schedulePendingBookmarkFlushIfNeeded()
    // Frühere fehlgeschlagene Resets: Discard-Keys die den Server-Stand lokal ausblenden reparieren.
    let progressSnapshot = user.mediaProgress
    refreshDisplayedListeningStats()
    Task { await self.flushPendingOfflineListeningTime() }
    Task { await self.repairStuckDiscardedProgressKeys(from: progressSnapshot) }
  }

  /// Discard-Keys, die noch auf dem Server existieren (Reset kam nie an), nachlöschen oder Schutz lösen.
  private func repairStuckDiscardedProgressKeys(from mediaProgress: [ABSUserMediaProgress]?) async {
    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return }
    let stuck = (mediaProgress ?? []).filter { row in
      let key = row.progressLookupKey
      guard isProgressKeyDiscarded(key) else { return false }
      // Während eines laufenden Resets nicht eingreifen.
      guard !suppressedContinueListeningKeys.contains(key) else { return false }
      // Nach dem Reset aktualisiert = echter Fortschritt (z. B. im Web) — nie löschen, Marker aufheben.
      guard isStaleDiscardedServerRow(row) else {
        clearDiscardedProgressKey(key)
        return false
      }
      return true
    }
    guard !stuck.isEmpty else { return }

    var changed = false
    for row in stuck {
      let key = row.progressLookupKey
      do {
        try await c.deleteMediaProgressForLibraryItem(
          libraryItemId: row.libraryItemId,
          episodeId: row.episodeId,
          preferredRowIds: [
            row.mediaProgressServerId,
            row.idForMediaProgressDeleteRequest,
          ].compactMap { $0 }
        )
        if try await c.fetchMediaProgress(
          libraryItemId: row.libraryItemId, episodeId: row.episodeId) == nil
        {
          clearDiscardedProgressKey(key)
          progressByItemId.removeValue(forKey: key)
          changed = true
        } else {
          // Delete wirkte nicht — lokalen Filter lösen, Server-Stand wieder zeigen.
          clearDiscardedProgressKey(key)
          progressByItemId[key] = row
          changed = true
        }
      } catch {
        clearDiscardedProgressKey(key)
        progressByItemId[key] = row
        changed = true
      }
    }
    if changed {
      syncContinueListeningShelvesWithProgress()
      await persistProgressToLocalStoreNow()
      persistHomeShelvesSnapshot()
    }
  }

  func fetchServerUsers() async throws -> [ABSAdminUserSummary] {
    guard isServerRoot, let c = client else { return [] }
    return try await c.serverUsers()
  }

  func fetchServerOnlineUserIds() async throws -> Set<String> {
    guard isServerRoot, let c = client else { return [] }
    return try await c.serverOnlineUserIds()
  }

  func fetchServerUserDetail(userId: String) async throws -> ABSAdminUserDetail {
    guard isServerRoot, let c = client else {
      throw ABSAPIError.emptyBody
    }
    let data = try await c.serverUserDetailData(userId: userId)
    var detail = try ABSAdminUserDetail.decode(data: data)
    let enriched = await enrichAdminMediaProgressRows(detail.mediaProgress, client: c)
    detail = ABSAdminUserDetail(
      id: detail.id,
      username: detail.username,
      type: detail.type,
      lastSeen: detail.lastSeen,
      mediaProgress: enriched
    )
    return detail
  }

  private func localDisplayMetadataForAdminProgress(
    libraryItemId: String,
    episodeId: String?
  ) -> (title: String, author: String)? {
    let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !eid.isEmpty {
      for ep in podcastEpisodes where ep.libraryItemId == libraryItemId && ep.episodeId == eid {
        return (ep.episodeTitle, ep.showTitle)
      }
      // Nur Show lokal → Show-Name als Autor, Titel bleibt Placeholder (Netz-Enrichment für Episode).
      if let show = (podcastShows + podcastSearchBooks).first(where: { $0.id == libraryItemId }) {
        let showTitle = show.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("—", showTitle.isEmpty ? "—" : showTitle)
      }
      return nil
    }
    for b in mergedLocalCatalogBooks() + podcastShows + podcastSearchBooks
    where b.id == libraryItemId
    {
      return (b.displayTitle, b.displayAuthorsCardLine)
    }
    return nil
  }

  private func mergeAdminProgressRowMetadata(
    _ row: ABSAdminMediaProgressRow,
    title: String,
    author: String
  ) -> ABSAdminMediaProgressRow {
    if row.needsEpisodeTitleResolution {
      // Episoden: Titel immer überschreiben, sobald ein echter Episoden-Titel da ist.
      let titleTrim = title.trimmingCharacters(in: .whitespacesAndNewlines)
      let useTitle = !titleTrim.isEmpty && titleTrim != "—"
      return row.replacingDisplayMetadata(
        title: useTitle ? titleTrim : nil,
        author: row.needsAuthorEnrichment || useTitle ? author : nil
      )
    }
    return row.withDisplayMetadata(
      title: row.needsTitleEnrichment ? title : row.resolvedDisplayTitle,
      author: row.needsAuthorEnrichment ? author : row.resolvedDisplayAuthor
    )
  }

  private func enrichAdminMediaProgressRows(
    _ rows: [ABSAdminMediaProgressRow],
    client: ABSAPIClient
  ) async -> [ABSAdminMediaProgressRow] {
    guard !rows.isEmpty else { return rows }
    var out: [ABSAdminMediaProgressRow] = []
    out.reserveCapacity(rows.count)
    var pending: [ABSAdminMediaProgressRow] = []
    for row in rows {
      var working = row
      if working.needsDisplayMetadataEnrichment || working.needsEpisodeTitleResolution,
        let meta = localDisplayMetadataForAdminProgress(
          libraryItemId: row.libraryItemId,
          episodeId: row.episodeId
        )
      {
        working = mergeAdminProgressRowMetadata(working, title: meta.title, author: meta.author)
      }

      let localEpisodeResolved: Bool = {
        guard working.needsEpisodeTitleResolution else { return false }
        let eid = working.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !eid.isEmpty else { return false }
        return podcastEpisodes.contains {
          $0.libraryItemId == working.libraryItemId
            && $0.episodeId == eid
            && !$0.episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && $0.episodeTitle == working.title
        }
      }()

      if working.needsEpisodeTitleResolution {
        if localEpisodeResolved {
          out.append(working)
        } else {
          pending.append(working)
        }
      } else if working.needsDisplayMetadataEnrichment {
        pending.append(working)
      } else {
        out.append(working)
      }
    }
    guard !pending.isEmpty, isNetworkReachable else {
      out.append(contentsOf: pending)
      return out.sorted {
        ($0.lastUpdate ?? 0) > ($1.lastUpdate ?? 0)
      }
    }
    await withTaskGroup(of: (Int, ABSAdminMediaProgressRow).self) { group in
      for (index, row) in pending.enumerated() {
        group.addTask { [weak self] in
          guard let self else { return (index, row) }
          let enriched = await self.fetchAdminProgressRowMetadata(row, client: client)
          return (index, enriched)
        }
      }
      var fetched: [(Int, ABSAdminMediaProgressRow)] = []
      fetched.reserveCapacity(pending.count)
      for await pair in group {
        fetched.append(pair)
      }
      out.append(contentsOf: fetched.sorted { $0.0 < $1.0 }.map(\.1))
    }
    return out.sorted { ($0.lastUpdate ?? 0) > ($1.lastUpdate ?? 0) }
  }

  private func fetchAdminProgressRowMetadata(
    _ row: ABSAdminMediaProgressRow,
    client: ABSAPIClient
  ) async -> ABSAdminMediaProgressRow {
    do {
      let data = try await client.itemResponseData(id: row.libraryItemId, expanded: true)
      let eid = row.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !eid.isEmpty {
        if let epMeta = ABSAdminMediaProgressRow.episodeMetadata(fromItemJSON: data, episodeId: eid)
        {
          return row.replacingDisplayMetadata(title: epMeta.title, author: epMeta.author)
        }
        // Fallback über Codable-Episodenliste.
        if let item = try? ABSJSON.decoder().decode(ABSBook.self, from: data),
          let episodes = item.media.podcastEpisodes,
          let match = episodes.first(where: {
            $0.id == eid || eid.hasSuffix($0.id) || $0.id.hasSuffix(eid)
          })
        {
          let show = item.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          return row.replacingDisplayMetadata(
            title: match.title,
            author: show.isEmpty ? nil : show
          )
        }
        if let item = try? ABSJSON.decoder().decode(ABSBook.self, from: data) {
          return row.replacingDisplayMetadata(title: nil, author: item.displayTitle)
        }
        return row
      }
      let item = try ABSJSON.decoder().decode(ABSBook.self, from: data)
      return mergeAdminProgressRowMetadata(
        row,
        title: item.displayTitle,
        author: item.displayAuthorsCardLine
      )
    } catch {
      return row
    }
  }

  func fetchServerUserListeningSessions(userId: String) async throws -> ABSListeningSessionsPayload {
    guard isServerRoot, let c = client else {
      return ABSListeningSessionsPayload(total: 0, numPages: 0, page: 0, itemsPerPage: 0, sessions: [])
    }
    return try await c.serverUserListeningSessions(userId: userId)
  }

  func fetchServerLibraryStats(libraryId: String) async throws -> ABSLibraryStatsResponse {
    guard isServerRoot, let c = client else { throw ABSAPIError.emptyBody }
    return try await c.serverLibraryStats(libraryId: libraryId)
  }

  func fetchServerLibraryDetail(libraryId: String) async throws -> ABSLibraryDetailEnvelope {
    guard isServerRoot, let c = client else { throw ABSAPIError.emptyBody }
    return try await c.libraryDetail(id: libraryId, includeFilterData: true)
  }

  func fetchServerLibraryEpisodeDownloads(libraryId: String) async throws -> ABSLibraryEpisodeDownloadsPayload {
    guard isServerRoot, let c = client else { throw ABSAPIError.emptyBody }
    return try await c.libraryEpisodeDownloads(libraryId: libraryId)
  }

  func scanServerLibrary(libraryId: String) async throws {
    guard isServerRoot, let c = client, isNetworkReachable else { return }
    try await c.scanServerLibrary(libraryId: libraryId)
  }

  func startM4BEncode(
    book: ABSBook,
    bitrate: String = "64k",
    codec: String = "aac",
    channels: Int = 2
  ) async {
    guard isServerAdmin || isServerRoot, let c = client else { return }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    if m4bEncodeJobs.contains(where: { $0.id == book.id && $0.isActive }) {
      errorMessage = String(localized: "Conversion already in progress for this title.")
      return
    }
    do {
      try await c.encodeLibraryItemM4B(
        libraryItemId: book.id,
        bitrate: bitrate,
        codec: codec,
        channels: channels
      )
      let job = ServerM4BEncodeJob(
        id: book.id,
        title: book.displayTitle,
        author: book.displayAuthors,
        startedAt: Date(),
        status: .running,
        message: nil
      )
      m4bEncodeJobs.removeAll { $0.id == book.id }
      m4bEncodeJobs.insert(job, at: 0)
      m4bEncodeProgressStore.setPercent(id: book.id, percent: 0)
      persistM4BEncodeJobs()
      ensureM4BAdminSocket()
      ensureM4BEncodePolling()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func cancelM4BEncode(libraryItemId: String) async {
    guard isServerAdmin || isServerRoot, let c = client else { return }
    do {
      try await c.cancelLibraryItemM4BEncode(libraryItemId: libraryItemId)
      updateM4BEncodeJob(id: libraryItemId) { job in
        job.status = .cancelled
        job.message = String(localized: "Cancelled")
      }
      m4bEncodeProgressStore.clear(id: libraryItemId)
      stopM4BAdminSocketIfIdle()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func purgeServerItemsMediaCache() async {
    guard isServerAdmin || isServerRoot, let c = client else { return }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    do {
      try await c.purgeItemsMediaCache()
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  func clearFinishedM4BEncodeJobs() {
    m4bEncodeJobs.removeAll { !$0.isActive }
    persistM4BEncodeJobs()
  }

  private func m4bEncodeJobsStorageKey() -> String {
    guard let u = ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString, !u.isEmpty else {
      return "abstand_m4b_encode_jobs"
    }
    return "abstand_m4b_encode_jobs.\(u)"
  }

  private func loadM4BEncodeJobs() {
    guard let data = UserDefaults.standard.data(forKey: m4bEncodeJobsStorageKey()) else {
      m4bEncodeJobs = []
      return
    }
    m4bEncodeJobs = (try? ABSJSON.decoder().decode([ServerM4BEncodeJob].self, from: data)) ?? []
    if m4bEncodeJobs.contains(where: \.isActive) {
      ensureM4BAdminSocket()
      ensureM4BEncodePolling()
    }
  }

  private func persistM4BEncodeJobs() {
    guard let data = try? ABSJSON.encoder().encode(m4bEncodeJobs) else { return }
    UserDefaults.standard.set(data, forKey: m4bEncodeJobsStorageKey())
  }

  private func updateM4BEncodeJob(id: String, mutate: (inout ServerM4BEncodeJob) -> Void) {
    guard let idx = m4bEncodeJobs.firstIndex(where: { $0.id == id }) else { return }
    mutate(&m4bEncodeJobs[idx])
    persistM4BEncodeJobs()
  }

  func ensureM4BAdminSocket() {
    guard isServerAdmin || isServerRoot else { return }
    guard let base = activeServerURL else { return }
    let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !tok.isEmpty else { return }
    if !m4bSocketBound {
      m4bAdminSocket.onEvent = { [weak self] event in
        Task { @MainActor in
          self?.handleM4BSocketEvent(event)
        }
      }
      m4bAdminSocket.tokenProvider = { [weak self] in self?.token ?? "" }
      // Frischer Bearer über den API-Client (proaktiver JWT-Refresh, nach `invalid_token` erzwungen) —
      // ohne Client bleibt es beim gespeicherten Token.
      m4bAdminSocket.freshTokenProvider = { [weak self] rejected in
        guard let self else { return nil }
        guard let client = self.client else { return self.token }
        return await client.freshBearerToken(rejecting: rejected)
      }
      m4bSocketBound = true
    }
    m4bAdminSocket.connect(serverURL: base, token: tok)
  }

  private func stopM4BAdminSocketIfIdle() {
    guard !m4bEncodeJobs.contains(where: \.isActive) else { return }
    m4bAdminSocket.disconnect()
  }

  private func handleM4BSocketEvent(_ event: ABSAdminSocketClient.Event) {
    switch event {
    case .taskProgress(let libraryItemId, let percent):
      guard m4bEncodeJobs.contains(where: { $0.id == libraryItemId && $0.isActive }) else { return }
      // Nur ProgressStore — kein Update an `m4bEncodeJobs`, sonst flackert Book Detail / Menü.
      m4bEncodeProgressStore.setPercent(id: libraryItemId, percent: percent)
    case .taskFinished(let libraryItemId, let action, let failed):
      guard action == "encode-m4b" || action.isEmpty || action.contains("m4b") else { return }
      guard m4bEncodeJobs.contains(where: { $0.id == libraryItemId && $0.isActive }) else { return }
      if !failed {
        m4bEncodeProgressStore.setPercent(id: libraryItemId, percent: 100)
      }
      updateM4BEncodeJob(id: libraryItemId) { job in
        job.status = failed ? .failed : .finished
        job.message = failed ? (job.message ?? String(localized: "Failed")) : String(localized: "Done")
      }
      stopM4BAdminSocketIfIdle()
    case .connected, .disconnected:
      break
    }
  }

  private func ensureM4BEncodePolling() {
    guard m4bEncodePollTask == nil else { return }
    m4bEncodePollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        let active = await MainActor.run { self.m4bEncodeJobs.filter(\.isActive) }
        if active.isEmpty {
          await MainActor.run {
            self.m4bEncodePollTask = nil
            self.stopM4BAdminSocketIfIdle()
          }
          return
        }
        for job in active {
          await self.refreshM4BEncodeJobStatus(jobId: job.id)
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
      }
      await MainActor.run { self?.m4bEncodePollTask = nil }
    }
  }

  private func refreshM4BEncodeJobStatus(jobId: String) async {
    guard let c = client else { return }
    do {
      let item = try await c.item(id: jobId, expanded: true)
      if item.isSingleM4BAudiobook {
        m4bEncodeProgressStore.setPercent(id: jobId, percent: 100)
        updateM4BEncodeJob(id: jobId) { job in
          job.status = .finished
          job.message = String(localized: "Done")
        }
        stopM4BAdminSocketIfIdle()
        return
      }
      // Nach 6 Stunden ohne M4B: als fehlgeschlagen markieren.
      if let started = m4bEncodeJobs.first(where: { $0.id == jobId })?.startedAt,
        Date().timeIntervalSince(started) > 6 * 3600
      {
        updateM4BEncodeJob(id: jobId) { job in
          job.status = .failed
          job.message = String(localized: "Timed out waiting for conversion")
        }
        m4bEncodeProgressStore.clear(id: jobId)
        stopM4BAdminSocketIfIdle()
      }
    } catch {
      // Netzwerkfehler beim Poll — Job weiterlaufen lassen.
    }
  }

  func bookmarks(for libraryItemId: String) -> [ABSAudioBookmark] {
    bookmarks
      .filter { $0.libraryItemId == libraryItemId }
      .sorted { $0.time < $1.time }
  }

  func bookHasSupplementalEpub(_ book: ABSBook) -> Bool {
    book.hasSupplementalEpub
  }

  /// Ein bereits lokal gespeichertes eBook bleibt auch ohne Serververbindung lesbar.
  /// Bereits heruntergeladenes EPUB (kein Download) — Quelle für den eBook-Text im Teleprompter.
  func cachedEpubURL(libraryItemId: String) -> URL? {
    guard let cached = EbookLocalStore.cachedEbookIfPresent(account: cacheAccountURL(), libraryItemId: libraryItemId),
      cached.format == .epub
    else { return nil }
    return cached.url
  }

  func cachedEbookFormat(libraryItemId: String) -> ABSEbookFormat? {
    EbookLocalStore.cachedEbookIfPresent(
      account: cacheAccountURL(),
      libraryItemId: libraryItemId
    )?.format
  }

  /// EPUB oder PDF öffnen: lokaler Cache zuerst, sonst Download vom Server.
  func openAttachedEbook(for book: ABSBook) async {
    ensureEbookLocalSessionIfNeeded()
    isPreparingEbook = true
    errorMessage = nil
    defer { isPreparingEbook = false }

    if mayUseServerNetwork, isNetworkReachable {
      await refreshProgressFromServer()
    }

    if let account = cacheAccountURL(),
      let cached = EbookLocalStore.cachedEbookIfPresent(account: account, libraryItemId: book.id)
    {
      let meta = EbookLocalStore.loadDownloadMeta(
        account: account, libraryItemId: book.id, format: cached.format)
      let title = meta?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
      EbookLocalStore.rememberKnownFormat(cached.format, libraryItemId: book.id)
      prepareEbookOpenFromServer(libraryItemId: book.id, format: cached.format)
      ebookReaderSession = EbookReaderPresentation(
        title: (title?.isEmpty == false ? title! : book.displayTitle),
        author: book.displayAuthors,
        libraryItemId: book.id,
        localFileURL: cached.url,
        format: cached.format,
        serverResumeProgression: ebookResumeProgressionForReader(libraryItemId: book.id)
      )
      return
    }

    guard mayUseServerNetwork, isNetworkReachable, let c = client, let account = cacheAccountURL() else {
      errorMessage =
        String(localized: "No server connection. Open the eBook once while online to cache it on this device.")
      return
    }

    do {
      var resolved = book
      if resolved.readableAttachedEbook == nil {
        if let expanded = await loadBookDetail(id: book.id) {
          resolved = expanded
        }
      }
      guard let (ino, format) = resolved.readableAttachedEbook else {
        errorMessage = String(localized: "No eBook or PDF file is available for this audiobook.")
        return
      }
      EbookLocalStore.rememberKnownFormat(format, libraryItemId: resolved.id)
      rememberEbookFormatsFromCatalog([resolved])
      try EbookLocalStore.ensureAccountDirs(account: account)
      let fileURL = EbookLocalStore.ebookFileURL(
        account: account, libraryItemId: resolved.id, format: format)
      if !EbookLocalStore.hasCachedEbook(account: account, libraryItemId: resolved.id, format: format) {
        _ = try await c.downloadEbookFile(
          itemId: resolved.id,
          ino: ino,
          format: format,
          to: fileURL.deletingPathExtension()
        )
        try EbookLocalStore.saveDownloadMeta(
          account: account,
          meta: EbookDownloadMeta(
            libraryItemId: resolved.id,
            ino: ino,
            format: format,
            title: resolved.displayTitle
          )
        )
      }
      prepareEbookOpenFromServer(libraryItemId: resolved.id, format: format)
      ebookReaderSession = EbookReaderPresentation(
        title: resolved.displayTitle,
        author: resolved.displayAuthors,
        libraryItemId: resolved.id,
        localFileURL: fileURL,
        format: format,
        serverResumeProgression: ebookResumeProgressionForReader(libraryItemId: resolved.id)
      )
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  /// Lesefortschritt (0…1): Hilfs-Cache sofort; Server-PATCH nur wenn Hörbuch-Fortschritt nicht gefährdet wird.
  func scheduleEbookProgressSync(libraryItemId: String, fraction: Double) {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    let f = min(1, max(0, fraction))
    guard !id.isEmpty, f > 0.001 else { return }
    if EbookLocalStore.isMarkedFinished(libraryItemId: id), f < 0.995 {
      return
    }
    EbookLocalStore.saveProgressFraction(f, libraryItemId: id)
    if let last = lastSyncedEbookFractionByItemId[id], abs(last - f) < 0.003 { return }
    pendingEbookProgressSync = (id, f)
    // Während aktiver Hörbuch-Play-Session kein `PATCH` — wartet auf Pause/Close.
    guard !shouldDeferEbookProgressServerPatch(libraryItemId: id) else { return }
    ebookProgressSyncTask?.cancel()
    ebookProgressSyncTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 450_000_000)
      guard !Task.isCancelled else { return }
      await self?.pushPendingEbookProgressSyncIfSafe()
    }
  }

  /// Reader geschlossen: letzten Stand senden (ohne `/authorize` — der überschreibt laufenden Hör-Fortschritt).
  func flushEbookProgressSync() {
    ebookProgressSyncTask?.cancel()
    ebookProgressSyncTask = nil
    Task { @MainActor [weak self] in
      await self?.pushPendingEbookProgressSyncIfSafe()
      self?.refreshEbookContinueReadingShelf()
    }
  }

  /// eBook-PATCH nur wenn keine offene Hörbuch-Session und Hörbuch-Felder mitgeschickt werden können.
  private func pushPendingEbookProgressSyncIfSafe() async {
    guard let pending = pendingEbookProgressSync else { return }
    if shouldDeferEbookProgressServerPatch(libraryItemId: pending.libraryItemId) { return }
    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return }
    guard
      let patch = patchPreservingAudiobookFields(
        libraryItemId: pending.libraryItemId,
        ebookProgress: pending.fraction
      )
    else { return }
    let epoch = accountSessionEpoch
    do {
      try await c.patchProgress(libraryItemId: pending.libraryItemId, patch: patch)
      // Account während des PATCH gewechselt: Ergebnis nicht in den Zustand des neuen Accounts schreiben.
      guard accountSessionEpoch == epoch, client === c else { return }
      lastSyncedEbookFractionByItemId[pending.libraryItemId] = pending.fraction
      pendingEbookProgressSync = nil
      mergeEbookProgressIntoRow(libraryItemId: pending.libraryItemId, fraction: pending.fraction)
      refreshEbookContinueReadingShelf()
    } catch {
      AppLog.library.error(
        "eBook progress flush failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Hörbuch-Play-Session läuft — eBook-`PATCH` würde Session/Fortschritt stören.
  private func shouldDeferEbookProgressServerPatch(libraryItemId: String) -> Bool {
    guard player.isRemotePlaySessionActive,
      player.activeBook?.id == libraryItemId,
      (player.activePlaybackEpisodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    return true
  }

  /// Titel mit Hörbuch-Spur: `PATCH` nur mit `currentTime`/`duration` — sonst `nil` (nur lokaler eBook-Cache).
  private func itemNeedsAudiobookFieldsInEbookProgressPatch(libraryItemId: String) -> Bool {
    if isActivelyPlayingMedia(libraryItemId: libraryItemId, episodeId: nil) { return true }
    if let row = progressByItemId[libraryItemId], row.episodeId == nil {
      if row.isFinished || row.currentTime > 0.5 || row.duration > 0 { return true }
    }
    for b in mergedLocalCatalogBooks() where b.id == libraryItemId {
      if b.isPlayableAudiobook { return true }
    }
    return false
  }

  private func audiobookFieldsForEbookProgressPatch(
    libraryItemId: String
  ) -> (currentTime: Double, duration: Double, progress: Double, isFinished: Bool)? {
    if isActivelyPlayingMedia(libraryItemId: libraryItemId, episodeId: nil) {
      let dur = player.totalDuration
      guard dur > 0 else { return nil }
      let pos = max(0, player.globalPosition)
      return (pos, dur, min(1, max(0, pos / dur)), false)
    }
    guard let row = progressByItemId[libraryItemId], row.episodeId == nil else { return nil }
    guard row.currentTime > 0.5 || row.duration > 0 || row.isFinished else { return nil }
    let dur = row.duration
    let prog: Double = {
      if dur > 0 { return min(1, max(0, row.progress > 0 ? row.progress : row.currentTime / dur)) }
      return min(1, max(0, row.progress))
    }()
    return (row.currentTime, dur, prog, row.isFinished)
  }

  /// Hörbuch-Felder beim eBook-PATCH mitschicken — sonst setzt ABS `currentTime` zurück.
  /// Reine eBook-Items: nur `ebookProgress`. Hörbuch+EPUB ohne bekannte Hörposition: kein PATCH (`nil`).
  private func patchPreservingAudiobookFields(
    libraryItemId: String,
    ebookProgress: Double
  ) -> ABSProgressPatch? {
    var patch = ABSProgressPatch(ebookProgress: ebookProgress)
    guard itemNeedsAudiobookFieldsInEbookProgressPatch(libraryItemId: libraryItemId) else {
      return patch
    }
    guard let fields = audiobookFieldsForEbookProgressPatch(libraryItemId: libraryItemId) else {
      return nil
    }
    patch.currentTime = fields.currentTime
    if fields.duration > 0 {
      patch.duration = fields.duration
      patch.progress = fields.progress
    }
    patch.isFinished = fields.isFinished
    return patch
  }

  /// Anzeige: Server/`authorize`-Cache plus On-Device-Hilfs-Fortschritt (Maximum).
  func ebookDisplayProgressFraction(libraryItemId: String, format: ABSEbookFormat? = nil) -> Double? {
    _ = format
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    if let pending = pendingEbookProgressOverrideByItemId[id] {
      let clamped = min(1, max(0, pending))
      if clamped >= 0.995 { return 1.0 }
      return clamped > 0.005 ? clamped : nil
    }
    let serverF = progressByItemId[id]?.ebookProgress
    let localF = EbookLocalStore.loadProgressFraction(libraryItemId: id)
    let f = [serverF, localF].compactMap { $0 }.max()
    guard let f, f > 0.005 else { return nil }
    let clamped = min(1, max(0, f))
    if clamped >= 0.995 { return 1.0 }
    return clamped
  }

  /// Listen-Metadaten für eBooks (Prozent aus Server-Fortschritt).
  func ebookProgressMetadataLabel(libraryItemId: String) -> String? {
    guard let f = ebookDisplayProgressFraction(libraryItemId: libraryItemId), f < 0.995 else { return nil }
    return String(localized: "\(Int((f * 100).rounded()))% read")
  }

  /// Play-/Read-Button-Beschriftung aus Server-Fortschritt.
  func ebookOpenPillCaption(libraryItemId: String) -> String {
    guard let f = ebookDisplayProgressFraction(libraryItemId: libraryItemId) else { return String(localized: "Read") }
    if f >= 0.995 { return String(localized: "Finished") }
    if f > 0.005 { return String(localized: "Continue reading") }
    return String(localized: "Read")
  }

  /// Resume beim Öffnen: Maximum aus Server (`/authorize`) und On-Device-Hilfs-Cache.
  func ebookResumeProgressionForReader(libraryItemId: String) -> Double? {
    let serverF = progressByItemId[libraryItemId]?.ebookProgress
    let localF = EbookLocalStore.loadProgressFraction(libraryItemId: libraryItemId)
    guard let f = [serverF, localF].compactMap({ $0 }).filter({ $0 > 0.005 }).max(),
      f < 0.995
    else { return nil }
    let clamped = min(1, max(0, f))
    EbookLocalStore.saveProgressFraction(clamped, libraryItemId: libraryItemId)
    return clamped
  }

  /// Lesefortschritt, den der Server meldet (ohne lokalen Hilfs-Cache) — für den Abgleich beim Öffnen,
  /// wenn lokal schon ein seitengenauer Locator liegt. `nil` bei fertig gelesen, ohne Stand oder wenn
  /// der lokale Stand noch nicht gesendet wurde (dann ist er der neuere).
  func serverEbookFractionForReader(libraryItemId: String) -> Double? {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    if let pending = pendingEbookProgressSync, pending.libraryItemId == id { return nil }
    guard let f = progressByItemId[id]?.ebookProgress, f.isFinite, f > 0.005, f < 0.995 else { return nil }
    return min(1, f)
  }

  /// Vor dem Öffnen: kein Locator löschen — seitengenaues Resume bleibt lokal erhalten.
  private func prepareEbookOpenFromServer(libraryItemId: String, format: ABSEbookFormat) {
    _ = libraryItemId
    _ = format
  }

  /// Gespeicherter Readium-Locator (seitengenau), falls vorhanden.
  func ebookResumeLocatorForReader(libraryItemId: String, format: ABSEbookFormat) -> Locator? {
    ensureEbookLocalSessionIfNeeded()
    return EbookLocalStore.loadReadiumLocator(libraryItemId: libraryItemId, format: format)
  }

  /// Nur `ebookProgress` in bestehender Zeile aktualisieren — Hörbuch-Felder unangetastet.
  private func mergeEbookProgressIntoRow(libraryItemId: String, fraction: Double?) {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return }
    if let fraction { EbookLocalStore.saveProgressFraction(fraction, libraryItemId: id) }
    if let existing = progressByItemId[id] {
      progressByItemId[id] = ABSUserMediaProgress(
        mediaProgressServerId: existing.mediaProgressServerId,
        libraryItemId: existing.libraryItemId,
        episodeId: existing.episodeId,
        duration: existing.duration,
        progress: existing.progress,
        currentTime: existing.currentTime,
        isFinished: existing.isFinished,
        lastUpdate: existing.lastUpdate,
        ebookProgress: fraction ?? existing.ebookProgress,
        ebookLocation: existing.ebookLocation
      )
    } else if let fraction {
      progressByItemId[id] = ABSUserMediaProgress(
        libraryItemId: id,
        episodeId: nil,
        duration: 0,
        progress: 0,
        currentTime: 0,
        isFinished: false,
        lastUpdate: nil,
        ebookProgress: fraction
      )
    }
    persistProgressToLocalStore()
  }

  private func syncEbookFractionCacheFromAuthorizeRow(_ progress: ABSUserMediaProgress) {
    guard (progress.episodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let f = progress.ebookProgress, f > 0.001
    else { return }
    let id = progress.libraryItemId
    // Pending Mark-as-read / Reset nicht durch veralteten authorize-Stand überschreiben.
    if let pending = pendingEbookProgressOverrideByItemId[id] {
      if abs(pending - f) <= 0.01 || (pending >= 0.995 && f >= 0.995)
        || (pending <= 0.005 && f <= 0.005)
      {
        pendingEbookProgressOverrideByItemId.removeValue(forKey: id)
      } else {
        return
      }
    }
    // Unverändert gegenüber dem zuletzt übernommenen Stand: kein Datei-Read/-Write auf dem Main Thread.
    if let last = lastSyncedEbookFractionByItemId[id], abs(last - f) < 0.0005 { return }
    if let localF = EbookLocalStore.loadProgressFraction(libraryItemId: id),
      localF >= 0.995, f < 0.995
    { return }
    EbookLocalStore.saveProgressFraction(f, libraryItemId: id)
    lastSyncedEbookFractionByItemId[id] = f
  }

  /// eBook als gelesen markieren (100 %), Reader schließen, aus Continue Reading entfernen.
  func markEbookAsFinished(libraryItemId: String, format: ABSEbookFormat) async {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return }
    ebookProgressSyncTask?.cancel()
    ebookProgressSyncTask = nil
    pendingEbookProgressSync = nil
    let fraction = 1.0
    pendingEbookProgressOverrideByItemId[id] = fraction
    EbookLocalStore.clearReadiumLocator(libraryItemId: id, format: format)
    EbookLocalStore.saveProgressFraction(fraction, libraryItemId: id, markFinished: true)
    lastSyncedEbookFractionByItemId[id] = fraction
    mergeEbookProgressIntoRow(libraryItemId: id, fraction: fraction)
    if ebookReaderSession?.libraryItemId == id {
      ebookReaderSession = nil
    }
    persistHomeShelvesSnapshot()
    refreshEbookContinueReadingShelf()
    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return }
    guard let patch = patchPreservingAudiobookFields(libraryItemId: id, ebookProgress: fraction) else { return }
    let epoch = accountSessionEpoch
    do {
      try await c.patchProgress(libraryItemId: id, patch: patch)
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeUser(auth.user)
      // Nach erfolgreichem Sync Override freigeben, falls authorize schon mitzieht.
      if let serverF = progressByItemId[id]?.ebookProgress, serverF >= 0.995 {
        pendingEbookProgressOverrideByItemId.removeValue(forKey: id)
      }
      refreshEbookContinueReadingShelf()
    } catch {
      AppLog.library.error(
        "eBook progress sync failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Lesezeichen zurücksetzen: Server-PATCH + Hilfs-Cache löschen.
  func resetEbookReadingProgress(libraryItemId: String, format: ABSEbookFormat) async {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { return }
    ebookProgressSyncTask?.cancel()
    ebookProgressSyncTask = nil
    pendingEbookProgressSync = nil
    pendingEbookProgressOverrideByItemId[id] = 0
    lastSyncedEbookFractionByItemId.removeValue(forKey: id)
    EbookLocalStore.clearReadiumLocator(libraryItemId: id, format: format)
    EbookLocalStore.clearProgressFraction(libraryItemId: id)
    mergeEbookProgressIntoRow(libraryItemId: id, fraction: 0)
    refreshEbookContinueReadingShelf()
    guard mayUseServerNetwork, isNetworkReachable, let c = client else { return }
    guard let patch = patchPreservingAudiobookFields(libraryItemId: id, ebookProgress: 0) else { return }
    let epoch = accountSessionEpoch
    do {
      try await c.patchProgress(libraryItemId: id, patch: patch)
      let auth = try await c.authorize()
      // Account während des Requests gewechselt: Antwort nicht in den neuen Account übernehmen.
      guard isAuthorizeResponseCurrent(auth.user, epoch: epoch, client: c) else { return }
      applyAuthorizeUser(auth.user)
      if let serverF = progressByItemId[id]?.ebookProgress, serverF <= 0.005 {
        pendingEbookProgressOverrideByItemId.removeValue(forKey: id)
      } else if progressByItemId[id]?.ebookProgress == nil {
        pendingEbookProgressOverrideByItemId.removeValue(forKey: id)
      }
      // authorize kann noch 100 % liefern — Override hält Display/Merge auf 0, bis Server nachzieht.
      mergeEbookProgressIntoRow(libraryItemId: id, fraction: 0)
      EbookLocalStore.clearProgressFraction(libraryItemId: id)
      refreshEbookContinueReadingShelf()
    } catch {
      AppLog.library.warning(
        "eBook finished sync failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  func defaultBookmarkTitle(atSeconds time: Int) -> String {
    let t = max(0, time)
    if t >= 3600 { return formatPlaybackDurationShortHuman(Double(t)) }
    return formatPlaybackTime(Double(t))
  }

  /// Lesezeichen anlegen (nur Hörbücher, nicht Podcast-Folgen). Zuerst lokal und dauerhaft vorgemerkt, dann an den
  /// Server geschickt; ohne Verbindung holt `flushPendingBookmarkChanges` das später nach.
  /// - Returns: `false` nur, wenn der Server das Lesezeichen endgültig abgelehnt hat (z. B. Buch gelöscht).
  @discardableResult
  func createBookmark(libraryItemId: String, time: Int, title: String) async -> Bool {
    let lid = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { return false }
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let finalTitle = trimmedTitle.isEmpty ? defaultBookmarkTitle(atSeconds: time) : trimmedTitle
    errorMessage = nil
    let change = PendingBookmarkChange(
      kind: .create,
      libraryItemId: lid,
      time: time,
      title: finalTitle,
      createdAt: Self.nowMs()
    )
    recordPendingBookmarkChange(change)
    let rejected = await sendPendingBookmarkChanges().rejected
    if let error = rejected[change.id] {
      publishErrorUnlessBenignCancellation(error)
      return false
    }
    return true
  }

  /// Lesezeichen löschen — wie `createBookmark` erst lokal, der Server folgt sofort oder beim nächsten Online-Gehen.
  func deleteBookmark(_ bookmark: ABSAudioBookmark) async {
    errorMessage = nil
    let change = PendingBookmarkChange(
      kind: .delete,
      libraryItemId: bookmark.libraryItemId,
      time: bookmark.time,
      title: bookmark.title,
      createdAt: bookmark.createdAt
    )
    recordPendingBookmarkChange(change)
    let rejected = await sendPendingBookmarkChanges().rejected
    if let error = rejected[change.id] {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  private func recordPendingBookmarkChange(_ change: PendingBookmarkChange) {
    ensureLocalProgressLoaded()
    pendingBookmarkChanges[change.id] = change
    bookmarks = PendingBookmarkChange.overlaying([change], on: bookmarks)
    persistBookmarksToLocalStore()
  }

  /// Ausstehendes im Hintergrund nachschicken (Online-Übergänge, Vordergrund, nach `/authorize`).
  func schedulePendingBookmarkFlushIfNeeded() {
    guard !pendingBookmarkChanges.isEmpty, !isFlushingPendingBookmarkChanges else { return }
    Task { @MainActor [weak self] in
      await self?.flushPendingBookmarkChanges()
    }
  }

  /// Schickt Ausstehendes und gleicht danach per `/authorize` ab: Ein noch laufendes älteres `/authorize` kennt die
  /// gerade gesendeten Änderungen nicht und würde sie sonst bis zum nächsten Refresh aus der Liste werfen.
  private func flushPendingBookmarkChanges() async {
    guard await sendPendingBookmarkChanges().sentAny else { return }
    await refreshProgressFromServer()
  }

  /// Arbeitet die Warteschlange ab. Einträge verschwinden erst nach Erfolg oder endgültiger Ablehnung; alles andere
  /// (Netz, 5xx, 401) bleibt liegen und wird beim nächsten Anlass wiederholt.
  /// - Returns: `sentAny` = mindestens eine Änderung kam an; `rejected` = endgültige Ablehnungen je `id`.
  private func sendPendingBookmarkChanges() async -> (sentAny: Bool, rejected: [String: Error]) {
    guard !isFlushingPendingBookmarkChanges, mayUseServerNetwork, isNetworkReachable,
      !pendingBookmarkChanges.isEmpty,
      ABSAPIClient.normalizeServerURL(serverURL) != nil,
      !token.isEmpty
    else { return (false, [:]) }
    restoreServerClientIfNeeded()
    guard let c = client else { return (false, [:]) }
    isFlushingPendingBookmarkChanges = true
    defer { isFlushingPendingBookmarkChanges = false }

    var sentAny = false
    var rejected: [String: Error] = [:]
    // Jeder Stand einmal pro Lauf — während des Laufs neu vorgemerkte Änderungen werden mit abgearbeitet.
    var attempted = Set<PendingBookmarkChange>()
    while mayUseServerNetwork, client === c,
      let change = pendingBookmarkChanges.values
        .filter({ !attempted.contains($0) })
        .min(by: { $0.id < $1.id })
    {
      attempted.insert(change)
      do {
        let created = try await sendPendingBookmarkChange(change, client: c)
        sentAny = true
        // Inzwischen überholt (neuere Änderung, Account-Wechsel): Der neuere Stand zählt.
        guard pendingBookmarkChanges[change.id] == change else { continue }
        pendingBookmarkChanges[change.id] = nil
        if let created {
          upsertBookmark(created)
          persistBookmarksToLocalStore()
        }
      } catch {
        if Self.isPermanentBookmarkRejection(error) {
          AppLog.library.warning("Bookmark change rejected: \(error.localizedDescription, privacy: .public)")
          rejected[change.id] = error
          guard pendingBookmarkChanges[change.id] == change else { continue }
          pendingBookmarkChanges[change.id] = nil
          if change.kind == .create {
            bookmarks.removeAll { $0.id == change.id }
            persistBookmarksToLocalStore()
          }
        } else {
          AppLog.library.info("Bookmark sync deferred: \(error.localizedDescription, privacy: .public)")
          // Server antwortet, mag aber nur diesen Eintrag nicht — die übrigen trotzdem versuchen.
          if case ABSAPIError.httpStatus = error { continue }
          break
        }
      }
    }
    return (sentAny, rejected)
  }

  /// - Returns: Das Lesezeichen laut Server, sobald es angelegt ist (`nil` bei Löschen / unlesbarer Antwort).
  private func sendPendingBookmarkChange(
    _ change: PendingBookmarkChange,
    client c: ABSAPIClient
  ) async throws -> ABSAudioBookmark? {
    switch change.kind {
    case .create:
      do {
        return try await c.createBookmark(libraryItemId: change.libraryItemId, time: change.time, title: change.title)
      } catch ABSAPIError.decoding {
        return nil  // Server hat mit 2xx angenommen; der nächste `/authorize` liefert die Zeile.
      } catch ABSAPIError.emptyBody {
        return nil
      }
    case .delete:
      do {
        try await c.deleteBookmark(libraryItemId: change.libraryItemId, time: change.time)
      } catch ABSAPIError.httpStatus(404, _) {
        // Schon weg (oder nur lokal vorgemerkt gewesen) — Ziel erreicht.
      }
      return nil
    }
  }

  /// 4xx bleibt auch beim Wiederholen 4xx (Buch gelöscht, ungültig). Auth und Rate-Limits gehen vorüber.
  private static func isPermanentBookmarkRejection(_ error: Error) -> Bool {
    guard case ABSAPIError.httpStatus(let code, _) = error else { return false }
    return (400 ..< 500).contains(code) && ![401, 403, 408, 429].contains(code)
  }

  private func persistPendingBookmarkChanges() {
    let key = progressGuardStorageKey(base: Keys.pendingBookmarkChanges)
    if pendingBookmarkChanges.isEmpty {
      UserDefaults.standard.removeObject(forKey: key)
    } else if let data = try? ABSJSON.encoder().encode(Array(pendingBookmarkChanges.values)) {
      UserDefaults.standard.set(data, forKey: key)
    }
  }

  /// Persistierten Stand des aktiven Accounts dazuladen (Speicher gewinnt) und in die sichtbare Liste einblenden.
  private func loadPendingBookmarkChanges() {
    let key = progressGuardStorageKey(base: Keys.pendingBookmarkChanges)
    guard let data = UserDefaults.standard.data(forKey: key),
      let stored = try? ABSJSON.decoder().decode([PendingBookmarkChange].self, from: data)
    else { return }
    persistsPendingBookmarkChanges = false
    for change in stored where pendingBookmarkChanges[change.id] == nil {
      pendingBookmarkChanges[change.id] = change
    }
    persistsPendingBookmarkChanges = true
    bookmarks = PendingBookmarkChange.overlaying(pendingBookmarkChanges.values, on: bookmarks)
  }

  /// Nur den Speicher leeren — der persistierte Stand bleibt für den nächsten Sync dieses Accounts erhalten.
  private func clearPendingBookmarkChangesInMemory() {
    persistsPendingBookmarkChanges = false
    pendingBookmarkChanges = [:]
    persistsPendingBookmarkChanges = true
  }

  /// Zur Lesezeichen-Position springen (gleiches Hörbuch: nur Seek, sonst laden und abspielen).
  func jumpToBookmark(_ bookmark: ABSAudioBookmark, autoPlay: Bool = true) async {
    let lid = bookmark.libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { return }
    let at = Double(bookmark.time)
    if player.activeBook?.id == lid,
      (player.activePlaybackEpisodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      player.seek(global: at)
      if autoPlay { player.play() }
      return
    }
    guard let c = client else { return }
    errorMessage = nil
    do {
      let detail = try await c.item(id: lid, expanded: true)
      await play(book: detail, resumeAtOverride: at, autoPlay: autoPlay)
    } catch {
      publishErrorUnlessBenignCancellation(error)
    }
  }

  private func upsertBookmark(_ bookmark: ABSAudioBookmark) {
    bookmarks.removeAll { $0.libraryItemId == bookmark.libraryItemId && $0.time == bookmark.time }
    bookmarks.append(bookmark)
    bookmarks.sort { a, b in
      if a.libraryItemId != b.libraryItemId { return a.libraryItemId < b.libraryItemId }
      return a.time < b.time
    }
  }

  private func persistBookmarksToLocalStore() {
    guard let store = currentLocalLibraryStore() else { return }
    let list = bookmarks
    bookmarksPersistGeneration &+= 1
    let generation = bookmarksPersistGeneration
    Task.detached(priority: .utility) { [weak self] in
      // `self` einmal in ein `let` binden — eine `var`-Capture in nebenläufigem Code ist unter
      // Strict Concurrency nicht prüfbar (Swift 6: Fehler).
      let model = self
      let stillCurrent = await MainActor.run { model?.bookmarksPersistGeneration == generation }
      guard stillCurrent == true else { return }
      do { try await store.replaceAllBookmarks(list) } catch {
        AppLog.library.warning("LocalStore replaceAllBookmarks failed: \(error.localizedDescription, privacy: .public)")
      }
      let stillCurrentAfter = await MainActor.run { model?.bookmarksPersistGeneration == generation }
      if stillCurrentAfter != true {
        await MainActor.run { model?.persistBookmarksToLocalStore() }
      }
    }
  }

  /// Server-/Cache-Stand übernehmen; noch ausstehende lokale Änderungen bleiben darüber erhalten.
  private func applyUserBookmarks(_ list: [ABSAudioBookmark]?, persistToDisk: Bool = true) {
    bookmarks = PendingBookmarkChange.overlaying(pendingBookmarkChanges.values, on: list ?? [])
    guard persistToDisk else { return }
    persistBookmarksToLocalStore()
  }

  /// Neueren `lastUpdate` behalten; bei abweichendem `isFinished` gewinnt die Server-Zeile — außer bei aktiver Wiedergabe / frischerem lokalem „nicht fertig“.
  private func mergedUserMediaProgress(
    existing: ABSUserMediaProgress?,
    incoming: ABSUserMediaProgress
  ) -> ABSUserMediaProgress {
    func finish(_ base: ABSUserMediaProgress) -> ABSUserMediaProgress {
      mergedApplyingServerEbookProgress(existing: existing, incoming: incoming, base: base)
    }

    let key = incoming.progressLookupKey
    if localFinishedProgressKeys.contains(key) {
      if incoming.isFinished {
        return finish(incoming)
      }
      if let existing, existing.isFinished {
        return finish(existing)
      }
      let dur = max(existing?.duration ?? 0, incoming.duration, existing?.currentTime ?? 0, 1)
      return finish(
        ABSUserMediaProgress(
          mediaProgressServerId: existing?.mediaProgressServerId ?? incoming.mediaProgressServerId,
          libraryItemId: incoming.libraryItemId,
          episodeId: incoming.episodeId,
          duration: dur,
          progress: 1,
          currentTime: dur,
          isFinished: true,
          lastUpdate: max(existing?.lastUpdate ?? 0, incoming.lastUpdate ?? 0, Int64(Date().timeIntervalSince1970 * 1000)),
          ebookProgress: incoming.ebookProgress ?? existing?.ebookProgress,
          ebookLocation: incoming.ebookLocation ?? existing?.ebookLocation
        )
      )
    }
    guard let existing else { return finish(incoming) }
    if pendingLocalProgressSyncKeys.contains(key) {
      // Lokal gesetzter Fortschritt (z. B. „mark as not finished") hat Vorrang vor veraltetem
      // Server-Stand aus `authorize` — der `patchProgress`-Call hat den neuen Zustand bereits
      // gesendet; ein kurz danach eintreffender `authorize` kann noch den alten Stand liefern.
      if existing.isFinished != incoming.isFinished { return finish(existing) }
      let localTs = existing.lastUpdate ?? 0
      let serverTs = incoming.lastUpdate ?? 0
      // Der neuere Stand gilt, nicht der weiter fortgeschrittene.
      if isActivelyPlayingProgress(existing) || localTs >= serverTs {
        return finish(existing)
      }
    }
    if incoming.isFinished != existing.isFinished {
      if isActivelyPlayingProgress(existing) || isActivelyPlayingProgress(incoming) {
        return finish(existing.isFinished ? incoming : existing)
      }
      if !existing.isFinished, (existing.lastUpdate ?? 0) >= (incoming.lastUpdate ?? 0) {
        return finish(existing)
      }
      // Lokal „fertig“ (z. B. Offline markiert) — nicht durch veralteten authorize-Eintrag überschreiben.
      if existing.isFinished, !incoming.isFinished { return finish(existing) }
      return finish(incoming)
    }
    let t0 = existing.lastUpdate ?? 0
    let t1 = incoming.lastUpdate ?? 0
    if t0 > t1 { return finish(existing) }
    if t1 > t0 { return finish(incoming) }
    return finish(existing.currentTime >= incoming.currentTime ? existing : incoming)
  }

  /// eBook-Lesefortschritt: Maximum aus Zeile, Server und On-Device-`ebook_fraction.json`.
  private func mergedApplyingServerEbookProgress(
    existing: ABSUserMediaProgress?,
    incoming: ABSUserMediaProgress,
    base: ABSUserMediaProgress
  ) -> ABSUserMediaProgress {
    // Podcast-Folgen haben keinen eBook-Fortschritt — kein synchroner Datei-Read je Folgen-Zeile.
    if !(base.episodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return base }
    let resolved = resolvedEbookProgressFraction(
      libraryItemId: base.libraryItemId,
      rowFraction: base.ebookProgress,
      serverFraction: incoming.ebookProgress
    )
    guard let resolved else { return base }
    return ABSUserMediaProgress(
      mediaProgressServerId: base.mediaProgressServerId,
      libraryItemId: base.libraryItemId,
      episodeId: base.episodeId,
      duration: base.duration,
      progress: base.progress,
      currentTime: base.currentTime,
      isFinished: base.isFinished,
      lastUpdate: base.lastUpdate,
      ebookProgress: resolved,
      ebookLocation: incoming.ebookLocation ?? base.ebookLocation
    )
  }

  private func resolvedEbookProgressFraction(
    libraryItemId: String,
    rowFraction: Double?,
    serverFraction: Double?
  ) -> Double? {
    // Mark-as-read / Reset: Override gewinnt gegen `max(...)`, sonst holt authorize den alten Stand zurück.
    if let pending = pendingEbookProgressOverrideByItemId[libraryItemId] {
      let clamped = min(1, max(0, pending))
      if clamped >= 0.995 { return 1.0 }
      return clamped > 0.001 ? clamped : nil
    }
    let localF = EbookLocalStore.loadProgressFraction(libraryItemId: libraryItemId)
    guard let f = [rowFraction, serverFraction, localF].compactMap({ $0 }).max() else { return nil }
    let clamped = min(1, max(0, f))
    if clamped >= 0.995 { return 1.0 }
    return clamped > 0.001 ? clamped : nil
  }

  /// Katalog nutzt Server-Filter auf Fortschritt (nicht „Alle“ / nur Download/eBook).
  private func catalogUsesProgressServerFilter() -> Bool {
    switch libraryCatalogQuickFilter {
    case .inProgress, .finished, .notStarted:
      return true
    case .downloaded, nil:
      break
    }
    let f = activeLibraryFilter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return f.hasPrefix("progress.")
  }

  /// Nur wenn die Zeile im gefilterten Katalog fehlen würde und kein Stub lokal existiert.
  private func needsFullLibraryReloadAfterAudiobookProgressChange(bookId: String, finished: Bool) -> Bool {
    guard catalogUsesProgressServerFilter() else { return false }
    if libraryCatalogQuickFilter == .finished, finished {
      return !books.contains { $0.id == bookId }
    }
    if libraryCatalogQuickFilter == .inProgress, !finished {
      return !books.contains { $0.id == bookId } && lookupBookStub(id: bookId) == nil
    }
    return false
  }

  private func needsFullLibraryReloadAfterAudiobookProgressDiscard(bookId: String) -> Bool {
    guard catalogUsesProgressServerFilter() else { return false }
    if libraryCatalogQuickFilter == .notStarted {
      return !books.contains { $0.id == bookId } && lookupBookStub(id: bookId) == nil
    }
    let f = activeLibraryFilter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if Self.decodedProgressFilterValue(f) == "not-started" {
      return !books.contains { $0.id == bookId } && lookupBookStub(id: bookId) == nil
    }
    return false
  }

  /// Wert eines `progress.<base64>`-Filters (`in-progress`, `finished`, `not-started`) — der Key
  /// selbst ist Base64-kodiert, ein `contains("in-progress")` auf dem Key trifft nie.
  private static func decodedProgressFilterValue(_ filter: String) -> String {
    let prefix = "progress."
    guard filter.hasPrefix(prefix),
      let data = Data(base64Encoded: String(filter.dropFirst(prefix.count)))
    else { return "" }
    return String(decoding: data, as: UTF8.self)
  }

  private func lookupBookStub(id: String) -> ABSBook? {
    if let book = books.first(where: { $0.id == id }) { return book }
    if let book = browseEbooks.first(where: { $0.id == id }) { return book }
    if let book = browseEbooksSupplementary.first(where: { $0.id == id }) { return book }
    if let book = startBooks.first(where: { $0.id == id }) { return book }
    if let book = searchBooks.first(where: { $0.id == id }) { return book }
    return downloadedShelfBooks.first(where: { $0.id == id })
  }

  /// Autor-/Serien-Detail liefert oft dünnere Stubs — eBook-/Spur-Metadaten aus Katalog/LocalStore mergen.
  func bookStubEnrichedForListDisplay(_ book: ABSBook) -> ABSBook {
    var result = book
    if let cached = mergedLocalCatalogBooks().first(where: { $0.id == book.id }) {
      result = result.preferringRicherListMetadata(than: cached)
    }
    if let stub = lookupBookStub(id: book.id) {
      result = result.preferringRicherListMetadata(than: stub)
    }
    if let context = currentLocalLibraryMainContext() {
      if let stored = LocalLibraryQueries.book(context: context, id: book.id) {
        result = result.preferringRicherListMetadata(than: stored)
      }
      if let detail = LocalLibraryQueries.bookDetail(context: context, id: book.id) {
        result = result.preferringRicherListMetadata(than: detail)
      }
    }
    return result
  }

  /// Katalog-eBook-Filter — Stub-Metadaten und persistierte Flags (OR, nie DB-only false blockieren).
  func bookMatchesEbookCatalogFilter(_ book: ABSBook) -> Bool {
    if book.matchesBooksEbookCatalogFilter { return true }
    if let context = currentLocalLibraryMainContext(),
      let flags = LocalLibraryQueries.bookCatalogEbookFlags(context: context, id: book.id),
      flags.hasEbook
    {
      return true
    }
    return false
  }

  /// Cover-Badge supplementäres eBook — Stub zuerst, dann persistierte Flags (z. B. nach expandiertem Detail).
  func bookShowsSupplementaryEbookBadge(_ book: ABSBook) -> Bool {
    if book.isCatalogSupplementaryEbook { return true }
    if let context = currentLocalLibraryMainContext(),
      let flags = LocalLibraryQueries.bookCatalogEbookFlags(context: context, id: book.id),
      flags.hasSupplementary
    {
      return true
    }
    return false
  }

  /// Liste ohne Netz-Neuladen anpassen; `progressByItemId` aktualisiert die Karten per Live-State.
  private func patchBooksCatalogAfterAudiobookProgressChange(bookId: String, finished: Bool) {
    guard booksBrowseSection == .books, selectedBooksLibrary != nil else { return }

    switch libraryCatalogQuickFilter {
    case .inProgress, .notStarted:
      if finished { removeBookFromCatalogList(bookId) }
      else if !books.contains(where: { $0.id == bookId }), let stub = lookupBookStub(id: bookId) {
        books.insert(stub, at: 0)
      }
    case .finished:
      if finished {
        if !books.contains(where: { $0.id == bookId }), let stub = lookupBookStub(id: bookId) {
          books.insert(stub, at: 0)
        }
      } else {
        removeBookFromCatalogList(bookId)
      }
    case .downloaded, nil:
      let f = activeLibraryFilter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard f.hasPrefix("progress.") else { return }
      let value = Self.decodedProgressFilterValue(f)
      if value == "in-progress" || value == "not-started" {
        if finished { removeBookFromCatalogList(bookId) }
        else if !books.contains(where: { $0.id == bookId }), let stub = lookupBookStub(id: bookId) {
          books.insert(stub, at: 0)
        }
      } else if value == "finished" {
        if finished, !books.contains(where: { $0.id == bookId }), let stub = lookupBookStub(id: bookId) {
          books.insert(stub, at: 0)
        } else if !finished {
          removeBookFromCatalogList(bookId)
        }
      }
    }
  }

  private func removeBookFromCatalogList(_ bookId: String) {
    books.removeAll { $0.id == bookId }
  }

  /// Podcast-Tab „New“ (`recent-episodes`): fertige Folge sofort ausblenden. Bewusst NUR der
  /// New-Feed — in Sendungs-Listen (`podcastFilteredEpisodes` / Show-Cache) bleibt die Folge wie
  /// bei Hörbüchern mit `isFinished`-Häkchen stehen. Das Mutieren während des Overlay-Dismiss war
  /// früher nur deshalb problematisch, weil der `chromeVisible`-Branch in `MainTabShellView` bei
  /// jedem Flip die View-Identität zerstörte (seit `tabViewBottomAccessory(isEnabled:)` behoben).
  /// „New“ zeigt nur Ungespieltes. Server-Antwort und SwiftData-Cache können dem Finish hinterherhinken
  /// (PATCH noch unterwegs, offline beendet, Session-Close überholt) — der lokale Stand gewinnt.
  private func unplayedEpisodesForNewFeed(_ rows: [ABSPodcastEpisodeListItem]) -> [ABSPodcastEpisodeListItem] {
    rows.filter { !isLocallyMarkedFinished(progressKey: $0.progressLookupKey) }
  }

  /// Nach Fortschritts-Updates (z. B. `authorize`, anderes Gerät): fertig gewordene Folgen aus „New“ nehmen.
  private func pruneFinishedEpisodesFromNewFeed() {
    let kept = unplayedEpisodesForNewFeed(podcastEpisodes)
    guard kept.count != podcastEpisodes.count else { return }
    let removed = podcastEpisodes.count - kept.count
    podcastEpisodes = kept
    podcastLibraryTotal = max(kept.count, podcastLibraryTotal - removed)
  }

  private func removeFinishedPodcastEpisodeFromNewFeed(_ episode: ABSPodcastEpisodeListItem) {
    let key = episode.progressLookupKey
    let hadInNew = podcastEpisodes.contains { $0.progressLookupKey == key }
    guard hadInNew else { return }
    podcastEpisodes.removeAll { $0.progressLookupKey == key }
    podcastLibraryTotal = max(podcastEpisodes.count, podcastLibraryTotal - 1)
  }

  /// Nach Fortschritt-Reset: „not started“ — Karte über Live-State, Liste nur bei Fortschritts-Filtern anpassen.
  private func patchBooksCatalogAfterAudiobookProgressDiscard(bookId: String) {
    guard booksBrowseSection == .books, selectedBooksLibrary != nil else { return }

    switch libraryCatalogQuickFilter {
    case .inProgress, .finished:
      removeBookFromCatalogList(bookId)
    case .notStarted:
      if !books.contains(where: { $0.id == bookId }), let stub = lookupBookStub(id: bookId) {
        books.insert(stub, at: 0)
      }
    case .downloaded, nil:
      let f = activeLibraryFilter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard f.hasPrefix("progress.") else { return }
      let value = Self.decodedProgressFilterValue(f)
      if value == "in-progress" || value == "finished" {
        removeBookFromCatalogList(bookId)
      } else if value == "not-started",
        !books.contains(where: { $0.id == bookId }),
        let stub = lookupBookStub(id: bookId)
      {
        books.insert(stub, at: 0)
      }
    }
  }

  /// Schutz-Keys für Fortschritt je Server **und** Benutzer — sonst greifen „Fertig“-/Reset-Marker von
  /// Nutzer A bei Nutzer B auf demselben Server.
  func progressGuardStorageKey(base: String) -> String {
    guard let u = ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString, !u.isEmpty else {
      return base
    }
    let uid = progressGuardUserId()
    return uid.isEmpty ? "\(base).\(u)" : "\(base).\(u).\(uid)"
  }

  /// Bisheriges Schema (nur Server) — einmalig als Fallback gelesen.
  private func legacyProgressGuardStorageKey(base: String) -> String? {
    guard let u = ABSAPIClient.normalizeServerURL(serverURL)?.absoluteString, !u.isEmpty,
      !progressGuardUserId().isEmpty
    else { return nil }
    return "\(base).\(u)"
  }

  func progressGuardUserId() -> String {
    let live = sessionUserId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !live.isEmpty { return live }
    return (UserDefaults.standard.string(forKey: Keys.sessionUserId) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func loadLocalFinishedProgressKeys() {
    let d = UserDefaults.standard
    let scoped = d.stringArray(forKey: progressGuardStorageKey(base: Keys.localFinishedProgressKeys))
    let legacy = legacyProgressGuardStorageKey(base: Keys.localFinishedProgressKeys).flatMap { d.stringArray(forKey: $0) }
    localFinishedProgressKeys = Set(scoped ?? legacy ?? [])
  }

  private func persistLocalFinishedProgressKeys() {
    UserDefaults.standard.set(
      Array(localFinishedProgressKeys),
      forKey: progressGuardStorageKey(base: Keys.localFinishedProgressKeys)
    )
  }

  func loadPendingLocalProgressSyncKeys() {
    let stored = UserDefaults.standard.stringArray(
      forKey: progressGuardStorageKey(base: Keys.pendingLocalProgressSyncKeys)) ?? []
    persistsPendingLocalProgressSyncKeys = false
    pendingLocalProgressSyncKeys.formUnion(stored)
    persistsPendingLocalProgressSyncKeys = true
  }

  /// Nur den Speicher leeren — persistierte Keys bleiben für den nächsten Sync dieses Accounts erhalten.
  private func clearPendingLocalProgressSyncKeysInMemory() {
    persistsPendingLocalProgressSyncKeys = false
    pendingLocalProgressSyncKeys = []
    persistsPendingLocalProgressSyncKeys = true
  }

  /// Reset-Marker älter als das verwerfen — veraltete Server-Caches sind längst abgeglichen.
  private static let discardedProgressMaxAgeMs: Int64 = 30 * 24 * 60 * 60 * 1000
  /// Toleranz zwischen Geräte- und Serveruhr beim Vergleich mit `lastUpdate`.
  private static let discardedProgressClockSkewMs: Int64 = 5_000

  private static func nowMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
  }

  func loadDiscardedProgressKeys() {
    let d = UserDefaults.standard
    let key = progressGuardStorageKey(base: Keys.discardedProgressKeys)
    let now = Self.nowMs()
    var loaded: [String: Int64] = [:]
    if let dict = d.dictionary(forKey: key) {
      for (k, v) in dict {
        if let n = v as? NSNumber { loaded[k] = n.int64Value }
      }
    } else {
      // Altes Format (Array ohne Zeitpunkt, evtl. nur je Server): ab jetzt als Reset-Zeitpunkt werten.
      let legacy =
        d.stringArray(forKey: key)
        ?? legacyProgressGuardStorageKey(base: Keys.discardedProgressKeys).flatMap { d.stringArray(forKey: $0) }
        ?? []
      for k in legacy { loaded[k] = now }
    }
    discardedProgressAtMs = loaded.filter { now - $0.value < Self.discardedProgressMaxAgeMs }
  }

  private func persistDiscardedProgressKeys() {
    UserDefaults.standard.set(
      discardedProgressAtMs.mapValues { NSNumber(value: $0) },
      forKey: progressGuardStorageKey(base: Keys.discardedProgressKeys)
    )
  }

  private func isProgressKeyDiscarded(_ key: String) -> Bool {
    discardedProgressAtMs[key] != nil
  }

  /// Server-Zeile zu einem verworfenen Key: `true`, wenn sie vom Reset stammt (veralteter Stand) —
  /// `false`, wenn sie danach aktualisiert wurde, also echter neuer Fortschritt ist.
  private func isStaleDiscardedServerRow(_ row: ABSUserMediaProgress) -> Bool {
    guard let discardedAt = discardedProgressAtMs[row.progressLookupKey] else { return false }
    guard let updated = row.lastUpdate, updated > 0 else { return true }
    return updated <= discardedAt + Self.discardedProgressClockSkewMs
  }

  private func markProgressKeyDiscarded(_ key: String) {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return }
    discardedProgressAtMs[k] = Self.nowMs()
    persistDiscardedProgressKeys()
  }

  private func clearDiscardedProgressKey(_ key: String) {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return }
    guard discardedProgressAtMs.removeValue(forKey: k) != nil else { return }
    persistDiscardedProgressKeys()
  }

  /// Discard-Schutz aufheben, sobald `authorize` den Key nicht mehr in `mediaProgress` hat.
  private func reconcileDiscardedProgressKeyAfterAuthorize(
    _ key: String,
    mediaProgress: [ABSUserMediaProgress]?
  ) {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return }
    let stillOnServer = (mediaProgress ?? []).contains { $0.progressLookupKey == k }
    if !stillOnServer {
      clearDiscardedProgressKey(k)
    }
  }

  private func markProgressKeyLocallyFinished(_ key: String) {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return }
    localFinishedProgressKeys.insert(k)
    persistLocalFinishedProgressKeys()
  }

  private func clearLocallyFinishedProgressKey(_ key: String) {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return }
    localFinishedProgressKeys.remove(k)
    persistLocalFinishedProgressKeys()
  }

  private func isProgressKeyBlockedFromContinueListening(_ key: String) -> Bool {
    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return false }
    if suppressedContinueListeningKeys.contains(k) { return true }
    if isProgressKeyDiscarded(k) { return true }
    return isLocallyMarkedFinished(progressKey: k)
  }

  func isLocallyMarkedFinished(progressKey: String) -> Bool {
    let k = progressKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !k.isEmpty else { return false }
    if localFinishedProgressKeys.contains(k) { return true }
    return progressByItemId[k]?.isFinished == true
  }

  /// Startposition für Wiedergabe; nach „Fertig“ ohne Override von vorn.
  private func resolvedPlaybackStart(
    progressKey: String,
    resumeAtOverride: Double?
  ) -> (resume: Double, restartFromBeginning: Bool) {
    ensureLocalProgressLoaded()
    if let override = resumeAtOverride {
      return (max(0, override), override <= 0.001)
    }
    if isLocallyMarkedFinished(progressKey: progressKey) {
      return (0, true)
    }
    return (progressByItemId[progressKey]?.currentTime ?? 0, false)
  }

  /// Fortschritt lokal/auf dem Server zurücksetzen, bevor ein fertiges Medium neu startet.
  private func preparePlaybackRestartFromBeginning(
    libraryItemId: String,
    episodeId: String?,
    progressKey: String
  ) async {
    clearLocallyFinishedProgressKey(progressKey)
    if progressByItemId[progressKey] != nil {
      applyLocalMarkUnfinished(libraryItemId: libraryItemId, episodeId: episodeId)
      pendingLocalProgressSyncKeys.insert(progressKey)
    }
    if mayUseServerNetwork, isNetworkReachable, let c = client {
      // Nicht abwarten: lokal ist der Fortschritt schon zurückgesetzt (`pendingLocalProgressSyncKeys`),
      // der Start soll bei schlechtem Empfang nicht am PATCH hängen.
      Task {
        try? await c.patchProgress(
          libraryItemId: libraryItemId,
          episodeId: episodeId,
          patch: ABSProgressPatch(currentTime: 0, duration: nil, progress: 0, isFinished: false)
        )
      }
    }
    syncContinueListeningShelvesWithProgress()
  }

  private func applyLocalMarkFinished(libraryItemId: String, episodeId: String?) {
    let key: String = {
      let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty { return libraryItemId }
      return "\(libraryItemId)-\(ep)"
    }()
    markProgressKeyLocallyFinished(key)
    let existing = progressByItemId[key]
    let bookDur =
      books.first(where: { $0.id == libraryItemId })?.media.duration
      ?? startBooks.first(where: { $0.id == libraryItemId })?.media.duration
    let dur = max(existing?.duration ?? 0, bookDur ?? 0, existing?.currentTime ?? 0, 1)
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    progressByItemId[key] = ABSUserMediaProgress(
      mediaProgressServerId: existing?.mediaProgressServerId,
      libraryItemId: libraryItemId,
      episodeId: ep.isEmpty ? nil : ep,
      duration: dur,
      progress: 1,
      currentTime: dur,
      isFinished: true,
      lastUpdate: max(now, (existing?.lastUpdate ?? 0) + 1),
      ebookProgress: existing?.ebookProgress,
      ebookLocation: existing?.ebookLocation
    )
    persistProgressToLocalStore()
  }

  /// Neuerer Stand von der Uhr: lokal übernehmen und für den Server vormerken.
  func applyProgressFromOtherDevice(
    libraryItemId: String, episodeId: String?, position: Double, duration: Double, updatedAt: Int64
  ) {
    ensureLocalProgressLoaded()
    let episode = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let key = episode.isEmpty ? libraryItemId : "\(libraryItemId)-\(episode)"
    let existing = progressByItemId[key]
    let total = duration > 0 ? duration : existing?.duration ?? 0
    let row = ABSUserMediaProgress(
      mediaProgressServerId: existing?.mediaProgressServerId,
      libraryItemId: libraryItemId,
      episodeId: episode.isEmpty ? nil : episode,
      duration: total,
      progress: total > 0 ? min(1, max(0, position / total)) : 0,
      currentTime: position,
      isFinished: false,
      lastUpdate: updatedAt,
      ebookProgress: existing?.ebookProgress,
      ebookLocation: existing?.ebookLocation
    )
    clearLocallyFinishedProgressKey(key)
    clearDiscardedProgressKey(key)
    progressByItemId[key] = row
    pendingLocalProgressSyncKeys.insert(key)
    persistProgressRowToLocalStore(row)
    syncContinueListeningShelvesWithProgress()
  }

  private func refreshStartDashboardIfNeeded() async {
    guard mainTab == .start else { return }
    await loadStartDashboard()
  }

  private func applyLocalMarkUnfinished(libraryItemId: String, episodeId: String?) {
    let key: String = {
      let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty { return libraryItemId }
      return "\(libraryItemId)-\(ep)"
    }()
    // Sonst überschreibt der nächste `applyUserProgress`-Merge (nach `authorize()`) das
    // „nicht fertig" wieder mit „fertig", weil der Key noch als lokal-finished markiert ist.
    clearLocallyFinishedProgressKey(key)
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if let existing = progressByItemId[key] {
      progressByItemId[key] = ABSUserMediaProgress(
        mediaProgressServerId: existing.mediaProgressServerId,
        libraryItemId: existing.libraryItemId,
        episodeId: existing.episodeId,
        duration: existing.duration,
        progress: existing.progress,
        currentTime: existing.currentTime,
        isFinished: false,
        lastUpdate: max(now, (existing.lastUpdate ?? 0) + 1),
        ebookProgress: existing.ebookProgress,
        ebookLocation: existing.ebookLocation
      )
    } else {
      // Ohne bestehende Zeile trotzdem Stub — sonst bleibt lokal „fertig“ über
      // `localFinishedProgressKeys`/UI und der nächste authorize spielt finished wieder ein.
      progressByItemId[key] = ABSUserMediaProgress(
        libraryItemId: libraryItemId,
        episodeId: ep.isEmpty ? nil : ep,
        duration: 0,
        progress: 0,
        currentTime: 0,
        isFinished: false,
        lastUpdate: now
      )
    }
    persistProgressToLocalStore()
  }

  /// Nach „Fertig“: Server-Zeile übernehmen oder lokalen Eintrag entfernen (ABS liefert den Eintrag oft nicht mehr).
  private func reconcileProgressAfterMarkFinished(libraryItemId: String, episodeId: String?) {
    let key: String = {
      let ep = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if ep.isEmpty { return libraryItemId }
      return "\(libraryItemId)-\(ep)"
    }()
    if localFinishedProgressKeys.contains(key) {
      if progressByItemId[key]?.isFinished != true {
        applyLocalMarkFinished(libraryItemId: libraryItemId, episodeId: episodeId)
      } else {
        persistProgressToLocalStore()
      }
      return
    }
    if let row = progressByItemId[key], row.isFinished {
      persistProgressToLocalStore()
      return
    }
    progressByItemId.removeValue(forKey: key)
    clearLocallyFinishedProgressKey(key)
    persistProgressToLocalStore()
  }

  private func persistProgressToLocalStore() {
    guard let store = currentLocalLibraryStore() else { return }
    progressPersistGeneration &+= 1
    let generation = progressPersistGeneration
    let rowGeneration = progressRowWriteGeneration
    let list = Array(progressByItemId.values)
    if !list.isEmpty {
      setHasCachedLaunchArtifacts(true)
    }
    Task.detached(priority: .utility) { [weak self] in
      // `self` einmal in ein `let` binden — eine `var`-Capture in nebenläufigem Code ist unter
      // Strict Concurrency nicht prüfbar (Swift 6: Fehler).
      let model = self
      // Ein neuerer Voll-Persist ist unterwegs und schreibt den aktuelleren Snapshot.
      let stillCurrent = await MainActor.run { model?.progressPersistGeneration == generation }
      guard stillCurrent == true else { return }
      do { try await store.replaceAllProgress(list) } catch {
        AppLog.library.warning("LocalStore replaceAllProgress failed: \(error.localizedDescription, privacy: .public)")
      }
      // Seit dem Snapshot Zeilen-Writes gelaufen? Dann könnte dieser Write sie überschrieben haben —
      // mit frischem Snapshot erneut schreiben (terminiert, sobald keine Zeilen-Writes mehr kommen).
      let needsRewrite = await MainActor.run { () -> Bool in
        guard let model else { return false }
        return model.progressPersistGeneration == generation
          && model.progressRowWriteGeneration != rowGeneration
      }
      if needsRewrite {
        await MainActor.run { model?.persistProgressToLocalStore() }
      }
    }
  }

  /// Einzelne Progress-Zeile schreiben (Wiedergabe-Tick). Kein `replaceAllProgress` — das löscht die
  /// gesamte Tabelle und legt sie neu an, was bei Ticks alle paar Sekunden dauerhaft Schreiblast erzeugt.
  /// Zählt `progressRowWriteGeneration` hoch: ein parallel laufender Voll-Persist schreibt danach erneut.
  private func persistProgressRowToLocalStore(_ progress: ABSUserMediaProgress) {
    guard let store = currentLocalLibraryStore() else { return }
    progressRowWriteGeneration &+= 1
    setHasCachedLaunchArtifacts(true)
    Task.detached(priority: .utility) {
      do { try await store.upsertProgress([progress]) } catch {
        AppLog.library.warning(
          "LocalStore upsertProgress failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Synchroner Persist für Reset — verhindert Race mit späteren async Writes beim App-Kill.
  func persistProgressToLocalStoreNow() async {
    guard let store = currentLocalLibraryStore() else { return }
    // Loop: während des Writes kann eine neuere Generation entstehen — dann Snapshot erneut schreiben.
    while true {
      progressPersistGeneration &+= 1
      let generation = progressPersistGeneration
      let rowGeneration = progressRowWriteGeneration
      let list = Array(progressByItemId.values)
      do { try await store.replaceAllProgress(list) } catch {
        AppLog.library.warning("LocalStore replaceAllProgress failed: \(error.localizedDescription, privacy: .public)")
      }
      if progressPersistGeneration == generation, progressRowWriteGeneration == rowGeneration { return }
    }
  }

  /// SwiftData-`LocalProgress` in `progressByItemId` mergen — z. B. Offline-Home ohne vorherigen `/authorize`.
  var localProgressLoaded = false

  /// Schutz-Keys des aktiven Accounts laden, bevor lokaler Fortschritt gemergt wird.
  private func loadLocalProgressGuardKeys() {
    loadLocalFinishedProgressKeys()
    loadDiscardedProgressKeys()
    loadPendingLocalProgressSyncKeys()
    loadPendingBookmarkChanges()
  }

  func ensureLocalProgressLoaded() {
    guard !localProgressLoaded else { return }
    loadLocalProgressGuardKeys()
    guard let context = currentLocalLibraryMainContext() else { return }
    // Flag erst setzen, wenn der Store offen ist — sonst kein Retry nach verzögertem Store-Open.
    localProgressLoaded = true
    let list = (try? context.fetch(FetchDescriptor<LocalProgress>()))?.map { $0.toABSUserMediaProgress() } ?? []
    guard !list.isEmpty else { return }
    applyUserProgress(list, persistToDisk: false)
  }

  /// Nach Fortschrittsänderungen (Fertig markiert, Download entfernt, …): aktuellen `startShelves`-Snapshot
  /// neu persistieren — ersetzt die frühere Datei-Löschung (`invalidateCachedPersonalizedHome`), da SwiftData
  /// den Snapshot direkt korrekt überschreiben kann statt ihn nur zu invalidieren.
  private func persistHomeShelvesSnapshot() {
    persistHomeShelvesToLocalStore()
  }

  /// - Parameter isCompleteServerList: `true` nur für die vollständige `mediaProgress`-Liste aus
  ///   `/authorize` bzw. Login — dann werden Keys entfernt, die der Server nicht mehr kennt. Lokale
  ///   Restores (SwiftData, Offline) und Teil-Listen dürfen nie prunen.
  private func applyUserProgress(
    _ list: [ABSUserMediaProgress]?,
    persistToDisk: Bool = true,
    isCompleteServerList: Bool = false
  ) {
    var strippedDiscarded = false
    // In lokaler Kopie mergen und einmal zuweisen — jede Zuweisung an das `@Published`-Dictionary
    // invalidiert sonst alle beobachtenden Views (bei großen Bibliotheken hunderte Male pro Apply).
    var merged = progressByItemId
    for p in list ?? [] {
      let key = p.progressLookupKey
      // Reset Progress: verworfene Keys nicht aus Cache/`authorize` wieder einspielen —
      // außer die Zeile wurde nach dem Reset aktualisiert (anderswo weitergehört).
      if isProgressKeyDiscarded(key) {
        if isStaleDiscardedServerRow(p) {
          merged.removeValue(forKey: key)
          strippedDiscarded = true
          continue
        }
        clearDiscardedProgressKey(key)
      }
      if p.isFinished {
        clearLocallyFinishedProgressKey(key)
      }
      let row = mergedUserMediaProgress(existing: merged[key], incoming: p)
      merged[key] = row
      syncEbookFractionCacheFromAuthorizeRow(row)
    }
    var prunedMissing = false
    if isCompleteServerList, let list {
      // Serverseitig gelöschter Fortschritt (z. B. im Web zurückgesetzt) — sonst bleibt der Key
      // für immer im Speicher, wird per `replaceAllProgress` erneut geschrieben und taucht wieder
      // in „Continue listening“ auf. Lokal Ausstehendes und die laufende Wiedergabe bleiben.
      let serverKeys = Set(list.map(\.progressLookupKey))
      let pendingEbookId = pendingEbookProgressSync?.libraryItemId
      for (key, row) in merged where !serverKeys.contains(key) {
        if pendingLocalProgressSyncKeys.contains(key) || localFinishedProgressKeys.contains(key) { continue }
        if pendingEbookProgressOverrideByItemId[key] != nil || key == pendingEbookId { continue }
        if isActivelyPlayingProgress(row) { continue }
        merged.removeValue(forKey: key)
        prunedMissing = true
      }
    }
    progressByItemId = merged
    syncLastPlayedPreferenceWithServerProgress()
    pruneFinishedEpisodesFromNewFeed()
    syncContinueListeningShelvesWithProgress()
    // Verworfene/geprunte Keys aus dem Persist-Snapshot halten — `replaceAllProgress` löscht dabei
    // auch die fehlenden SwiftData-Zeilen, sonst kämen sie beim nächsten Start zurück.
    guard persistToDisk || strippedDiscarded || prunedMissing else { return }
    persistProgressToLocalStore()
  }

  private func resumeProgressOrderedBefore(_ a: ABSUserMediaProgress, _ b: ABSUserMediaProgress) -> Bool {
    let t0 = a.lastUpdate ?? 0
    let t1 = b.lastUpdate ?? 0
    if t0 != t1 { return t0 < t1 }
    return a.currentTime < b.currentTime
  }

  /// Kein Mini-Player für bloße Klicks ohne echte Position.
  static let continueListeningMinPositionSeconds: Double = 2

  /// Fortschritt, der auf Home in „Continue listening“ steht — nicht jeder offene `mediaProgress`-Eintrag.
  private func preferredContinueListeningResumeProgress() -> ABSUserMediaProgress? {
    var shelfCandidates: [ABSUserMediaProgress] = []
    for shelf in startShelves where isHomeContinueCategory(shelf.category) {
      for book in shelf.books {
        guard book.isPlayableAudiobook,
          let p = progressByItemId[book.id],
          !p.isFinished,
          (p.episodeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { continue }
        shelfCandidates.append(p)
      }
      for episode in shelf.podcastEpisodes {
        guard let p = progressByItemId[episode.progressLookupKey], !p.isFinished else { continue }
        shelfCandidates.append(p)
      }
    }
    if let best = shelfCandidates.max(by: resumeProgressOrderedBefore) { return best }

    var localCandidates: [ABSUserMediaProgress] = []
    localCandidates.append(contentsOf: localContinueAudiobookResumeProgresses())
    for episode in localContinuePodcastEpisodeCandidates() {
      if let p = progressByItemId[episode.progressLookupKey] {
        localCandidates.append(p)
      }
    }
    return localCandidates.max(by: resumeProgressOrderedBefore)
  }

  private func localContinueAudiobookResumeProgresses() -> [ABSUserMediaProgress] {
    localContinueAudiobookBookCandidates().compactMap { progressByItemId[$0.id] }
  }

  private func effectiveResumeProgress() -> ABSUserMediaProgress? {
    preferredContinueListeningResumeProgress()
  }

  /// App-Start: Fortschritt aus `authorize` / LocalStore — ohne geladenes Home-Regal oder Katalogseite.
  private func launchResumeProgress() -> ABSUserMediaProgress? {
    if let shelf = preferredContinueListeningResumeProgress() { return shelf }

    let open =
      progressByItemId.values.filter {
        !$0.isFinished && $0.currentTime > Self.continueListeningMinPositionSeconds
      }
    guard !open.isEmpty else { return nil }

    if let lastId = UserDefaults.standard.string(forKey: Keys.lastPlayedItemId)?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !lastId.isEmpty
    {
      if let hit = open.first(where: { $0.libraryItemId == lastId }) { return hit }
      if let p = progressByItemId[lastId],
        !p.isFinished,
        p.currentTime > Self.continueListeningMinPositionSeconds
      {
        return p
      }
      // Folgen-Key wie `progressLookupKey`: `<libraryItemId>-<episodeId>` (nicht das Legacy-`/ep/`).
      if let hit = open.first(where: { $0.progressLookupKey.hasPrefix("\(lastId)-") }) {
        return hit
      }
    }

    return open.max(by: resumeProgressOrderedBefore)
  }

  private func syncLastPlayedPreferenceWithServerProgress() {
    guard let p = preferredContinueListeningResumeProgress() else {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
      return
    }
    UserDefaults.standard.set(p.libraryItemId, forKey: Keys.lastPlayedItemId)
  }

  /// SwiftUI `.refreshable` bricht die Struktur-Task oft ab, bevor Netzwerk fertig ist.
  @MainActor
  private func performPullToRefresh(_ work: @MainActor @escaping () async -> Void) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      final class ResumeBox: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        func resumeOnce() {
          continuation?.resume()
          continuation = nil
        }
      }
      let box = ResumeBox()
      box.continuation = continuation
      Task.detached(priority: .userInitiated) { @MainActor in
        await work()
        box.resumeOnce()
      }
    }
  }

  func publishErrorUnlessBenignCancellation(_ error: Error, forceDisplay: Bool = false) {
    if Task.isCancelled || AbstandErrorFilter.isBenignCancellation(error) { return }
    // 401: Das Anmelde-Sheet ersetzt den Alert; während der Prüfung die Meldung zurückhalten.
    if case ABSAPIError.unauthorized = error {
      if sessionReauthRequested { return }
      if sessionProbeTask != nil {
        deferredUnauthorizedMessage = error.localizedDescription
        return
      }
    }
    // Kaltstart mit Cache: Hintergrund-Sync darf nicht stören — Pull-to-Refresh ausgenommen.
    if !forceDisplay, hasCachedBootstrapContent, AbstandErrorFilter.isTransientNetworkError(error) {
      return
    }
    errorMessage = error.localizedDescription
  }

  /// Normalisierte Feed-URL für Abgleich Verzeichnis ↔ Bibliothek.
  static func normalizedPodcastFeedURL(_ raw: String?) -> String? {
    var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if let url = URL(string: s), let host = url.host?.lowercased() {
      var path = url.path
      while path.hasSuffix("/") { path.removeLast() }
      let port =
        url.port.map { ":\($0)" } ?? ""
      s = "\(url.scheme?.lowercased() ?? "https")://\(host)\(port)\(path)"
      if let q = url.query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
        s += "?\(q)"
      }
    } else {
      s = s.lowercased()
      while s.hasSuffix("/") { s.removeLast() }
    }
    return s
  }

  /// Sendung aus Apple-Podcasts-Suche ist bereits in der gewählten Podcast-Bibliothek.
  func podcastDirectoryHitIsInLibrary(_ hit: ABSPodcastDirectorySearchHit) -> Bool {
    guard let hitFeed = Self.normalizedPodcastFeedURL(hit.feedUrl) else { return false }
    return podcastShows.contains { show in
      Self.normalizedPodcastFeedURL(show.media.metadata.feedUrl) == hitFeed
    }
  }

  func schedulePodcastDirectorySearch(term: String) {
    podcastDirectorySearchTask?.cancel()
    let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.count < 2 {
      podcastDirectorySearchGeneration += 1
      podcastDirectorySearchHits = []
      podcastDirectorySearchLoading = false
      return
    }
    podcastDirectorySearchGeneration += 1
    let generation = podcastDirectorySearchGeneration
    podcastDirectorySearchTask = Task { @MainActor in
      podcastDirectorySearchLoading = true
      try? await Task.sleep(nanoseconds: 420_000_000)
      guard !Task.isCancelled else {
        if generation == podcastDirectorySearchGeneration {
          podcastDirectorySearchLoading = false
        }
        return
      }
      await performPodcastDirectorySearch(term: t, generation: generation)
    }
  }

  func clearPodcastDirectorySearch() {
    podcastDirectorySearchTask?.cancel()
    podcastDirectorySearchGeneration += 1
    podcastDirectorySearchHits = []
    podcastDirectorySearchLoading = false
  }

  /// Auto-Storefront: ABS-Server-Sprache, sonst Geräte-Region.
  func defaultPodcastDirectoryCountryCode() -> String {
    ABSPodcastCharts.countryCode(serverLanguage: serverSettings?.language)
  }

  func podcastDirectoryCountryCode() -> String {
    let raw =
      podcastDirectoryCountryOverride?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    if !raw.isEmpty { return raw }
    return defaultPodcastDirectoryCountryCode()
  }

  func syncPodcastDirectoryEffectiveCountry() {
    let code = podcastDirectoryCountryCode()
    guard podcastDirectoryEffectiveCountry != code else { return }
    podcastDirectoryEffectiveCountry = code
  }

  func setPodcastDirectoryCountryOverride(_ code: String) {
    let c = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !c.isEmpty else { return }
    let changed = podcastDirectoryCountryOverride != c
    podcastDirectoryCountryOverride = c
    syncPodcastDirectoryEffectiveCountry()
    guard changed else { return }
    podcastChartsHits = []
    podcastChartsLoadedCountry = nil
    podcastChartsLoadedGenreId = nil
  }

  func clearPodcastDirectoryCountryOverride() {
    guard podcastDirectoryCountryOverride != nil else { return }
    podcastDirectoryCountryOverride = nil
    syncPodcastDirectoryEffectiveCountry()
    podcastChartsHits = []
    podcastChartsLoadedCountry = nil
    podcastChartsLoadedGenreId = nil
  }

  func clearPodcastCharts() {
    podcastChartsHits = []
    podcastChartsLoading = false
    podcastChartsSelectedGenreId = nil
    podcastChartsLoadedCountry = nil
    podcastChartsLoadedGenreId = nil
  }

  func selectPodcastChartsCategory(genreId: Int?) {
    guard podcastChartsSelectedGenreId != genreId else { return }
    podcastChartsSelectedGenreId = genreId
    podcastChartsHits = []
    Task { await loadPodcastCharts(force: true) }
  }

  func loadPodcastCharts(force: Bool = false) async {
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return
    }
    if podcastChartsLoading { return }
    let country = podcastDirectoryCountryCode()
    let genreId = podcastChartsSelectedGenreId
    if !force,
      !podcastChartsHits.isEmpty,
      podcastChartsLoadedCountry == country,
      podcastChartsLoadedGenreId == genreId
    {
      return
    }
    podcastChartsLoading = true
    defer { podcastChartsLoading = false }
    do {
      podcastChartsHits = try await ABSPodcastCharts.fetchChart(
        country: country,
        genreId: genreId
      )
      podcastChartsLoadedCountry = country
      podcastChartsLoadedGenreId = genreId
      errorMessage = nil
    } catch {
      publishErrorUnlessBenignCancellation(error)
      podcastChartsHits = []
      podcastChartsLoadedCountry = nil
      podcastChartsLoadedGenreId = nil
    }
  }

  private func performPodcastDirectorySearch(term: String, generation: Int) async {
    defer {
      if generation == podcastDirectorySearchGeneration {
        podcastDirectorySearchLoading = false
      }
    }
    guard generation == podcastDirectorySearchGeneration else { return }
    guard let c = client, isNetworkReachable else {
      if generation == podcastDirectorySearchGeneration {
        podcastDirectorySearchHits = []
      }
      return
    }
    let region = podcastDirectoryCountryCode()
    do {
      let hits = try await c.searchPodcastsDirectory(term: term, country: region)
      guard generation == podcastDirectorySearchGeneration else { return }
      podcastDirectorySearchHits = hits
    } catch {
      guard generation == podcastDirectorySearchGeneration else { return }
      publishErrorUnlessBenignCancellation(error)
      podcastDirectorySearchHits = []
    }
  }

  /// Abonniert einen Podcast aus der Verzeichnissuche (`POST /api/podcasts`). Erfordert typischerweise Admin-Rechte auf dem Server.
  /// Abonnieren mit globaler Fehleranzeige — für Aufrufer ohne eigenen Alert.
  @discardableResult
  func subscribeToPodcastDirectoryHit(_ hit: ABSPodcastDirectorySearchHit) async -> Bool {
    guard let failure = await subscribeToPodcastDirectoryHitReportingError(hit) else { return true }
    if !failure.isEmpty { errorMessage = failure }
    return false
  }

  /// - Returns: `nil` bei Erfolg, sonst Fehlertext (leer = still, z. B. Abbruch/bereits laufend).
  ///   Views mit eigenem Alert nutzen diese Variante — ein zusätzliches globales `errorMessage` würde
  ///   gleichzeitig präsentieren und UIKit mit einer Alert-Assertion abstürzen lassen.
  func subscribeToPodcastDirectoryHitReportingError(_ hit: ABSPodcastDirectorySearchHit) async -> String? {
    guard podcastSubscribeInProgressDirectoryHitId == nil else { return "" }
    guard let c = client, let lib = podcastCatalogLibrary, isNetworkReachable else {
      return String(localized: "No network connection.")
    }
    let feed = (hit.feedUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !feed.isEmpty else {
      return String(localized: "Missing RSS feed URL for this result.")
    }
    podcastSubscribeInProgressDirectoryHitId = hit.id
    defer { podcastSubscribeInProgressDirectoryHitId = nil }
    do {
      let folders = try await c.libraryFolders(libraryId: lib.id)
      guard let first = folders.first else {
        return String(localized: "No library folders found for this podcast library.")
      }
      let body = try buildPodcastSubscribeRequestBody(
        hit: hit, folderId: first.id, libraryId: lib.id, folderFullPath: first.fullPath)
      _ = try await c.createPodcastInLibrary(jsonBody: body)
      await refreshProgressFromServer()
      await reloadPodcastShowsCatalog()
      await loadStartDashboard()
      return nil
    } catch {
      if AbstandErrorFilter.isBenignCancellation(error) { return "" }
      return error.localizedDescription
    }
  }

  /// Entfernt eine Podcast-Sendung von der Bibliothek (`DELETE /api/items/:id`). Erfordert Lösch-Rechte auf dem Server.
  @discardableResult
  func removePodcastShowFromLibrary(showLibraryItemId: String) async -> Bool {
    guard let c = client else { return false }
    guard isNetworkReachable else {
      errorMessage = String(localized: "No network connection.")
      return false
    }
    let sid = showLibraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sid.isEmpty else { return false }

    podcastShowEpisodesLoadSerial &+= 1
    let playingThisShow = player.activeBook?.id == sid

    var offlineStorageIds = Set<String>()
    if downloadedItemIds.contains(sid) { offlineStorageIds.insert(sid) }
    for ep in podcastEpisodes where ep.libraryItemId == sid {
      offlineStorageIds.insert(podcastEpisodeOfflineStorageId(ep))
    }
    for ep in podcastFilteredEpisodes where ep.libraryItemId == sid {
      offlineStorageIds.insert(podcastEpisodeOfflineStorageId(ep))
    }
    for dlId in downloadedItemIds {
      guard let root = try? downloads.downloadFolder(for: dlId),
        let manifest = ABSDownloadManifest.load(from: root),
        manifest.libraryItemId == sid
      else { continue }
      offlineStorageIds.insert(dlId)
    }

    do {
      try await c.deleteLibraryItem(id: sid)
    } catch {
      publishErrorUnlessBenignCancellation(error)
      return false
    }

    errorMessage = nil
    podcastRssFeedLoadInProgressShowIds.remove(sid)
    clearPodcastRssFeedCache(forShowId: sid)
    clearPodcastAutoDownloadSettingsDraft()

    if playingThisShow {
      await dismissPlayer(idlePlaceholder: false)
    }
    if UserDefaults.standard.string(forKey: Keys.lastPlayedItemId) == sid {
      UserDefaults.standard.removeObject(forKey: Keys.lastPlayedItemId)
    }

    for oid in offlineStorageIds {
      downloads.deleteDownload(itemId: oid)
      downloadedItemIds.remove(oid)
    }
    persistDownloads()
    refreshDownloadedShelfFromManifests()

    podcastShows.removeAll { $0.id == sid }
    podcastEpisodes.removeAll { $0.libraryItemId == sid }
    podcastFilteredEpisodes.removeAll { $0.libraryItemId == sid }
    podcastSearchBooks.removeAll { $0.id == sid }
    searchBooks.removeAll { $0.id == sid }
    startBooks.removeAll { $0.id == sid }
    books.removeAll { $0.id == sid }

    let wasSelected = podcastSelectedShowId == sid
    if wasSelected {
      await selectPodcastShowFilter(nil)
    } else {
      await reloadPodcastLibrary(reset: true)
    }
    await reloadPodcastShowsCatalog()
    await refreshProgressFromServer()
    await loadStartDashboard()
    return true
  }

  private func buildPodcastSubscribeRequestBody(
    hit: ABSPodcastDirectorySearchHit,
    folderId: String,
    libraryId: String,
    folderFullPath: String
  ) throws -> Data {
    let rawTitle = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = rawTitle.isEmpty ? String(localized: "Podcast") : rawTitle
    let segment = title.absSanitizedLibraryPathSegment()
    let folder = folderFullPath.trimmingCharacters(in: .whitespacesAndNewlines)
    let path: String =
      folder.hasSuffix("/") ? folder + segment : folder + "/" + segment
    let feed = (hit.feedUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let genres = hit.genres ?? []
    let desc = (hit.descriptionPlain ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let cover = (hit.cover ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let page = (hit.pageUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let artist = (hit.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let release = (hit.releaseDate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let itunesId = hit.id.trimmingCharacters(in: .whitespacesAndNewlines)
    let artistId = (hit.artistId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    let metadata: [String: Any] = [
      "title": title,
      "author": artist,
      "description": desc,
      "releaseDate": release,
      "genres": genres,
      "feedUrl": feed,
      "imageUrl": cover,
      "itunesPageUrl": page,
      "itunesId": itunesId,
      "itunesArtistId": artistId,
      "language": "",
      "explicit": hit.explicit ?? false,
      "type": "episodic",
    ]
    let media: [String: Any] = [
      "metadata": metadata,
      "autoDownloadEpisodes": true,
      "autoDownloadSchedule": PodcastAutoDownloadInterval.default.cronExpression,
    ]
    let rootObj: [String: Any] = [
      "path": path,
      "folderId": folderId,
      "libraryId": libraryId,
      "media": media,
    ]
    return try JSONSerialization.data(withJSONObject: rootObj)
  }

  private func bookDuration(_ b: ABSBook) -> Double {
    b.media.duration ?? 0
  }
}
