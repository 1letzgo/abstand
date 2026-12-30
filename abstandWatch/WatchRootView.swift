import SwiftUI

nonisolated enum WatchRoute: Hashable {
  case title(String)
  case player
}

/// Abstände und Größen der Uhr-App.
enum WatchLayout {
  static let rowSpacing: CGFloat = 8
  static let textSpacing: CGFloat = 1
  static let rowCover: CGFloat = 34
  static let coverCorner: CGFloat = 6
  static let ringWidth: CGFloat = 4
  static let smallControl: CGFloat = 40
  static let largeControl: CGFloat = 56
  static let volume: CGFloat = 24
  static let noticePadding: CGFloat = 10
  static let coverOpacity = 0.28
}

struct WatchRootView: View {
  private static let noticeSeconds = 4.0

  @Environment(WatchModel.self) private var model
  @Environment(\.scenePhase) private var scenePhase
  @State private var path: [WatchRoute] = []

  var body: some View {
    NavigationStack(path: $path) {
      WatchHomeView()
        .navigationDestination(for: WatchRoute.self) { route in
          switch route {
          case .title(let key): WatchTitleView(key: key) { path = [.player] }
          case .player: WatchPlayerView()
          }
        }
    }
    .overlay(alignment: .bottom) {
      if let notice = model.notice {
        Text(notice)
          .font(.footnote)
          .multilineTextAlignment(.center)
          .padding(WatchLayout.noticePadding)
          .background(.regularMaterial, in: .rect(cornerRadius: WatchLayout.noticePadding))
          .task(id: notice) {
            try? await Task.sleep(for: .seconds(Self.noticeSeconds))
            model.notice = nil
          }
      }
    }
    .task(id: scenePhase == .active) {
      if scenePhase == .active { await model.phone.stayInTouch() }
    }
  }
}

struct WatchHomeView: View {
  @Environment(WatchModel.self) private var model

  var body: some View {
    let state = model.phone.state
    let isOffline = model.phone.isReachable == false
    List {
      if isOffline {
        WatchHint(
          title: "iPhone not reachable", text: model.titlesOnWatch.isEmpty ? nil : "Titles on this watch still play.")
        onWatch
      }
      if let now = model.player.now ?? model.remote {
        Section("Now playing") {
          NavigationLink(value: WatchRoute.player) {
            WatchTitleRow(title: now.title, isPlaying: now.isPlaying)
          }
        }
      }
      if let state {
        if state.account == nil {
          WatchHint(title: "Open abstand on your iPhone and sign in.")
        } else if isEmpty(state) {
          WatchHint(title: "Nothing here yet. Start a title on your iPhone.")
        }
        // Ohne iPhone ließe sich hier nichts starten.
        if !isOffline { section("Continue listening", state.continueListening) }
      } else if !isOffline {
        WatchHint(title: "Connecting to your iPhone…")
      }
      if !isOffline {
        onWatch
        if let state { section("Downloaded on your iPhone", state.downloads) }
      }
    }
    .navigationTitle("abstand")
  }

  private var onWatch: some View { section("On this watch", model.titlesOnWatch.map(\.title)) }

  @ViewBuilder
  private func section(_ name: LocalizedStringKey, _ titles: [WatchTitle]) -> some View {
    if !titles.isEmpty {
      Section(name) {
        ForEach(titles) { title in
          NavigationLink(value: WatchRoute.title(title.key)) { WatchTitleRow(title: title) }
        }
      }
    }
  }

  private func isEmpty(_ state: PhoneState) -> Bool {
    state.nowPlaying == nil && state.continueListening.isEmpty && state.downloads.isEmpty
      && model.titlesOnWatch.isEmpty
  }
}

struct WatchTitleRow: View {
  let title: WatchTitle
  var isPlaying: Bool?

  var body: some View {
    HStack(spacing: WatchLayout.rowSpacing) {
      WatchCover(itemId: title.itemId)
        .frame(width: WatchLayout.rowCover, height: WatchLayout.rowCover)
        .clipShape(.rect(cornerRadius: WatchLayout.coverCorner))
      VStack(alignment: .leading, spacing: WatchLayout.textSpacing) {
        Text(title.title).font(.headline).lineLimit(2)
        Text(isPlaying == nil ? WatchTime.left(title) : title.author)
          .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
      }
      if let isPlaying {
        Spacer(minLength: 0)
        Image(systemName: isPlaying ? "waveform" : "pause.fill")
          .foregroundStyle(.tint)
          .accessibilityHidden(true)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

struct WatchCover: View {
  let itemId: String
  @Environment(WatchModel.self) private var model

  var body: some View {
    Group {
      if let image = model.phone.covers[itemId] {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Rectangle().fill(.quaternary)
      }
    }
    .accessibilityHidden(true)
    .task(id: "\(itemId)-\(model.phone.isReachable == true)") { await model.phone.loadCover(itemId) }
  }
}

struct WatchHint: View {
  let title: LocalizedStringKey
  var text: LocalizedStringKey?

  var body: some View {
    VStack(spacing: WatchLayout.rowSpacing) {
      Text(title)
      if let text { Text(text).foregroundStyle(.secondary) }
    }
    .font(.footnote)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
    .listRowBackground(Color.clear)
  }
}

enum WatchTime {
  /// „noch 1 Std. 20 Min.“, ungehört nur die Dauer.
  static func left(_ title: WatchTitle) -> String {
    guard title.duration > 0 else { return title.author }
    let minutes = max(1, Int((title.duration - title.position) / 60))
    let time =
      minutes >= 60
      ? String(localized: "\(minutes / 60) h \(minutes % 60) min") : String(localized: "\(minutes) min")
    return title.position > 0 ? String(localized: "\(time) left") : time
  }
}
