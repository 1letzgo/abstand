import SwiftUI

/// Navigation zur Playlist-Seite (Audiobooks- und Podcast-Tab).
struct PlaylistNav: Hashable, Identifiable {
  let id: String
  let libraryId: String
  let title: String
}

extension View {
  /// Einheitliche Fehlermeldung für Aktionen an Playlists und Sammlungen.
  func titleListErrorAlert(_ message: Binding<String?>) -> some View {
    alert(
      "Couldn’t save changes",
      isPresented: Binding(
        get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(message.wrappedValue ?? "")
    }
  }
}

// MARK: - Bereich in den Tabs

/// Bereich „Playlists“ im Audiobooks- bzw. Podcast-Tab.
struct PlaylistsBrowseSection: View {
  @EnvironmentObject private var model: AppModel
  @ObservedObject var store: PlaylistStore
  let libraryId: String?
  /// Nur der sichtbare Bereich lädt — die übrigen Seiten der Leiste liegen schon bereit.
  let isActive: Bool
  let countsEpisodes: Bool
  let onOpen: (PlaylistNav) -> Void

  private var playlists: [ABSPlaylist] { libraryId.map { store.playlists(libraryId: $0) } ?? [] }

  private var isLoading: Bool { libraryId.map { store.loadingLibraryIds.contains($0) } ?? false }

  private var emptyText: String {
    if !model.isNetworkReachable || model.offlineHomeUIActive {
      return String(localized: "Connect to the network to load playlists.")
    }
    return countsEpisodes
      ? String(localized: "No playlists yet. Open an episode and choose “Add to…” to create one.")
      : String(localized: "No playlists yet. Open a book and choose “Add to…” to create one.")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
      TabContentSectionTitle(title: BooksBrowseSection.playlists.title)
      if playlists.isEmpty, isLoading {
        AbstandLoadingSpinner()
      } else if playlists.isEmpty {
        AbstandSectionEmptyState(text: emptyText)
      } else {
        LazyVGrid(
          columns: AppTheme.Layout.facetTileGridColumns, alignment: .leading,
          spacing: AppTheme.Layout.withinSectionSpacing
        ) {
          ForEach(playlists) { playlist in
            Button {
              onOpen(PlaylistNav(id: playlist.id, libraryId: playlist.libraryId, title: playlist.name))
            } label: {
              FacetBrowseTileCard(
                kind: .playlists, title: playlist.name, count: playlist.items.count,
                countsEpisodes: countsEpisodes)
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
    .task(id: "\(libraryId ?? "")|\(isActive)") {
      guard isActive, let libraryId else { return }
      await store.load(libraryId: libraryId)
    }
  }
}

// MARK: - Playlist-Seite

struct PlaylistDetailView: View {
  @EnvironmentObject private var model: AppModel
  let nav: PlaylistNav

  var body: some View {
    PlaylistDetailContent(store: model.playlists, nav: nav)
  }
}

private struct PlaylistDetailContent: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var store: PlaylistStore
  let nav: PlaylistNav

  @State private var editTarget: TitleListEditTarget?
  @State private var detailEpisode: ABSPodcastEpisodeListItem?
  @State private var confirmDelete = false
  @State private var errorText: String?
  @State private var downloadPrompt: BulkDownloadPrompt?
  /// Nach dem Löschen nicht noch kurz „leer“ zeigen.
  @State private var isDeleting = false

  private var playlist: ABSPlaylist? { store.playlist(id: nav.id, libraryId: nav.libraryId) }

  private func countLabel(_ playlist: ABSPlaylist) -> String {
    let n = playlist.items.count
    let isEpisodes = playlist.items.first?.episodeId != nil
    if isEpisodes { return n == 1 ? String(localized: "1 episode") : String(localized: "\(n) episodes") }
    return n == 1 ? String(localized: "1 book") : String(localized: "\(n) books")
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        header
        if let playlist, !playlist.items.isEmpty {
          LibraryBookCardsFlow {
            ForEach(playlist.items) { item in
              switch item.content {
              case .book(let book):
                AuthorDetailBookListCard(book: book, model: model)
              case .episode(let episode):
                LibraryPodcastListCard(
                  episode: episode, model: model, onOpenDetail: { detailEpisode = episode },
                  forceCompactListStyle: true)
              }
            }
          }
        } else if !isDeleting {
          AbstandSectionEmptyState(text: String(localized: "This playlist is empty."))
        }
      }
      .padding(.horizontal, AppTheme.Layout.tabPaddingH)
      .padding(.top, AppTheme.Layout.withinSectionSpacing)
      .padding(
        .bottom, AppTheme.Layout.scrollBottomInsetBase + model.nowPlayingAccessoryScrollBottomInset)
    }
    .scrollContentBackground(.hidden)
    .abstandDetailScrollBackground(model.appearancePalette.background)
    .navigationTitle("")
    .toolbarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) { menu }
    }
    .navigationDestination(item: $detailEpisode) { PodcastEpisodeDetailView(episode: $0) }
    .refreshable { await store.load(libraryId: nav.libraryId, force: true) }
    .onAppear { store.setVisible(playlist) }
    .onDisappear { store.clearVisible(id: nav.id) }
    .onChange(of: playlist) { _, updated in
      if let updated {
        store.setVisible(updated)
      } else if !store.loadingLibraryIds.contains(nav.libraryId) {
        // Gelöscht oder letzter Titel entfernt.
        dismiss()
      }
    }
    .sheet(item: $editTarget) { target in
      TitleListEditSheet(target: target, store: store)
        .environmentObject(model)
        .themeAccentFromAppModel(model)
    }
    .alert("Delete playlist?", isPresented: $confirmDelete) {
      Button("Cancel", role: .cancel) {}
      Button("Delete playlist", role: .destructive) { deletePlaylist() }
    } message: {
      Text("The playlist is removed from your account. The titles stay in the library.")
    }
    .titleListErrorAlert($errorText)
    .bulkDownloadAlert($downloadPrompt)
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: AppTheme.Layout.rowSpacing) {
      VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
        Text(playlist?.name ?? nav.title)
          .font(.title2.weight(.bold))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text("Playlist")
          .font(.subheadline.weight(.semibold))
          .abstandAccentForeground()
        if let playlist, !playlist.items.isEmpty {
          Text(countLabel(playlist))
            .font(.subheadline)
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
      }
      if let playlist, !playlist.items.isEmpty {
        Button {
          Task { await store.play(playlist) }
        } label: {
          Label("Play", systemImage: "play.fill")
        }
        .buttonStyle(AbstandPrimaryButtonStyle())
        .disabled(model.isPreparingPlayback)
        .accessibilityHint("Starts with the first title you haven’t finished")
      }
    }
  }

  private var menu: some View {
    let isOffline = !model.isNetworkReachable
    return Menu {
      if let playlist {
        BulkTitleMenuItems(
          titles: playlist.items.filter(\.isPlayable).map(\.upcomingTitle), prompt: $downloadPrompt)
        Divider()
        Button {
          editTarget = TitleListEditTarget(playlist: playlist)
        } label: {
          Label("Edit", systemImage: "pencil")
        }
        .disabled(isOffline)
      }
      Button(role: .destructive) {
        confirmDelete = true
      } label: {
        Label("Delete playlist", systemImage: "trash")
      }
      .disabled(isOffline)
    } label: {
      Image(systemName: "ellipsis.circle")
        .foregroundStyle(model.appearancePalette.textPrimary)
    }
    .accessibilityLabel(String(localized: "More actions", comment: "Accessibility"))
    .disabled(playlist == nil)
  }

  private func deletePlaylist() {
    guard let playlist else { return }
    isDeleting = true
    Task {
      do {
        try await store.deletePlaylist(playlist)
        dismiss()
      } catch {
        isDeleting = false
        errorText = error.localizedDescription
      }
    }
  }
}

// MARK: - Bearbeiten (Playlist und Sammlung)

/// Name, Reihenfolge und Entfernen.
struct TitleListEditSheet: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  let target: TitleListEditTarget
  let store: PlaylistStore
  /// Neuer Name nach dem Speichern.
  var onSaved: ((String) -> Void)? = nil

  @State private var name: String
  @State private var rows: [TitleListEditTarget.Row]
  @State private var isSaving = false
  @State private var errorText: String?

  init(target: TitleListEditTarget, store: PlaylistStore, onSaved: ((String) -> Void)? = nil) {
    self.target = target
    self.store = store
    self.onSaved = onSaved
    _name = State(initialValue: target.name)
    _rows = State(initialValue: target.rows)
  }

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  private var hasChanges: Bool { trimmedName != target.name || rows != target.rows }

  var body: some View {
    let palette = model.appearancePalette
    NavigationStack {
      List {
        Section {
          TextField("Name", text: $name)
            .foregroundStyle(palette.textPrimary)
            .submitLabel(.done)
        } header: {
          Text("Name").foregroundStyle(palette.textSecondary)
        }
        .listRowBackground(palette.card)

        Section {
          ForEach(rows) { row in
            VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
              Text(row.title)
                .font(.body)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)
              Text(row.subtitle)
                .font(.footnote)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
          }
          .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
          .onDelete { rows.remove(atOffsets: $0) }
        } header: {
          Text("Titles").foregroundStyle(palette.textSecondary)
        } footer: {
          if rows.isEmpty, target.kind == .playlist {
            Text("A playlist without titles is deleted.").foregroundStyle(palette.textSecondary)
          }
        }
        .listRowBackground(palette.card)
      }
      .environment(\.editMode, .constant(.active))
      .abstandScrollScreenBackground()
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(
        target.kind == .playlist
          ? String(localized: "Edit playlist.sheet", defaultValue: "Edit playlist", comment: "Sheet title, keep it short: shares the bar with two buttons")
          : String(localized: "Edit collection.sheet", defaultValue: "Edit collection", comment: "Sheet title, keep it short: shares the bar with two buttons"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { save() }
            .disabled(isSaving || trimmedName.isEmpty || !hasChanges)
        }
      }
      .titleListErrorAlert($errorText)
    }
    .interactiveDismissDisabled(isSaving)
    .presentationDetents([.large])
  }

  private func save() {
    isSaving = true
    Task {
      do {
        try await store.applyEdit(target, name: trimmedName, rows: rows)
        onSaved?(trimmedName)
        dismiss()
      } catch {
        errorText = error.localizedDescription
        isSaving = false
      }
    }
  }
}

// MARK: - „Add to…“

/// Buch oder Folge in Playlists und (mit Schreibrecht) in Sammlungen legen.
struct AddToListSheet: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  let target: TitleListTarget
  @ObservedObject var store: PlaylistStore

  private enum NewList: String, Identifiable {
    case playlist, collection
    var id: String { rawValue }
  }

  @State private var collections: [ABSLibraryCollectionListItem] = []
  @State private var isLoadingCollections = false
  @State private var busyIds: Set<String> = []
  @State private var newList: NewList?
  @State private var newName = ""
  @State private var errorText: String?

  private var showsCollections: Bool { target.episodeId == nil && model.canUpdateLibrary }

  var body: some View {
    NavigationStack {
      MetadataSheetScrollScreen {
        Text(target.title)
          .font(.headline)
          .foregroundStyle(model.appearancePalette.textPrimary)
          .lineLimit(2)
        playlistsSection
        if showsCollections { collectionsSection }
      }
      .navigationTitle("Add to…")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
      .alert(
        newList == .collection ? "New collection" : "New playlist",
        isPresented: Binding(get: { newList != nil }, set: { if !$0 { newList = nil } }),
        presenting: newList
      ) { kind in
        TextField("Name", text: $newName)
        Button("Cancel", role: .cancel) {}
        Button("Create") { create(kind) }
      }
      .titleListErrorAlert($errorText)
    }
    .presentationDetents([.large])
    .task {
      async let lists: Void = store.load(libraryId: target.libraryId, force: true)
      if showsCollections { await loadCollections() }
      await lists
    }
  }

  private var playlistsSection: some View {
    let playlists = store.playlists(libraryId: target.libraryId)
    return MetadataSheetSection(title: String(localized: "Playlists")) {
      MetadataSheetCard {
        if playlists.isEmpty, store.loadingLibraryIds.contains(target.libraryId) {
          AbstandLoadingSpinner(controlSize: .regular, verticalPadding: AppTheme.Layout.tightSpacing)
        }
        ForEach(playlists) { playlist in
          let isMember = playlist.items.contains { $0.id == target.id }
          row(id: playlist.id, title: playlist.name, isMember: isMember) {
            try await store.setMembership(of: target, in: playlist, member: !isMember)
          }
          MetadataSheetCardDivider()
        }
        newRow(String(localized: "New playlist"), kind: .playlist)
      }
    }
  }

  private var collectionsSection: some View {
    MetadataSheetSection(title: String(localized: "Collections")) {
      MetadataSheetCard {
        if collections.isEmpty, isLoadingCollections {
          AbstandLoadingSpinner(controlSize: .regular, verticalPadding: AppTheme.Layout.tightSpacing)
        }
        ForEach(collections) { collection in
          let isMember = collection.books?.contains { $0.id == target.libraryItemId } == true
          row(id: collection.id, title: collection.name, isMember: isMember) {
            try await store.setCollectionMembership(
              of: target, collectionId: collection.id, member: !isMember)
            await loadCollections()
          }
          MetadataSheetCardDivider()
        }
        newRow(String(localized: "New collection"), kind: .collection)
      }
    }
  }

  private func row(
    id: String, title: String, isMember: Bool, action: @escaping () async throws -> Void
  ) -> some View {
    Button {
      busyIds.insert(id)
      Task {
        do { try await action() } catch { errorText = error.localizedDescription }
        busyIds.remove(id)
      }
    } label: {
      HStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        Text(title)
          .foregroundStyle(model.appearancePalette.textPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
        if busyIds.contains(id) {
          ProgressView()
        } else {
          Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(
              isMember ? model.appearanceAccentColor : model.appearancePalette.textSecondary)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!busyIds.isEmpty)
    .accessibilityAddTraits(isMember ? .isSelected : [])
  }

  private func newRow(_ title: String, kind: NewList) -> some View {
    Button {
      newName = ""
      newList = kind
    } label: {
      Label(title, systemImage: "plus")
        .foregroundStyle(model.appearanceAccentColor)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!busyIds.isEmpty)
  }

  private func create(_ kind: NewList) {
    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    busyIds.insert(kind.rawValue)
    Task {
      do {
        switch kind {
        case .playlist: try await store.createPlaylist(name: name, with: target)
        case .collection:
          try await store.createCollection(name: name, with: target)
          await loadCollections()
        }
      } catch {
        errorText = error.localizedDescription
      }
      busyIds.remove(kind.rawValue)
    }
  }

  private func loadCollections() async {
    guard let client = model.client, model.isNetworkReachable else { return }
    isLoadingCollections = true
    defer { isLoadingCollections = false }
    do {
      collections = try await client.libraryCollectionsAll(libraryId: target.libraryId).results
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    } catch {
      if !(error is CancellationError) { errorText = error.localizedDescription }
    }
  }
}
