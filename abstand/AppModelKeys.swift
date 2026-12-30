import Foundation

extension AppModel {
  enum Keys {
  static let server = "abstand_server_url"
  static let token = "abstand_token"
  /// Rotierendes Refresh-Token (JWT-Auth ab Server v2.26); leer bei Legacy-Sessions.
  static let refreshToken = "abstand_refresh_token"
  /// Letzter `authorize`-User — für Readium/eBook-Fortschritt vor erneutem `/authorize`.
  static let sessionUserId = "abstand_session_user_id"
  /// Server-Standardbibliothek aus letztem `/authorize` (Lazy-Bootstrap ohne erneutes Authorize).
  static let userDefaultLibraryId = "abstand_user_default_library_id"
  /// Legacy; wird nach `booksLibrary` migriert.
  static let library = "abstand_library_id"
  /// Primary Audiobook-Library (UI: „Primary audiobook library“). Key-Name historisch „books“ — nicht ändern,
  /// sonst verlieren bestehende Installationen ihre Auswahl.
  static let booksLibrary = "abstand_books_library_id"
  /// Primary eBook-Library des eBooks-Tabs (Bibliotheks-ID oder `librarySelectionNone`; leer = automatisch).
  static let ebooksLibrary = "abstand_ebooks_library_id"
  static let podcastsLibrary = "abstand_podcasts_library_id"
  /// Bewusst keine Bibliothek gewählt (Tabs ausblenden, kein Auto-Pick).
  static let librarySelectionNone = "__abstand_no_library__"
  /// Zusätzlich zur Primary aktivierte Books-Libraries (JSON `[String]`), account-gebunden.
  static let activeBooksLibraryIds = "abstand_active_books_library_ids"
  /// Aktive eBook-Libraries des eBooks-Tabs inkl. eBook-Primary (JSON `[String]`), account-gebunden
  /// (Suffix `.<accountKey>`). Fehlt der Wert, übernimmt die Migration einmalig die Audiobook-Auswahl.
  static let activeEbooksLibraryIds = "abstand_active_ebooks_library_ids"
  /// Zusätzlich zur Primary aktivierte Podcast-Libraries (JSON `[String]`), account-gebunden.
  static let activePodcastLibraryIds = "abstand_active_podcast_library_ids"
  static let downloads = "abstand_downloaded_ids"
  /// Begonnene, noch nicht fertige Downloads (JSON) — werden nach Neustart/Netzrückkehr fortgesetzt.
  static let unfinishedDownloads = "abstand_interrupted_downloads_v1"
  static let lastPlayedItemId = "abstand_last_played_library_item_id"
  static let startDisabledCategories = "abstand_start_disabled_categories"
  /// Nutzer-Reihenfolge der Home-Regale (JSON `[String]`); Continue listening bleibt immer zuerst.
  static let startCategoryOrder = "abstand_start_category_order"
  static let homeBrowseCategory = "abstand_home_browse_category"
  /// Kaltstart-Signal je Account: LocalStore hält Home-Regale oder Fortschritt.
  /// Ersetzt einen synchronen SwiftData-Fetch, der sonst im View-Body und im Bootstrap-Fenster läuft.
  static let hasCachedLaunchArtifacts = "abstand_has_cached_launch_artifacts"
  /// Reihenfolge der eBooks-Browse-Liste je Bibliothek (Präfix + `libraryId`, JSON).
  static let ebookBrowseOrderPrefix = "abstand_ebook_browse_order_"
  static let catalogSortField = "abstand_catalog_sort_field"
  static let catalogSortDescending = "abstand_catalog_sort_descending"
  /// Sortierung nur Podcast-Bibliothek (Shows-Leiste + Fallback `libraryItems` für Folgen).
  static let podcastCatalogSortField = "abstand_podcast_catalog_sort_field"
  static let podcastCatalogSortDescending = "abstand_podcast_catalog_sort_descending"
  /// Folgen-Sortierung einer gewählten Sendung (Podcasts-Tab).
  static let podcastEpisodeSortField = "abstand_podcast_episode_sort_field"
  static let podcastEpisodeSortDescending = "abstand_podcast_episode_sort_descending"
  /// Früher: kombinierter `CatalogItemsSort`-RawValue (Migration einmalig).
  static let legacyCatalogItemsSort = "abstand_catalog_items_sort"
  static let smartDlAutoWifi = "abstand_smart_dl_auto_wifi"
  static let readAlongPrefetch = "abstand_read_along_prefetch"
  static let shareTranscripts = "abstand_share_transcripts_v1"
  static let transcriptItemsAwaitingScan = "abstand_transcript_items_awaiting_scan_v1"
  static let smartDlRemoveWhenFinished = "abstand_smart_dl_remove_when_finished"
  /// Anzahl der nächsten Titel, die im WLAN vorab geladen werden (0 = aus).
  static let preloadUpcomingCount = "abstand_preload_upcoming_count_v1"
  static let continueNextInSeries = "abstand_continue_next_in_series_v1"
  static let continueNextEpisode = "abstand_continue_next_episode_v1"
  /// Warteschlangen aller Accounts (JSON: Account-Schlüssel → Titel).
  static let upNext = "abstand_up_next_v1"
  /// Kopieraufträge der Uhr, deren Dateien noch nicht unterwegs sind.
  static let watchCopies = "abstand_watch_copies_v1"
  /// Zuletzt verbuchte Fortschrittsmeldungen der Uhr.
  static let watchReportIds = "abstand_watch_report_ids_v1"
  static let sleepNightAuto = "abstand_sleep_night_auto_v1"
  /// Uhrzeiten als Minuten seit Mitternacht.
  static let sleepNightFrom = "abstand_sleep_night_from_minutes_v1"
  static let sleepNightUntil = "abstand_sleep_night_until_minutes_v1"
  static let sleepNightDuration = "abstand_sleep_night_duration_minutes_v1"
  static let sleepShakeExtend = "abstand_sleep_shake_extend_v1"
  /// Nur Home mit „Heruntergeladen“; andere Tabs ausgeblendet.
  static let offlineHomeMode = "abstand_offline_home_mode"
  /// Vollplayer-Sheet beim Start der Wiedergabe (nicht im Offline-Home).
  static let openPlayerWhenStartPlaying = "abstand_open_player_when_start_playing"
  /// Hörzeit ohne Play-Session je Titel und Tag (`OfflineListeningLog`), wird nachgereicht.
  static let offlineListeningLog = "abstand_offline_listening_log_v1"
  /// Vorgänger bis 2.1: nur Sekunden je Titel. Wird einmalig übernommen.
  static let pendingOfflineListeningSeconds = "abstand_pending_offline_listening_seconds"
  /// Fortschrittsschlüssel, die offline/lokal als fertig markiert wurden (bis Server bestätigt).
  static let localFinishedProgressKeys = "abstand_local_finished_progress_keys"
  /// Reset Progress: Keys, die lokal verworfen wurden und nicht aus Cache/`authorize` zurückkehren dürfen.
  static let discardedProgressKeys = "abstand_discarded_progress_keys"
  /// Lokale Fortschritts-Schreibungen, die noch nicht am Server sind — überlebt Neustart (je Server + Benutzer).
  static let pendingLocalProgressSyncKeys = "abstand_pending_local_progress_sync_keys"
  static let pendingBookmarkChanges = "abstand_pending_bookmark_changes"
  static let browseAuthorsSortField = "abstand_browse_authors_sort_field"
  static let browseAuthorsSortDescending = "abstand_browse_authors_sort_desc"
  static let browseNarratorsSortField = "abstand_browse_narrators_sort_field"
  static let browseNarratorsSortDescending = "abstand_browse_narrators_sort_desc"
  static let browseSeriesSortField = "abstand_browse_series_sort_field"
  static let browseSeriesSortDescending = "abstand_browse_series_sort_desc"
  static let browseCollectionsSortField = "abstand_browse_collections_sort_field"
  static let browseCollectionsSortDescending = "abstand_browse_collections_sort_desc"
  static let browseGenresSortField = "abstand_browse_genres_sort_field"
  static let browseGenresSortDescending = "abstand_browse_genres_sort_desc"
  static let browseTagsSortField = "abstand_browse_tags_sort_field"
  static let browseTagsSortDescending = "abstand_browse_tags_sort_desc"
  /// Podcast-Tab in der Tab-Leiste (gecacht; unabhängig vom Bootstrap-Fetch).
  static let showPodcastsTab = "abstand_show_podcasts_tab"
  /// Audiobooks-Tab in der Tab-Leiste (gecacht; unabhängig vom Bootstrap-Fetch).
  static let showAudiobooksTab = "abstand_show_audiobooks_tab"
  /// eBooks-Tab in der Tab-Leiste (gecacht; unabhängig vom Bootstrap-Fetch).
  static let showEbooksTab = "abstand_show_ebooks_tab"
  /// Akzentfarbe als „r,g,b“ (0…1) in sRGB.
  static let appearanceAccentRGB = "abstand_appearance_accent_rgb"
  static let appearanceAccentRGBDark = "abstand_appearance_accent_rgb_dark"
  static let appearanceAccentRGBLight = "abstand_appearance_accent_rgb_light"
  static let appearanceMode = "abstand_appearance_mode"
  /// Einmalig: alte Standard-Akzente (Gelb/Petrol) auf Paper-Zinnober umstellen.
  static let appearancePaperAccentMigrated = "abstand_appearance_paper_accent_migrated"
  static let libraryBookCardStyle = "abstand_library_book_card_style"
  static let libraryPodcastCardStyle = "abstand_library_podcast_card_style"
  static let translationTargetLanguageCode = "abstand_translation_target_language"
  /// Trinkgeld-Angebot wurde beim Start einmal gezeigt.
  static let tipOfferShown = "abstand_tip_offer_shown"
}
}
