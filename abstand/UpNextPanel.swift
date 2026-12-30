import SwiftUI

/// „Als Nächstes“ im Player und als Sheet: Warteschlange zum Umsortieren, darunter der Titel, der danach von selbst kommt.
struct UpNextPanel: View {
  @EnvironmentObject private var model: AppModel
  @ObservedObject var store: UpNextStore
  let player: PlaybackController
  /// Nach dem Antippen eines Titels, z. B. um das Sheet zu schließen.
  var onPlay: (() -> Void)?

  @State private var following: UpcomingTitle?

  private var followingRefreshKey: String {
    ([player.activeBook?.id ?? "", player.activePlaybackEpisodeId ?? ""] + store.items.map(\.id))
      .joined(separator: "|")
  }

  var body: some View {
    let palette = model.appearancePalette
    List {
      Section {
        if store.items.isEmpty {
          Text("Nothing in the queue. Use “Play next” or “Add to queue” on a title.")
            .font(.subheadline)
            .foregroundStyle(palette.textSecondary)
        }
        ForEach(store.items) { item in
          UpNextRow(title: item.title, subtitle: item.author) {
            store.remove(id: item.id)
          } onPlay: {
            play(item)
          }
        }
        .onMove { store.move(fromOffsets: $0, toOffset: $1) }
        .onDelete { offsets in
          for id in offsets.map({ store.items[$0].id }) { store.remove(id: id) }
        }
      } header: {
        HStack {
          Text("Queue")
          Spacer(minLength: 0)
          if !store.items.isEmpty {
            Button("Clear") { store.clear() }
              .buttonStyle(PlayerPanelChipButtonStyle(compact: true))
          }
        }
        .foregroundStyle(palette.textSecondary)
      }
      .upNextRowChrome()

      if let following {
        Section {
          UpNextRow(title: following.title, subtitle: following.subtitle, onRemove: nil) {
            onPlay?()
            Task { await model.startUpNext(following) }
          }
        } header: {
          Text("After that").foregroundStyle(palette.textSecondary)
        }
        .upNextRowChrome()
      }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .environment(\.defaultMinListRowHeight, AppTheme.Layout.minTapTarget)
    .task(id: followingRefreshKey) {
      let next = await model.titleAfterQueue()
      guard !Task.isCancelled else { return }
      following = next
    }
  }

  private func play(_ item: UpNextItem) {
    onPlay?()
    Task {
      guard let title = await model.resolveUpNextItem(item) else {
        model.errorMessage = String(localized: "This title can’t be played right now.")
        return
      }
      await model.startUpNext(title)
    }
  }
}

private struct UpNextRow: View {
  @EnvironmentObject private var model: AppModel
  let title: String
  let subtitle: String
  var onRemove: (() -> Void)?
  let onPlay: () -> Void

  var body: some View {
    let palette = model.appearancePalette
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      Button(action: onPlay) {
        VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
          Text(title)
            .font(.body)
            .foregroundStyle(palette.textPrimary)
            .lineLimit(2)
          if !subtitle.isEmpty {
            Text(subtitle)
              .font(.footnote)
              .foregroundStyle(palette.textSecondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Plays this title now")
      if let onRemove {
        Button(action: onRemove) {
          Image(systemName: "xmark")
            .foregroundStyle(palette.textSecondary)
            .frame(width: AppTheme.Layout.minTapTarget, height: AppTheme.Layout.minTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove from queue")
      }
    }
  }
}

extension View {
  fileprivate func upNextRowChrome() -> some View {
    listRowBackground(Color.clear)
      .listRowInsets(
        EdgeInsets(
          top: AppTheme.Layout.compactSpacing, leading: 0, bottom: AppTheme.Layout.compactSpacing,
          trailing: 0))
  }
}

/// „Als Nächstes spielen“ und „Zur Warteschlange“ für Aktionsmenüs und langes Drücken.
struct UpNextMenuItems: View {
  @EnvironmentObject private var model: AppModel
  let item: UpNextItem

  var body: some View {
    UpNextMenuButtons(store: model.upNext, item: item)
  }
}

private struct UpNextMenuButtons: View {
  @ObservedObject var store: UpNextStore
  let item: UpNextItem

  var body: some View {
    Button {
      store.playNext(item)
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    } label: {
      Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
    }
    if store.contains(item) {
      Button {
        store.remove(id: item.id)
      } label: {
        Label("Remove from queue", systemImage: "text.badge.minus")
      }
    } else {
      Button {
        store.append(item)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
      } label: {
        Label("Add to queue", systemImage: "text.line.last.and.arrowtriangle.forward")
      }
    }
  }
}

extension View {
  /// Langes Drücken auf eine Karte. Titel ohne Ton (E-Books) bekommen kein Menü.
  @ViewBuilder
  func upNextContextMenu(book: ABSBook) -> some View {
    if book.isPlayableAudiobook {
      contentShape(.contextMenuPreview, LibraryRowLayout.cardShape)
        .contextMenu { UpNextMenuItems(item: UpNextItem(book: book)) }
    } else {
      self
    }
  }

  func upNextContextMenu(episode: ABSPodcastEpisodeListItem) -> some View {
    contentShape(.contextMenuPreview, LibraryRowLayout.cardShape)
      .contextMenu { UpNextMenuItems(item: UpNextItem(episode: episode)) }
  }
}

/// Warteschlange als Sheet, erreichbar auch ohne laufenden Titel.
struct UpNextSheet: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      UpNextPanel(store: model.upNext, player: model.player, onPlay: { dismiss() })
        .padding(.horizontal, AppTheme.Layout.tabPaddingH)
        .abstandScrollScreenBackground()
        .navigationTitle("Up next")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(model.appearancePalette.background, for: .navigationBar)
        .toolbarColorScheme(model.resolvedInterfaceColorScheme, for: .navigationBar)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
          }
        }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .preferredColorScheme(model.resolvedInterfaceColorScheme)
    .tint(model.appearanceAccentColor)
  }
}
