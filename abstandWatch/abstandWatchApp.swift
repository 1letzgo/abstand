import SwiftUI
import WatchKit

@main
struct abstandWatchApp: App {
  @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate

  var body: some Scene {
    WindowGroup {
      WatchRootView()
        .environment(WatchModel.shared)
        .tint(.accentColor)
    }
  }
}

/// Hält alle Teile der Uhr-App zusammen und verteilt, was das iPhone schickt.
@MainActor
@Observable
final class WatchModel {
  static let shared = WatchModel()

  let library: WatchLibrary
  let phone: PhoneLink
  let copies: WatchCopies
  let player: WatchPlayer
  /// Kurzer Hinweis am unteren Rand.
  var notice: String?

  private init() {
    library = WatchLibrary(root: URL.applicationSupportDirectory.appending(path: "watch"))
    phone = PhoneLink(root: URL.cachesDirectory.appending(path: "phone"))
    copies = WatchCopies(library: library, phone: phone)
    player = WatchPlayer(library: library, phone: phone)
    phone.onUpdate = { [weak self] in self?.receive($0) }
    phone.onFile = { [weak self] in self?.copies.receive($0, at: $1) }
    phone.onReachable = { [weak self] in self?.sendReports() }
    player.onReport = { [weak self] in self?.sendReports() }
    phone.start()
  }

  /// Titel anderer Konten bleiben auf der Uhr, sind aber ausgeblendet.
  var titlesOnWatch: [StoredTitle] {
    let account = phone.state?.account
    return library.titles.filter { $0.isComplete && (account == nil || $0.account == account) }
      .sorted { $0.updatedAt > $1.updatedAt }
  }

  /// Fernbedienung gibt es nur, solange das iPhone antwortet.
  var remote: WatchNowPlaying? { phone.isReachable == true ? phone.state?.nowPlaying : nil }

  func title(for key: String) -> WatchTitle? {
    if let stored = library.title(key) { return stored.title }
    let known = (phone.state?.continueListening ?? []) + (phone.state?.downloads ?? [])
    return known.first { $0.key == key }
      ?? phone.state?.nowPlaying.map(\.title).flatMap { $0.key == key ? $0 : nil }
      ?? copies.wanted.first { $0.title.key == key }?.title
  }

  func removeFromWatch(_ key: String) {
    player.stop(key: key)
    copies.cancel(key)
    library.remove(key)
  }

  func sendReports() {
    let reports = library.reportsToSend(account: phone.state?.account)
    guard !reports.isEmpty else { return }
    phone.sendReports(reports) { [weak self] in self?.library.notSent() }
  }

  private func receive(_ update: PhoneUpdate) {
    switch update {
    case .state(let state):
      for title in state.continueListening + state.downloads {
        library.adoptPhonePosition(title, isPlayingHere: player.isPlaying(title.key))
      }
      if let now = state.nowPlaying, !now.isPlaying {
        library.adoptPhonePosition(now.title, isPlayingHere: player.isPlaying(now.title.key))
      }
      copies.phoneReported(state)
    case .contents(let contents): copies.receive(contents)
    case .copyFailed(let key, let failure): copies.fail(key, failure)
    case .reportsDone(let ids): if library.confirmReports(ids) { sendReports() }
    case .playFailed: notice = String(localized: "Your iPhone couldn’t start this title")
    case .cover: break
    }
  }
}

/// Weckt das System die App für Post vom iPhone, muss sie melden, wann alles angekommen ist.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
  func applicationDidFinishLaunching() {
    _ = WatchModel.shared
  }

  func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
    for task in backgroundTasks {
      if let task = task as? WKWatchConnectivityRefreshBackgroundTask {
        Task {
          await WatchModel.shared.phone.waitForPendingContent()
          task.setTaskCompletedWithSnapshot(false)
        }
      } else {
        task.setTaskCompletedWithSnapshot(false)
      }
    }
  }
}
