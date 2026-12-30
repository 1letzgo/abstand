import SwiftUI

/// Ein Titel: hier oder auf dem iPhone abspielen, auf die Uhr laden, löschen.
struct WatchTitleView: View {
  let key: String
  let openPlayer: () -> Void

  @Environment(WatchModel.self) private var model
  @State private var confirmsRemoval = false

  var body: some View {
    let stored = model.library.title(key)
    let isOnWatch = stored?.isComplete == true
    let isReachable = model.phone.isReachable == true
    List {
      if let title = model.title(for: key) {
        header(title)
        if isOnWatch {
          action("Play on watch", "applewatch", isProminent: true) {
            Task {
              await model.player.play(key)
              if model.player.now?.title.key == key { openPlayer() }
            }
          }
          .disabled(model.player.isStarting)
        }
        if isReachable {
          action("Play on iPhone", "iphone", isProminent: !isOnWatch) {
            Task {
              await model.phone.send(.play(itemId: title.itemId, episodeId: title.episodeId))
              if model.phone.state?.nowPlaying?.title.key == key { openPlayer() }
            }
          }
        }
        if isOnWatch { removal } else { download(title, isReachable: isReachable) }
      }
    }
  }

  private func header(_ title: WatchTitle) -> some View {
    VStack(alignment: .leading, spacing: WatchLayout.textSpacing) {
      Text(title.title).font(.headline)
      if !title.author.isEmpty { Text(title.author).font(.footnote).foregroundStyle(.secondary) }
      if title.duration > 0 { Text(WatchTime.left(title)).font(.footnote).foregroundStyle(.secondary) }
    }
    .listRowBackground(Color.clear)
    .accessibilityElement(children: .combine)
  }

  @ViewBuilder
  private func download(_ title: WatchTitle, isReachable: Bool) -> some View {
    let status = model.copies.status(key)
    if let status {
      Text(description(status)).font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
    }
    switch status {
    case nil, .failed:
      if isReachable {
        action("Download to watch", "arrow.down.circle") { model.copies.start(title) }
      } else if status == nil {
        WatchHint(title: "iPhone not reachable")
      }
    default:
      action("Cancel download", "xmark.circle") { model.copies.cancel(key) }
    }
  }

  private func description(_ status: WatchCopies.Status) -> String {
    switch status {
    case .waiting: String(localized: "Waiting")
    case .loadingOnPhone: String(localized: "Loading on your iPhone first")
    case .copying(let percent): String(localized: "Copying: \(percent)%")
    case .failed(.notEnoughSpace): String(localized: "Not enough space on the watch")
    case .failed(.unavailable): String(localized: "Your iPhone can’t provide this title right now")
    case .failed(.interrupted): String(localized: "Connection interrupted. Try again.")
    }
  }

  /// Zweites Antippen statt Dialog.
  private var removal: some View {
    Button(role: .destructive) {
      if confirmsRemoval { model.removeFromWatch(key) } else { confirmsRemoval = true }
    } label: {
      Label(confirmsRemoval ? "Tap again to remove" : "Remove from watch", systemImage: "trash")
    }
    .task(id: confirmsRemoval) {
      guard confirmsRemoval else { return }
      try? await Task.sleep(for: .seconds(4))
      confirmsRemoval = false
    }
  }

  private func action(
    _ text: LocalizedStringKey, _ icon: String, isProminent: Bool = false, perform: @escaping () -> Void
  ) -> some View {
    Button(action: perform) { Label(text, systemImage: icon) }
      .listItemTint(isProminent ? .fixed(.accentColor) : nil)
  }
}
