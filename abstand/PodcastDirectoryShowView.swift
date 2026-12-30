import SwiftUI
import UIKit

/// Sendungsdetail im „Add podcast“-Flow: zeigt alles, was Verzeichnis **und** RSS-Feed über eine
/// noch nicht abonnierte Sendung hergeben — Beschreibung, Kategorien, Sprache, Feedtyp und die
/// vollständige Folgenliste inklusive Folgen, die noch nicht in der Bibliothek liegen.
///
/// Design folgt den Buch-/Folgen-Details: Hero (Cover + Titel), Aktionsbereich, Meta-Karten
/// (`DetailDetailSectionCard` + `DetailMetaField`) und eine Disclosure für die Folgen.
struct PodcastDirectoryShowView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  @Environment(\.openURL) private var openURL

  let hit: ABSPodcastDirectorySearchHit

  @State private var descriptionExpanded = false
  @State private var episodesExpanded = true
  @State private var showsAllEpisodes = false
  @State private var expandedEpisodeIds: Set<String> = []
  @State private var subscribeError: String?
  @State private var coverTintColor: Color = AppTheme.background
  @State private var coverImageForTint: UIImage?
  /// Persistierter Cover-Durchschnitts-RGB (`DetailCoverAverageRGBCache`) — Seed beim Öffnen,
  /// bevor das Hero-Cover geladen ist; auch Basis für Theme-Wechsel ohne Bild im Speicher.
  @State private var cachedCoverAverageRGB: (r: Double, g: Double, b: Double)?
  /// Memo für den synchronen Cover-Tint-Seed (sonst Disk-Read pro `body`, zweimal).
  @State private var coverTintMemo = CoverDominantTintSeedMemo()

  /// Erste Seite der Folgenliste — lange Feeds (oft 500+) bleiben scrollbar schnell.
  private let initialEpisodeCount = 20

  private var palette: AppColorPalette { model.appearancePalette }
  private var preview: ABSPodcastFeedPreview? { model.podcastDirectoryPreview(for: hit) }
  private var isLoading: Bool { model.podcastDirectoryPreviewIsLoading(for: hit) }
  private var loadError: String? { model.podcastDirectoryPreviewError(for: hit) }
  private var libraryShow: ABSBook? { model.podcastLibraryShowMatchingDirectoryHit(hit) }
  private var isInLibrary: Bool { libraryShow != nil }
  private var isSubscribing: Bool { model.podcastSubscribeInProgressDirectoryHitId == hit.id }

  private var displayTitle: String {
    let fromFeed = preview?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !fromFeed.isEmpty { return fromFeed }
    let raw = hit.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? String(localized: "Podcast") : raw
  }

  private var displayAuthor: String? {
    (preview?.author ?? hit.artistName)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
  }

  private var coverURL: URL? {
    let raw = preview?.imageUrl ?? hit.cover
    return raw.flatMap(URL.init(string:))
  }

  /// Cache-Schlüssel wie in der Trefferliste — Cover ist beim Öffnen schon geladen.
  private var coverCacheItemId: String { "podcast-dir:\(hit.id)" }

  /// Der persistierte Cover-Durchschnitt steht bereits vor `.task` zur Verfügung.
  /// Memoisiert (`CoverDominantTintSeedMemo`): neu nur bei anderem Scope oder Theme.
  private var resolvedCoverTint: Color {
    coverTintMemo.tint(
      account: model.coverImageCacheAccountDirectory(),
      itemId: coverCacheItemId,
      heroScopeId: coverCacheItemId,
      fallbackScopeId: nil,
      revision: 0,
      themeRevision: model.appearanceThemeRevision
    ) ?? coverTintColor
  }

  var body: some View {
    let coverTint = resolvedCoverTint
    return ScrollView {
      // Rhythmus wie `BookDetailView`: Hero, Aktionsleiste und Meta-Karten in einem Block.
      VStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        VStack(spacing: 0) {
          heroSection
          VStack(alignment: .leading, spacing: DetailMetaLayoutMetrics.sectionCardSpacing) {
            subscribeSection
              .padding(.top, AppTheme.Layout.detailPlayButtonTopPadding)
              .padding(.bottom, AppTheme.Layout.detailPlayButtonBottomPadding)
            VStack(alignment: .leading, spacing: DetailMetaLayoutMetrics.sectionCardSpacing) {
              feedStateSection
              metadataCards
              episodesSection
            }
            .padding(.top, AppTheme.Layout.detailMetaAfterPlaySpacing)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, AppTheme.Layout.tabPaddingH)
      .padding(.top, AppTheme.Layout.withinSectionSpacing)
      .padding(
        .bottom,
        AppTheme.Layout.scrollBottomInsetBase + model.nowPlayingAccessoryScrollBottomInset
      )
    }
    .scrollContentBackground(.hidden)
    .abstandDetailScrollBackground(coverTint)
    // Karten in der Farbfamilie des Cover-Tint-Hintergrunds statt neutraler Palette-`card`.
    .detailSectionCardsTinted(fromBackgroundTint: coverTint)
    .navigationTitle("")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
    .onChange(of: model.appearanceThemeRevision) { _, _ in
      applyCoverTintFromStoredImage()
    }
    .task(id: hit.id) {
      seedCoverTintFromLocalCache()
      await loadCoverTint()
    }
    // Feed (mit allen Folgen) erst nach dem Abonnieren laden — vorher reichen die Verzeichnisdaten
    // (Titel, Host, Cover, Beschreibung, Genres, Folgenzahl, letztes Release) für die Seite.
    // Erst nach dem Abonnieren sinnvoll — deshalb an `libraryShow` gekoppelt und nicht an `hit.id`.
    .task(id: libraryShow?.id) {
      guard isInLibrary else { return }
      await model.loadPodcastDirectoryPreview(for: hit)
      await model.loadPodcastDirectoryLibraryEpisodeTitles(for: hit)
    }
    .refreshable {
      guard isInLibrary else { return }
      await model.loadPodcastDirectoryPreview(for: hit, forceReload: true)
    }
    .alert("Could not subscribe", isPresented: Binding(
      get: { subscribeError != nil },
      set: { if !$0 { subscribeError = nil } }
    )) {
      Button("OK", role: .cancel) { subscribeError = nil }
    } message: {
      Text(subscribeError ?? "")
    }
  }

  // MARK: Hero

  @ViewBuilder
  private var heroSection: some View {
    VStack(spacing: 0) {
      DetailHeroCoverFrame {
        SquareCoverImageView(
          url: coverURL,
          token: model.token,
          itemId: coverCacheItemId,
          cacheAccount: model.coverImageCacheAccountDirectory(),
          cacheRevision: model.coverImageCacheRevision,
          requiresAuthorization: false
        )
      }
      DetailHeroInfoSection(
        title: displayTitle,
        subtitle: displayAuthor,
        tertiaryParts: heroTertiaryParts
      )
    }
    .frame(maxWidth: .infinity)
  }

  /// „128 episodes · Latest Sep 2, 2026 · Explicit“ — nur vorhandene Angaben.
  private var heroTertiaryParts: [String] {
    var parts: [String] = []
    if let count = episodeCount {
      parts.append(count == 1 ? String(localized: "1 episode") : String(localized: "\(count) episodes"))
    }
    if let latest = latestEpisodeLabel {
      parts.append(String(localized: "Latest \(latest)"))
    }
    if preview?.explicit ?? hit.explicit ?? false {
      parts.append(String(localized: "Explicit"))
    }
    return parts
  }

  private var episodeCount: Int? {
    if let preview, !preview.episodes.isEmpty { return preview.episodeCount }
    if let n = hit.trackCount, n > 0 { return n }
    return nil
  }

  private var latestEpisodeLabel: String? {
    if let ms = preview?.latestEpisodePublishedAt, ms > 0 { return Self.dateLabel(millis: ms) }
    // Ohne Feed: iTunes-`releaseDate` ist das Datum der neuesten Folge.
    return hit.releaseDate.flatMap(Self.dateLabel(isoDay:))
  }

  // MARK: Subscribe

  @ViewBuilder
  private var subscribeSection: some View {
    // Gleiche Pille und Maße wie der Play-Button der Buchseite.
    VStack(spacing: DetailMetaLayoutMetrics.linkRowSpacing) {
      if isInLibrary {
        // Abonniert: kein „Open in library“ — die Folgenliste darunter (Einzel-Download) ist die
        // eigentliche Aktion. Einheitlicher „In library“-Status (Icon + Text, Akzent).
        Label("In library", systemImage: "checkmark.circle.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(themeAccent)
          .frame(maxWidth: .infinity)
      } else {
        DetailHeroStandalonePrimaryAction(
          kind: isSubscribing ? .subscribing : .subscribe,
          enabled: canSubscribe && !isSubscribing
        ) {
          Task {
            // Erfolg zeigt sich am Zustand („Open in library“) — der Feed-Cache bleibt gültig.
            if let failure = await model.subscribeToPodcastDirectoryHitReportingError(hit), !failure.isEmpty {
              subscribeError = failure
            }
          }
        }

        Text(subscribeHint)
          .font(.caption)
          .foregroundStyle(palette.textSecondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity)
      }
    }
    .frame(maxWidth: .infinity)
  }

  private var canSubscribe: Bool {
    guard model.isNetworkReachable else { return false }
    return (hit.feedUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
  }

  private var subscribeHint: String {
    if hit.feedUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
      return String(localized: "This result has no RSS feed URL and cannot be added.")
    }
    if !model.isNetworkReachable {
      return String(localized: "Connect to your server to add this show.")
    }
    return String(localized: "Adds the show to your Audiobookshelf library and downloads new episodes automatically.")
  }

  // MARK: Feed load state

  @ViewBuilder
  private var feedStateSection: some View {
    // Kein Lade-Spinner: der Feed liefert nur Zusatzdetails (Beschreibung, Laufzeit, Folgenzahl) —
    // die Seite steht sofort mit den Verzeichnisdaten, Details erscheinen still nach.
    // Ein Spinner an dieser Stelle wirkte wie eine Folgenliste, die nie erscheint.
    if preview == nil {
      if !isLoading, let loadError {
        DetailDetailSectionCard {
          DetailMetaField(title: String(localized: "Feed")) {
            VStack(alignment: .leading, spacing: DetailMetaLayoutMetrics.linkRowSpacing) {
              AbstandInlineNotice(text: loadError, isError: true)
              Button("Try again") {
                Task { await model.loadPodcastDirectoryPreview(for: hit, forceReload: true) }
              }
              .buttonStyle(AbstandProminentButtonStyle())
              .disabled(!model.isNetworkReachable)
            }
          }
        }
      }
    }
  }

  // MARK: Metadata cards

  @ViewBuilder
  private var metadataCards: some View {
    if let about = aboutText {
      DetailDetailSectionCard {
        DetailMetaField(title: String(localized: "Description")) {
          DetailMetaExpandableTextBlock(text: about, isExpanded: $descriptionExpanded)
        }
      }
    }

    if !categories.isEmpty {
      DetailDetailSectionCard {
        DetailMetaField(title: String(localized: "Categories")) {
          DetailMetaTextBlock(text: categories.joined(separator: ", "))
        }
      }
    }

    if !showDetailRows.isEmpty {
      DetailDetailSectionCard {
        VStack(alignment: .leading, spacing: DetailMetaLayoutMetrics.sectionCardSpacing) {
          ForEach(showDetailRows, id: \.title) { row in
            DetailMetaField(title: row.title) {
              DetailMetaTextBlock(text: row.value)
            }
          }
        }
      }
    }

    if let page = pageURL {
      DetailDetailSectionCard {
        DetailMetaField(title: String(localized: "Links")) {
          DetailMetaLink(title: String(localized: "Open in Apple Podcasts")) { openURL(page) }
        }
      }
    }
  }

  private var aboutText: String? {
    if let d = preview?.descriptionPlain, !d.isEmpty { return d }
    return absPlainText(fromHTML: hit.descriptionPlain).nilIfEmpty
  }

  private var categories: [String] {
    if let c = preview?.categories, !c.isEmpty { return c }
    return (hit.genres ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
  }

  private var pageURL: URL? {
    (preview?.pageUrl ?? hit.pageUrl).flatMap(URL.init(string:))
  }

  /// Nur Zeilen mit Inhalt — leere Feed-Felder erzeugen keine leeren Karten.
  private var showDetailRows: [(title: String, value: String)] {
    var rows: [(title: String, value: String)] = []
    if let language = preview?.language?.nilIfEmpty {
      rows.append((title: String(localized: "Language"), value: language))
    }
    if let type = preview?.type?.nilIfEmpty {
      rows.append((title: String(localized: "Feed type"), value: type.capitalized))
    }
    if let total = preview?.totalDurationSeconds, total > 0 {
      rows.append((title: String(localized: "Total runtime"), value: formatPlaybackDurationShortHuman(total)))
    }
    if let release = hit.releaseDate?.nilIfEmpty, let label = Self.dateLabel(isoDay: release) {
      rows.append((title: String(localized: "First release"), value: label))
    }
    if let feed = (preview?.feedUrl ?? hit.feedUrl)?.nilIfEmpty {
      rows.append((title: String(localized: "RSS feed"), value: feed))
    }
    return rows
  }

  // MARK: Episodes

  /// Folgenliste nur, wenn daraus auch einzelne Folgen geladen werden können (Sendung abonniert,
  /// Download-Recht) — als reine Leseliste hilft sie beim Hinzufügen nicht.
  private var showsEpisodeList: Bool {
    isInLibrary && model.podcastDirectoryCanDownloadEpisodes
  }

  @ViewBuilder
  private var episodesSection: some View {
    if showsEpisodeList, let preview, !preview.episodes.isEmpty {
      DetailMetaDisclosure(title: String(localized: "Episodes"), isExpanded: $episodesExpanded) {
        VStack(alignment: .leading, spacing: 0) {
          let episodes = visibleEpisodes(from: preview.episodes)
          // Position als Identität — manche Feeds vergeben denselben GUID mehrfach.
          ForEach(Array(episodes.enumerated()), id: \.offset) { idx, episode in
            episodeRow(episode)
            if idx < episodes.count - 1 {
              Divider().background(palette.textSecondary.opacity(0.15))
            }
          }
          if preview.episodes.count > initialEpisodeCount {
            Button(showsAllEpisodes ? "Show fewer episodes" : "Show all \(preview.episodes.count) episodes") {
              showsAllEpisodes.toggle()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(themeAccent)
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, DetailMetaLayoutMetrics.linkRowSpacing)
          }
        }
      }
      .tint(model.appearanceAccentColor)
    } else if showsEpisodeList, preview != nil, !isLoading {
      DetailDetailSectionCard {
        DetailMetaField(title: String(localized: "Episodes")) {
          AbstandSectionEmptyState(text: String(localized: "This feed does not list any episodes yet."))
        }
      }
    }
  }

  private func visibleEpisodes(
    from episodes: [ABSPodcastFeedPreviewEpisode]
  ) -> [ABSPodcastFeedPreviewEpisode] {
    guard !showsAllEpisodes, episodes.count > initialEpisodeCount else { return episodes }
    return Array(episodes.prefix(initialEpisodeCount))
  }

  @ViewBuilder
  private func episodeRow(_ episode: ABSPodcastFeedPreviewEpisode) -> some View {
    let expanded = expandedEpisodeIds.contains(episode.id)
    HStack(alignment: .top, spacing: AppTheme.Layout.rowSpacing) {
      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(episode.title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(palette.textPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
        if let meta = episodeMetaLine(episode) {
          Text(meta)
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.textSecondary)
        }
        if let text = episode.descriptionPlain ?? episode.subtitle {
          Text(text)
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
            .lineLimit(expanded ? nil : 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      // Tap-Geste bleibt auf der Textspalte — auf der ganzen Zeile würde sie den
      // Download-Button verschlucken.
      .onTapGesture {
        if expanded {
          expandedEpisodeIds.remove(episode.id)
        } else {
          expandedEpisodeIds.insert(episode.id)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityHint(expanded ? "Collapse episode notes" : "Expand episode notes")

      episodeDownloadControl(episode)
    }
    .padding(.vertical, AppTheme.Layout.rowVerticalPadding)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// Einzeldownload einer Feed-Folge auf den Server. Sichtbar nur für Server-Verwalter und nur
  /// bei abonnierter Sendung — Audiobookshelf kennt Folgen ausschließlich innerhalb eines
  /// Library-Items, ohne Abo gibt es kein Ziel für den Download.
  @ViewBuilder
  private func episodeDownloadControl(_ episode: ABSPodcastFeedPreviewEpisode) -> some View {
    if isInLibrary, model.podcastDirectoryCanDownloadEpisodes, episode.canDownloadToServer,
      let key = model.podcastDirectoryEpisodeKey(for: episode, hit: hit)
    {
      if model.podcastDirectoryEpisodeIsInLibrary(episode, hit: hit) {
        Image(systemName: "checkmark.circle.fill")
          .font(.title3)
          .foregroundStyle(model.appearanceAccentColor)
          .accessibilityLabel("Episode already in library")
      } else if model.podcastDirectoryEpisodeDownloadInProgressKeys.contains(key) {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Requesting download")
      } else {
        Button {
          Task { await model.downloadPodcastDirectoryEpisode(episode, hit: hit) }
        } label: {
          Image(systemName: "arrow.down.circle")
            .font(.title3)
            .foregroundStyle(themeAccent)
        }
        .buttonStyle(.plain)
        .disabled(!model.isNetworkReachable)
        .accessibilityLabel("Download episode to server")
      }
    }
  }

  /// „Sep 2, 2026 · 48 min · S2 · E14 · Trailer“ — nur was der Feed liefert.
  private func episodeMetaLine(_ episode: ABSPodcastFeedPreviewEpisode) -> String? {
    var parts: [String] = []
    if let ms = episode.publishedAt, ms > 0 {
      parts.append(Self.dateLabel(millis: ms))
    }
    if let seconds = episode.durationSeconds, seconds > 0 {
      parts.append(formatPlaybackDurationShortHuman(seconds))
    }
    if let numbering = episode.numberingLabel {
      parts.append(numbering)
    }
    if let special = episode.specialTypeLabel {
      parts.append(special)
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  // MARK: Cover tint

  private func applyCoverTintFromStoredImage() {
    if let coverImageForTint {
      coverTintColor = coverDominantBackgroundTint(from: coverImageForTint)
    } else if let rgb = cachedCoverAverageRGB {
      // Theme-Wechsel ohne Bild im Speicher: Tint aus dem persistierten RGB mit neuer Palette.
      coverTintColor = coverDominantBackgroundTint(
        fromAverageRed: rgb.r, green: rgb.g, blue: rgb.b)
    } else {
      coverTintColor = palette.background
    }
  }

  /// Zweiter Aufruf derselben Sendung: Tint sofort aus dem beim ersten Besuch persistierten
  /// Cover-Durchschnitts-RGB — kein Warten auf den Hero-Cover-Download.
  private func seedCoverTintFromLocalCache() {
    guard coverImageForTint == nil else { return }
    guard
      let rgb = DetailCoverAverageRGBCache.load(
        account: model.coverImageCacheAccountDirectory(), itemId: coverCacheItemId)
    else { return }
    cachedCoverAverageRGB = rgb
    coverTintColor = coverDominantBackgroundTint(
      fromAverageRed: rgb.r, green: rgb.g, blue: rgb.b)
  }

  private func loadCoverTint() async {
    let cacheKey = CoverImageCache.cacheKey(scopeId: coverCacheItemId, revision: 0)
    guard let image = await CoverImageCache.loadHeroImage(
      itemId: cacheKey,
      account: model.coverImageCacheAccountDirectory(),
      coverURL: coverURL,
      token: model.token,
      requiresAuthorization: false
    ) else { return }
    await MainActor.run {
      coverImageForTint = image
      coverTintColor = coverDominantBackgroundTint(from: image)
      if let (r, g, b) = coverAverageRGB(from: image) {
        cachedCoverAverageRGB = (Double(r), Double(g), Double(b))
        DetailCoverAverageRGBCache.save(
          account: model.coverImageCacheAccountDirectory(),
          itemId: coverCacheItemId,
          red: Double(r), green: Double(g), blue: Double(b)
        )
        coverTintMemo.invalidate()
      }
    }
  }

  // MARK: Date helpers

  nonisolated private static func dateLabel(millis: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
      .formatted(date: .abbreviated, time: .omitted)
  }

  /// iTunes liefert `releaseDate` als ISO-String — nur den Tag anzeigen.
  nonisolated private static func dateLabel(isoDay value: String) -> String? {
    let day = String(value.prefix(10))
    guard day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
      return value.nilIfEmpty
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    guard let date = formatter.date(from: day) else { return day }
    return date.formatted(date: .abbreviated, time: .omitted)
  }
}
