import SwiftUI
import os

// MARK: - Entity detail (author / series / narrator)

struct BooksEntityDetailNavigationModifier: ViewModifier {
  @EnvironmentObject private var model: AppModel
  let tab: AppModel.MainTab

  private var navBinding: Binding<BooksEntityDetailNav?> {
    switch tab {
    case .library:
      Binding(
        get: { model.libraryEntityDetailNav },
        set: { model.libraryEntityDetailNav = $0 }
      )
    case .start:
      Binding(
        get: { model.homeEntityDetailNav },
        set: { model.homeEntityDetailNav = $0 }
      )
    case .ebooks:
      Binding(
        get: { model.ebooksEntityDetailNav },
        set: { model.ebooksEntityDetailNav = $0 }
      )
    case .podcasts:
      Binding.constant(nil)
    case .search:
      Binding(
        get: { model.searchEntityDetailNav },
        set: { model.searchEntityDetailNav = $0 }
      )
    }
  }

  func body(content: Content) -> some View {
    content.navigationDestination(item: navBinding) { nav in
      BooksEntityDetailView(nav: nav)
    }
  }
}

extension View {
  func booksEntityDetailNavigation(for tab: AppModel.MainTab) -> some View {
    modifier(BooksEntityDetailNavigationModifier(tab: tab))
  }
}

struct BooksEntityDetailView: View {
  @EnvironmentObject private var model: AppModel
  let nav: BooksEntityDetailNav
  @State private var headerTintColor: Color = AppTheme.background
  @State private var headerCoverImageForTint: UIImage?
  @Environment(\.dismiss) private var dismiss
  @State private var collectionEditTarget: TitleListEditTarget?
  @State private var confirmDeleteCollection = false
  @State private var collectionTitle: String?
  @State private var collectionError: String?
  @State private var downloadPrompt: BulkDownloadPrompt?
  /// Vollständige Reihe, solange die Seite selbst erst einen Teil geladen hat.
  @State private var fullSeriesBooks: [ABSBook] = []

  /// Kein Cover, kein Cover-Tint — nur Standard-Hintergrund (Palette).
  private var usesPlainDetailBackground: Bool {
    switch nav.kind {
    case .narrator, .genre, .tag, .collection: return true
    default: return false
    }
  }

  private var detailScrollBackgroundColor: Color {
    usesPlainDetailBackground ? model.appearancePalette.background : headerTintColor
  }

  private var showsEntityDescription: Bool {
    nav.kind == .author || nav.kind == .collection
  }

  private var entityDetailIsCurrent: Bool {
    model.entityDetailMatches(nav)
  }

  private var bookCountLabel: String? {
    let n: Int?
    if entityDetailIsCurrent {
      if model.entityDetailTotal > 0 {
        n = model.entityDetailTotal
      } else if !model.entityDetailBooks.isEmpty {
        n = model.entityDetailBooks.count
      } else if model.entityDetailLoading {
        n = nav.numBooks
      } else {
        n = nil
      }
    } else {
      n = nav.numBooks
    }
    guard let n, n > 0 else { return nil }
    return n == 1 ? String(localized: "1 book") : String(localized: "\(n) books")
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        headerSection
        if showsEntityDescription {
          entityDescriptionSection
        }
        booksSection
      }
      .padding(.horizontal, AppTheme.Layout.tabPaddingH)
      .padding(.top, AppTheme.Layout.withinSectionSpacing)
      .padding(
        .bottom, AppTheme.Layout.scrollBottomInsetBase + model.nowPlayingAccessoryScrollBottomInset)
    }
    .scrollContentBackground(.hidden)
    .abstandDetailScrollBackground(detailScrollBackgroundColor)
    .navigationTitle("")
    .toolbarTitleDisplayMode(.inline)
    .toolbar {
      if nav.kind == .collection || nav.kind == .series {
        ToolbarItem(placement: .topBarTrailing) { titleListMenu }
      }
    }
    .sheet(item: $collectionEditTarget) { target in
      TitleListEditSheet(target: target, store: model.playlists) { name in
        collectionTitle = name
        Task { await model.reloadEntityDetail(for: nav, reset: true) }
      }
      .environmentObject(model)
      .themeAccentFromAppModel(model)
    }
    .alert("Delete collection?", isPresented: $confirmDeleteCollection) {
      Button("Cancel", role: .cancel) {}
      Button("Delete collection", role: .destructive) {
        Task {
          do {
            try await model.playlists.deleteCollection(id: nav.entityId)
            dismiss()
          } catch {
            collectionError = error.localizedDescription
          }
        }
      }
    } message: {
      Text("The collection is removed for everyone on this server. The books stay.")
    }
    .titleListErrorAlert($collectionError)
    .bulkDownloadAlert($downloadPrompt)
    .task(id: missingSeriesKey) {
      guard missingSeriesKey != nil,
        let libraryId = nav.libraryId ?? model.booksCatalogLibrary?.id,
        let books = try? await model.booksInSeries(id: nav.entityId, libraryId: libraryId)
      else { return }
      fullSeriesBooks = books
    }
    .task(id: nav.id) {
      if !model.entityDetailMatches(nav) {
        model.prepareEntityDetail(for: nav)
      }
      if !usesPlainDetailBackground {
        headerTintColor = model.appearancePalette.background
      }
      await model.reloadEntityDetail(for: nav, reset: true)
      if !usesPlainDetailBackground {
        await loadHeaderTint()
      }
    }
    .refreshable {
      await model.refreshEntityDetail(for: nav)
      if !usesPlainDetailBackground {
        await loadHeaderTint()
      }
    }
    .onChange(of: model.entityDetailBooks.count) { _, _ in
      guard nav.kind == .series else { return }
      Task { await loadHeaderTint() }
    }
    .onChange(of: model.appearanceThemeRevision) { _, _ in
      applyHeaderTintFromStoredImage()
    }
  }

  /// Gesetzt, wenn von einer langen Reihe noch Seiten fehlen.
  private var missingSeriesKey: String? {
    guard nav.kind == .series, entityDetailIsCurrent, !model.entityDetailBooks.isEmpty,
      model.entityDetailBooks.count < model.entityDetailTotal, model.mayUseServerNetwork
    else { return nil }
    return "\(nav.id)|\(model.entityDetailTotal)"
  }

  private var bulkTitles: [UpcomingTitle] {
    guard entityDetailIsCurrent else { return [] }
    let books = missingSeriesKey == nil ? model.entityDetailBooks : fullSeriesBooks
    return books.filter(\.isPlayableAudiobook).map(UpcomingTitle.book)
  }

  /// Leer wäre das Menü ein Knopf ohne Wirkung.
  private var titleListMenuIsEmpty: Bool {
    let mayEdit = nav.kind == .collection && (model.canUpdateLibrary || model.canDeleteLibrary)
    return bulkTitles.isEmpty && !mayEdit
  }

  private var titleListMenu: some View {
    Menu {
      BulkTitleMenuItems(titles: bulkTitles, prompt: $downloadPrompt)
      if nav.kind == .collection {
        Section { collectionEditItems }
          .disabled(!model.isNetworkReachable)
      }
    } label: {
      Image(systemName: "ellipsis.circle")
        .foregroundStyle(model.appearancePalette.textPrimary)
    }
    .accessibilityLabel(String(localized: "More actions", comment: "Accessibility"))
    .disabled(titleListMenuIsEmpty)
  }

  @ViewBuilder
  private var collectionEditItems: some View {
    if model.canUpdateLibrary {
      Button {
        guard let libraryId = nav.libraryId ?? model.selectedBooksLibrary?.id else { return }
        Task {
          do {
            collectionEditTarget = try await model.playlists.collectionEditTarget(
              id: nav.entityId, fallbackLibraryId: libraryId)
          } catch {
            collectionError = error.localizedDescription
          }
        }
      } label: {
        Label("Edit", systemImage: "pencil")
      }
    }
    if model.canDeleteLibrary {
      Button(role: .destructive) {
        confirmDeleteCollection = true
      } label: {
        Label("Delete collection", systemImage: "trash")
      }
    }
  }

  private func applyHeaderTintFromStoredImage() {
    guard !usesPlainDetailBackground else {
      headerTintColor = model.appearancePalette.background
      return
    }
    if let headerCoverImageForTint {
      headerTintColor = coverDominantBackgroundTint(from: headerCoverImageForTint)
    } else {
      headerTintColor = model.appearancePalette.background
    }
  }

  private var headerSection: some View {
    VStack(alignment: .leading, spacing: AppTheme.Layout.rowSpacing) {
      if showsEntityDetailCover {
        HStack {
          Spacer()
          entityCover
          Spacer()
        }
      }
      VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
        Text(collectionTitle ?? nav.title)
          .font(.title2.weight(.bold))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text(nav.filterSummaryPrefix)
          .font(.subheadline.weight(.semibold))
          .abstandAccentForeground()
        if let bookCountLabel {
          Text(bookCountLabel)
            .font(.subheadline)
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
      }
    }
  }

  /// Narrator / Genre / Tag / Collection: kein Cover — nur Titelblock.
  private var showsEntityDetailCover: Bool {
    !usesPlainDetailBackground
  }

  @ViewBuilder
  private var entityCover: some View {
    if nav.kind == .author, let url = model.authorImageURL(authorId: nav.entityId) {
      CoverImageView(
        url: url,
        token: model.token,
        itemId: "author:\(nav.entityId)",
        cacheAccount: model.coverImageCacheAccountDirectory(),
        cacheRevision: model.coverImageCacheRevision,
        contentMode: .fill
      )
      .aspectRatio(1, contentMode: .fill)
      .containerRelativeFrame(.horizontal) { w, _ in w * 0.8 }
      .clipShape(Circle())
    } else if nav.kind == .series {
      seriesDetailCover
    } else if let url = model.entityDetailCoverURL(for: nav) {
      CoverImageView(
        url: url,
        token: model.token,
        itemId: entityCoverCacheItemId,
        cacheAccount: model.coverImageCacheAccountDirectory(),
        cacheRevision: model.coverImageCacheRevision
      )
      .aspectRatio(1, contentMode: .fit)
      .containerRelativeFrame(.horizontal) { w, _ in w * 0.8 }
      .clipShape(RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous))
    } else {
      entityCoverPlaceholder
    }
  }

  /// Erstes Serien-Band: 1:1 mit zentriertem Cover und Letterboxing.
  @ViewBuilder
  private var seriesDetailCover: some View {
    let book = model.entityDetailBooks.first
    let bookId = book?.id ?? ""
    DetailHeroCoverFrame(aspectRatio: 1) {
      if let book, !bookId.isEmpty, let url = model.coverURL(for: bookId, tier: .hero) {
        SquareCoverImageView(
          url: url,
          token: model.token,
          itemId: bookId,
          cacheAccount: model.coverImageCacheAccountDirectory(),
          cacheScopeId: model.coverImageCacheScopeId(for: bookId, tier: .hero),
          cacheRevision: model.coverImageCacheRevision(forItemUpdatedAt: book.updatedAt)
        )
      } else {
        ZStack {
          model.appearancePalette.card
          Image(systemName: "books.vertical")
            .font(.largeTitle)
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }

  @ViewBuilder
  private var entityCoverPlaceholder: some View {
    if nav.kind == .author {
      ZStack {
        Circle()
          .fill(model.appearancePalette.card)
        Image(systemName: entityPlaceholderIcon)
          .font(.largeTitle)
          .foregroundStyle(model.appearancePalette.textSecondary)
      }
      .aspectRatio(1, contentMode: .fit)
      .containerRelativeFrame(.horizontal) { w, _ in w * 0.8 }
      .clipShape(Circle())
    } else {
      ZStack {
        RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous)
          .fill(model.appearancePalette.card)
        Image(systemName: entityPlaceholderIcon)
          .font(.largeTitle)
          .foregroundStyle(model.appearancePalette.textSecondary)
      }
      .aspectRatio(1, contentMode: .fit)
      .containerRelativeFrame(.horizontal) { w, _ in w * 0.8 }
      .clipShape(RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous))
    }
  }

  private var entityCoverCacheItemId: String {
    switch nav.kind {
    case .author: return "author:\(nav.entityId)"
    case .series: return "series:\(nav.entityId)"
    case .narrator: return "narrator:\(nav.entityId)"
    case .collection: return "collection:\(nav.entityId)"
    case .genre: return "genre:\(nav.entityId)"
    case .tag: return "tag:\(nav.entityId)"
    }
  }

  private var entityPlaceholderIcon: String {
    switch nav.kind {
    case .author: return "person.crop.circle"
    case .series: return "books.vertical"
    case .narrator: return "waveform"
    case .collection: return "folder"
    case .genre: return "sparkles"
    case .tag: return "tag"
    }
  }

  @ViewBuilder
  private var entityDescriptionSection: some View {
    if !entityDetailIsCurrent || !model.entityDetailMetaReady {
      AbstandLoadingSpinner(
        controlSize: .regular,
        verticalPadding: AppTheme.Layout.tightSpacing,
        alignment: .leading
      )
    } else {
      entityDetailMetaRow(
        String(localized: "Description"),
        absPlainText(fromHTML: model.entityDetailDescription).nilIfEmpty ?? "—")
    }
  }

  @ViewBuilder
  private var booksSection: some View {
    if nav.kind == .author {
      authorGroupedBooksSection
    } else {
      flatEntityDetailBooksSection
    }
  }

  @ViewBuilder
  private var authorGroupedBooksSection: some View {
    let seriesSections = model.entityDetailAuthorSeriesSections
    let standalone = model.entityDetailAuthorStandaloneBooks
    let isEmpty = seriesSections.isEmpty && standalone.isEmpty

    if !entityDetailIsCurrent || (model.entityDetailLoading && isEmpty) {
      AbstandLoadingSpinner()
    } else if isEmpty {
      AbstandSectionEmptyState(text: String(localized: "No books found."))
    } else {
      VStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        ForEach(seriesSections) { section in
          VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
            entityDetailSectionHeading(section.name)
            authorDetailBooksList(books: section.books)
          }
        }
        if !standalone.isEmpty {
          VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
            entityDetailSectionHeading(seriesSections.isEmpty ? String(localized: "Books") : String(localized: "Other books"))
            authorDetailBooksList(books: standalone)
          }
        }
      }
    }
  }

  @ViewBuilder
  private var flatEntityDetailBooksSection: some View {
    VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
      entityDetailSectionHeading(String(localized: "Books"))
      if !entityDetailIsCurrent || (model.entityDetailLoading && model.entityDetailBooks.isEmpty) {
        AbstandLoadingSpinner()
      } else if model.entityDetailBooks.isEmpty {
        AbstandSectionEmptyState(text: String(localized: "No books found."))
      } else {
        LibraryBookCardsFlow {
          ForEach(model.entityDetailBooks) { book in
            AuthorDetailBookListCard(book: book, model: model)
              .task(id: book.id) {
                await model.loadMoreEntityDetailIfNeeded(nav: nav, currentItemId: book.id)
              }
          }
        }
      }
    }
  }

  private func entityDetailSectionHeading(_ title: String) -> some View {
    Text(title)
      .font(DetailHeroTypography.metaLabel)
      .foregroundStyle(model.appearancePalette.textSecondary)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func authorDetailBooksList(books: [ABSBook]) -> some View {
    LibraryBookCardsFlow {
      ForEach(books) { book in
        AuthorDetailBookListCard(book: book, model: model)
      }
    }
  }

  private func entityDetailMetaRow(_ key: String, _ value: String) -> some View {
    HStack(alignment: .top, spacing: AppTheme.Layout.withinSectionSpacing) {
      Text(key)
        .font(.footnote)
        .foregroundStyle(model.appearancePalette.textSecondary)
        .frame(width: AppTheme.Layout.metaLabelColumnWidth, alignment: .leading)
      Text(value)
        .font(.subheadline)
        .foregroundStyle(model.appearancePalette.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func loadHeaderTint() async {
    guard !usesPlainDetailBackground else { return }

    let url: URL?
    if nav.kind == .author {
      url = model.authorImageURL(authorId: nav.entityId)
    } else if nav.kind == .series, let bookId = model.entityDetailBooks.first?.id {
      url = model.coverURL(for: bookId, tier: .hero)
    } else {
      url = model.entityDetailCoverURL(for: nav)
    }
    guard let url else { return }

    // Vorher lud dieser Header sein Cover bei jedem Öffnen neu — ohne Cache, obwohl dasselbe
    // Bild meist schon in `CoverImageCache` liegt. Jetzt derselbe Key und derselbe Ladevorgang.
    let scopeId: String
    let revision: Int
    if nav.kind == .series, let bookId = model.entityDetailBooks.first?.id {
      scopeId = "\(bookId)#cover-hero"
      revision = model.coverImageCacheRevision(forBookId: bookId)
    } else {
      scopeId = "entity:\(nav.kind.rawValue):\(nav.entityId)#cover-hero"
      revision = model.coverImageCacheRevision
    }
    let key = CoverImageCache.cacheKey(scopeId: scopeId, revision: revision)
    guard
      let image = await CoverImageCache.loadHeroImage(
        itemId: key,
        account: model.coverImageCacheAccountDirectory(),
        coverURL: url,
        token: model.token
      )
    else { return }
    guard !Task.isCancelled else { return }
    headerCoverImageForTint = image
    headerTintColor = coverDominantBackgroundTint(from: image)
  }
}

extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
