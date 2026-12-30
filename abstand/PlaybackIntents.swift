import AppIntents
import Foundation

// Siri, Kurzbefehle und Aktionstaste. Alle Intents laufen im App-Prozess
// (`AudioPlaybackIntent`), auch wenn die App dafür erst im Hintergrund startet.

private enum PlaybackIntentError: Error, CustomLocalizedStringResourceConvertible {
  case nothingToPlay
  case nothingPlaying

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .nothingToPlay: return "There is nothing to continue. Start a title in abstand first."
    case .nothingPlaying: return "Nothing is playing in abstand."
    }
  }
}

@MainActor
private enum PlaybackIntentSupport {
  /// Nach einem Kaltstart stellt die App den letzten Titel erst wieder her — kurz darauf warten.
  static func activePlayer(waiting seconds: Double) async throws -> PlaybackController {
    let model = AppModel.shared
    let deadline = Date().addingTimeInterval(seconds)
    while model.player.activeBook == nil || model.isRestoringLaunchPlayback || model.isPreparingPlayback {
      guard Date() < deadline else { break }
      try await Task.sleep(for: .milliseconds(200))
    }
    guard model.player.activeBook != nil else { throw PlaybackIntentError.nothingToPlay }
    return model.player
  }

  static func loadedPlayer() throws -> PlaybackController {
    let player = AppModel.shared.player
    guard player.activeBook != nil else { throw PlaybackIntentError.nothingPlaying }
    return player
  }
}

struct ResumePlaybackIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Resume playback"
  static let description = IntentDescription("Continues the last audiobook or podcast episode.")

  @MainActor
  func perform() async throws -> some IntentResult {
    let player = try await PlaybackIntentSupport.activePlayer(waiting: 10)
    if !player.isPlaying { player.play() }
    return .result()
  }
}

struct PausePlaybackIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Pause playback"
  static let description = IntentDescription("Pauses the current title.")

  @MainActor
  func perform() async throws -> some IntentResult {
    try PlaybackIntentSupport.loadedPlayer().pause()
    return .result()
  }
}

struct SkipBackwardIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Skip backward"
  static let description = IntentDescription("Jumps back by the time set in Settings.")

  @MainActor
  func perform() async throws -> some IntentResult {
    let player = try PlaybackIntentSupport.loadedPlayer()
    player.skip(seconds: -Double(player.skipBackwardSeconds))
    return .result()
  }
}

struct SkipForwardIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Skip forward"
  static let description = IntentDescription("Jumps ahead by the time set in Settings.")

  @MainActor
  func perform() async throws -> some IntentResult {
    let player = try PlaybackIntentSupport.loadedPlayer()
    player.skip(seconds: Double(player.skipForwardSeconds))
    return .result()
  }
}

struct SetSleepTimerIntent: AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Set sleep timer"
  static let description = IntentDescription("Stops playback after some minutes. 0 turns the timer off.")

  @Parameter(title: "Minutes", default: 30, inclusiveRange: (0, 480))
  var minutes: Int

  static var parameterSummary: some ParameterSummary {
    Summary("Set the sleep timer to \(\.$minutes) minutes")
  }

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    _ = try PlaybackIntentSupport.loadedPlayer()
    AppModel.shared.applySleepTimer(minutes: minutes)
    return .result(
      dialog: minutes > 0 ? "The sleep timer is set to \(minutes) minutes." : "The sleep timer is off.")
  }
}

struct AbstandShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: ResumePlaybackIntent(),
      phrases: [
        "Resume \(.applicationName)", "Continue \(.applicationName)", "Play my book in \(.applicationName)",
      ],
      shortTitle: "Resume", systemImageName: "play.fill")
    AppShortcut(
      intent: PausePlaybackIntent(),
      phrases: ["Pause \(.applicationName)"],
      shortTitle: "Pause", systemImageName: "pause.fill")
    AppShortcut(
      intent: SetSleepTimerIntent(),
      phrases: ["Set a sleep timer in \(.applicationName)", "Start the \(.applicationName) sleep timer"],
      shortTitle: "Sleep timer", systemImageName: "moon.zzz")
    AppShortcut(
      intent: SkipBackwardIntent(),
      phrases: ["Skip back in \(.applicationName)"],
      shortTitle: "Skip backward", systemImageName: "gobackward")
    AppShortcut(
      intent: SkipForwardIntent(),
      phrases: ["Skip ahead in \(.applicationName)", "Skip forward in \(.applicationName)"],
      shortTitle: "Skip forward", systemImageName: "goforward")
  }
}
