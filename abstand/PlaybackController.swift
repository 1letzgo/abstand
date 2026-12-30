import AVFoundation
import Combine
import CoreImage
import Foundation
import MediaPlayer
import os
import SwiftUI
import UIKit

enum ABSPlaybackError: LocalizedError {
  case noTracks
  var errorDescription: String? {
    switch self {
    case .noTracks: return String(localized: "No audio tracks found for this audiobook.")
    }
  }
}

/// Skip-Intervalle — außerhalb von `@MainActor PlaybackController` referenzierbar (z. B. Snapshots).
enum ABSPlaybackSkipDefaults {
  static let intervalOptions: [Int] = [5, 10, 15, 30, 45, 60]
  static let backwardSeconds = 15
  static let forwardSeconds = 30
}

/// Harte Deadline für optionale Server-Requests vor lokaler Wiedergabe.
/// Anders als `withTaskGroup` wartet das nicht auf den hängenden Request (z. B. Token-Refresh bei
/// schlechtem Empfang, der Cancellation ignoriert) — nach Ablauf geht es sofort mit `nil` weiter.
enum AbstandDeadline {
  private final class Gate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
      self.continuation = continuation
    }

    func resume(_ value: T?) {
      lock.lock()
      let c = continuation
      continuation = nil
      lock.unlock()
      c?.resume(returning: value)
    }
  }

  static func value<T: Sendable>(
    within seconds: Double,
    _ operation: @escaping @Sendable () async -> T?
  ) async -> T? {
    var work: Task<Void, Never>?
    let result: T? = await withCheckedContinuation { continuation in
      let gate = Gate<T>(continuation)
      work = Task {
        gate.resume(await operation())
      }
      Task {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        gate.resume(nil)
      }
    }
    work?.cancel()
    return result
  }
}

/// Aktive Sleep-Timer-Konfiguration (für Popover-Anzeige).
enum SleepTimerMode: Equatable {
  case off
  case minutes(Int)
  case chapters(Int)
}

/// `AVPlayer`/`NotificationCenter`-Callbacks sind `@Sendable`; Zustandsänderungen laufen über Main-Queue + `MainActor.assumeIsolated`.
@MainActor
final class PlaybackController: NSObject, ObservableObject {
  /// Mitlesen (SpeechAnalyzer / on-device).
  let liveTranscription = PlayerLiveTranscriptionController()

  @Published private(set) var activeBook: ABSBook?
  /// Gesetzte Podcast-Folge (`play/.../episodeId`); bei Hörbüchern `nil`.
  @Published private(set) var activePlaybackEpisodeId: String?
  /// Lokale Show-Vorgabe für die Spracherkennung; hat Vorrang vor den Item-Metadaten.
  private(set) var transcriptionLanguageOverride: String?
  @Published private(set) var isPlaying = false {
    didSet {
      guard oldValue != isPlaying else { return }
      // Feld-Diagnose (z. B. „pausiert im Hintergrund“): jeder Wechsel mit Auslöser im Debug-Export.
      DebugLogCollector.shared.log("isPlaying -> \(isPlaying)\(DebugLogCollector.callerHint())")
      // Für „Rewind after pause“: Beginn der Pause; Weiterhören oder ein eigener Sprung löscht ihn.
      pausedAt = isPlaying ? nil : Date()
      resumeCheckSince = pausedAt
    }
  }
  /// Laufende Position — absichtlich **nicht** `@Published`, damit SwiftUI nicht ~3×/s invalidiert
  /// (`tabViewBottomAccessory`, Listen). Vollplayer nutzt `TimelineView`; Sync/Now Playing lesen hier.
  private(set) var globalPosition: Double = 0
  @Published private(set) var totalDuration: Double = 0
  @Published private(set) var isBuffering = false

  /// Floating-Bar Play/Pause: AVPlayerItem wirklich bereit (nicht nur `playBook` returned).
  var isPlaybackControlsReady: Bool {
    guard activeBook != nil else { return true }
    if isCasting { return !isBuffering }
    guard let player, let item = player.currentItem else { return false }
    guard item.status == .readyToPlay else { return false }
    if isBuffering { return false }
    if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { return false }
    return true
  }

  @Published var sleepEndDate: Date?
  @Published var sleepTimerMode: SleepTimerMode = .off
  /// Leere Mini-Player-Leiste („Nothing playing“) ohne aktives Medium.
  @Published private(set) var showMiniPlayerPlaceholder = false
  /// Hintergrundfarbe der Mini-Player-Karte, abgeleitet vom Cover (sonst `AppTheme.card`).
  @Published private(set) var miniPlayerBarFillColor: Color = AppTheme.card
  /// Kapitel 1…n (nach `start` sortiert); leer wenn der Server keine Kapitel liefert.
  private var sortedChapters: [ABSChapter] = []
  @Published private(set) var chapterCount: Int = 0
  /// 1-basierter Index des aktuellen Kapitels, `0` wenn keine Kapitel.
  @Published private(set) var currentChapterOrdinal: Int = 0
  @Published private(set) var currentChapterTitle: String = ""

  /// Gespeicherte Abspielgeschwindigkeit (Tempo-Panel im Player); wiederhergestellt bei App-Start.
  @Published private(set) var playbackRate: Float = 1.0

  /// Feste Stufen für CarPlay (zyklisches Durchschalten).
  static let playbackRatePresets: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
  /// Frei wählbar über die Tempo-Skala im Player.
  nonisolated static let playbackRateRange: ClosedRange<Float> = 0.5...3.0
  nonisolated static let playbackRateStep: Float = 0.05
  private static func snappedPlaybackRate(_ rate: Float) -> Float {
    // Über ganze Schritte gerechnet, damit 1,5 exakt 1,5 bleibt und nicht 1,5000001 wird.
    let stepsPerUnit = (1 / playbackRateStep).rounded()
    let snapped = (rate * stepsPerUnit).rounded() / stepsPerUnit
    return min(max(snapped, playbackRateRange.lowerBound), playbackRateRange.upperBound)
  }
  private static let playbackRateDefaultsKey = "abstand_playback_rate"

  /// EQ-Preset für die Wiedergabe (Voice Focus etc.) — über `MTAudioProcessingTap` auf `AVPlayerItem`.
  @Published private(set) var eqPreset: AudioEQPreset = AudioEQPreset.loadSaved()
  private static let eqPresetDefaultsKey = "abstand_eq_preset"
  /// Bänder von `.custom`; bleiben beim Wechsel auf eine Vorlage erhalten.
  @Published private(set) var eqCustomGains: [Double] = AudioEQBands.loadSaved()
  private var activeEQFilters: [AudioEQBiquadFilter] {
    eqPreset == .custom ? AudioEQBands.filters(gains: eqCustomGains) : eqPreset.filters
  }
  /// Tap + Context müssen für die Lebensdauer des Player-Items gehalten werden.
  private var eqTap: MTAudioProcessingTap?
  private var eqTapContext: AudioEQTapContext?
  /// Player-Item, an dem der EQ-Tap hängt — für sauberes Abriss beim Trackwechsel
  /// (`currentItem` zeigt dann schon das neue Item; Tap muss am alten Item abgehängt werden).
  private weak var eqTapPlayerItem: AVPlayerItem?

  /// Skip-Intervalle für Zurück/Vor (Player, Mini-Player, Sperrbildschirm).
  /// Nur Werte mit SF-Symbolen (`gobackward.N` / `goforward.N`).
  static let skipIntervalOptions = ABSPlaybackSkipDefaults.intervalOptions
  static let defaultSkipBackwardSeconds = ABSPlaybackSkipDefaults.backwardSeconds
  static let defaultSkipForwardSeconds = ABSPlaybackSkipDefaults.forwardSeconds
  private static let skipBackwardDefaultsKey = "abstand_skip_backward_seconds"
  private static let skipForwardDefaultsKey = "abstand_skip_forward_seconds"

  @Published var skipBackwardSeconds: Int = defaultSkipBackwardSeconds {
    didSet {
      let clamped = Self.clampedSkipSeconds(
        skipBackwardSeconds, fallback: Self.defaultSkipBackwardSeconds)
      if clamped != skipBackwardSeconds {
        skipBackwardSeconds = clamped
        return
      }
      guard clamped != oldValue else { return }
      UserDefaults.standard.set(clamped, forKey: Self.skipBackwardDefaultsKey)
      updateRemoteSkipIntervals()
    }
  }

  @Published var skipForwardSeconds: Int = defaultSkipForwardSeconds {
    didSet {
      let clamped = Self.clampedSkipSeconds(
        skipForwardSeconds, fallback: Self.defaultSkipForwardSeconds)
      if clamped != skipForwardSeconds {
        skipForwardSeconds = clamped
        return
      }
      guard clamped != oldValue else { return }
      UserDefaults.standard.set(clamped, forKey: Self.skipForwardDefaultsKey)
      updateRemoteSkipIntervals()
    }
  }

  /// Nach einer Pause ein Stück zurückspringen (Settings → Playback).
  @Published var rewindAfterPause: Bool = PlaybackController.loadRewindAfterPause() {
    didSet {
      guard rewindAfterPause != oldValue else { return }
      UserDefaults.standard.set(rewindAfterPause, forKey: Self.rewindAfterPauseDefaultsKey)
    }
  }
  private static let rewindAfterPauseDefaultsKey = "abstand_rewind_after_pause_v1"
  /// Beginn der laufenden Pause; `nil` nach Kaltstart, beim Weiterhören und nach einem eigenen Sprung.
  private var pausedAt: Date?
  /// Seit wann der Titel stillsteht. Anders als `pausedAt` auch nach dem Laden ohne Wiedergabe und nach einem
  /// Sprung in der Pause: ab hier zählt ein Stand vom Server als neuer.
  private var resumeCheckSince: Date?
  /// Zuletzt von hier gemeldete Stelle, um den eigenen Stand auf dem Server wiederzuerkennen.
  private var lastSentPosition: Double?
  /// Stelle, an der der geladene Titel tatsächlich begonnen hat.
  private(set) var startPosition: Double = 0
  /// Erst wenn die Startstelle feststeht, darf eine Position gesendet werden, sonst ginge beim Laden 0 raus.
  private var hasStartPosition = false
  /// Item, das noch an die Startstelle springt: Seine Zeit steht bis dahin auf 0.
  private weak var itemAwaitingStartSeek: AVPlayerItem?

  private static func loadRewindAfterPause() -> Bool {
    UserDefaults.standard.object(forKey: rewindAfterPauseDefaultsKey) as? Bool ?? true
  }

  /// Sekunden, die nach einer Pause dieser Länge zurückgesprungen wird (gleiche Stufen wie Android).
  nonisolated static func rewindSeconds(afterPause pause: TimeInterval) -> Double {
    switch pause {
    case 3600...: return 30
    case 600...: return 20
    case 60...: return 10
    case 10...: return 3
    default: return 0
    }
  }

  /// Zielposition nach der Pause — nie vor den Kapitelanfang. `nil`: nichts zu tun.
  nonisolated static func rewindTarget(
    position: Double, pause: TimeInterval, chapterStart: Double?
  ) -> Double? {
    let seconds = rewindSeconds(afterPause: pause)
    guard seconds > 0, position.isFinite, position > 0 else { return nil }
    let target = max(position - seconds, chapterStart ?? 0, 0)
    // Direkt am Kapitelanfang lohnt sich kein Sprung.
    return position - target >= 0.5 ? target : nil
  }

  /// Leise Stellen anheben, laute begrenzen (Settings → Playback).
  @Published var evenOutVolume: Bool = UserDefaults.standard.bool(forKey: "abstand_even_out_volume_v1") {
    didSet {
      guard evenOutVolume != oldValue else { return }
      UserDefaults.standard.set(evenOutVolume, forKey: "abstand_even_out_volume_v1")
      eqTapContext?.setLeveling(evenOutVolume)
    }
  }

  private struct SubtitleSet {
    let storageId: String
    let byTrackIndex: [Int: SubtitleSource]
  }
  /// Untertitel-Dateien des laufenden Titels, je Server-Track-Index.
  @Published private var subtitles: SubtitleSet?
  private var subtitlesTask: Task<Void, Never>?

  private var player: AVPlayer?
  /// Einziger Zugriffspunkt auf `AVAudioSession` — siehe `AudioSessionController`.
  private let audioSession = AudioSessionController.shared
  private var timeObserver: Any?
  /// AVPlayer, bei dem `timeObserver` registriert ist. `removeTimeObserver` ist nur beim
  /// **selben** Player erlaubt — sonst wirft AVFoundation eine ObjC-Exception (Absturz).
  /// Bei Wiedergabewechseln existiert kurzzeitig ein neuer Player, während der alte Observer
  /// noch gehalten wird; ohne diese Zuordnung wird er am falschen Player abgemeldet.
  private weak var timeObserverPlayer: AVPlayer?
  /// Read-Along: häufigere Position-Updates für flüssigeres Teleprompter-Scrollen.
  private var readAlongHighFrequencyTicks = false
  /// Read-Along-Modus möchte hohe Tick-Rate …
  private var readAlongModeWantsHighFrequencyTicks = false
  /// … tatsächlich genutzt wird sie nur, solange der Vollbild-Player sichtbar ist.
  private var isNowPlayingUIVisible = false
  private var endObserver: NSObjectProtocol?
  private var statusObserver: NSKeyValueObservation?
  /// `timeControlStatus`: System/andere App kann pausieren ohne unsere `pause()` — UI angleichen.
  private var playbackEngineStateObserver: NSKeyValueObservation?
  /// Serialisiert Resume nach Pause/Fremd-App — verhindert parallele Session-Neuaufbauten.
  private var playResumeTask: Task<Void, Never>?

  private var playSessionId: String?
  private var apiClient: ABSAPIClient?

  /// `true`, solange ein Audiobookshelf-Stream mit Session-Sync aktiv ist.
  var isRemotePlaySessionActive: Bool { playSessionId != nil }

  /// Wenn gerade **dieselbe** Remote-Session läuft, dieselbe `sessionId` für parallele Downloads nutzen — vermeidet ein zweites `POST …/play`, das die Wiedergabe beenden würde.
  func playSessionIdForReuseWhenDownloadingSameItem(libraryItemId: String, episodeId: String?) -> String? {
    guard let sid = playSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
      return nil
    }
    guard let b = activeBook, b.id == libraryItemId else { return nil }
    let playingEp = activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let wantEp = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if playingEp != wantEp { return nil }
    return sid
  }

  /// Tracks der aktiven Remote-Session — für parallele Downloads ohne zweites `POST …/play` (Absorb-Muster).
  func audioTracksForActiveSessionReuse() -> [ABSAudioTrack] {
    guard isRemotePlaySessionActive, !tracks.isEmpty else { return [] }
    return tracks
  }

  private var tracks: [ABSAudioTrack] = []
  private var trackStarts: [Double] = []
  private var currentTrackIndex: Int = 0
  private var pendingListenSeconds: Double = 0
  /// Zählt `playBook`-Aufrufe hoch — ein älterer Aufruf, der nach einem `await` feststellt, dass ein
  /// neuerer läuft (z. B. Launch-Restore vs. Nutzer-Tap), verwirft seine Ergebnisse statt den Player zu überschreiben.
  private var loadGeneration = 0
  /// Zwischen Track-Index-Wechsel und neuem `AVPlayerItem`: Position nicht aus dem alten Item ableiten.
  private var isSwitchingTrack = false
  /// Ziel eines noch laufenden Seeks (global). Solange gesetzt, gilt es als Position — `currentTime()`
  /// meldet bis zum Abschluss die alte Zeit (bzw. 0 bei frisch ersetztem/ausgefallenem Item). Sonst
  /// rechnen schnelle Sprünge (CarPlay, 3× +30 s) von einer falschen Basis und landen bei 0.
  private var pendingSeekTarget: Double? {
    didSet {
      pendingSeekSince = pendingSeekTarget == nil ? nil : Date()
      pendingSeekInterrupted = false
    }
  }
  private var pendingSeekSince: Date?
  /// Der jüngste Seek kam mit `finished == false` zurück, ohne dass ein neuerer Seek läuft (Item
  /// ausgefallen, System-Unterbrechung): Es ist kein Seek mehr unterwegs — das Ziel nur noch kurz halten,
  /// sonst laufen Position und Teleprompter bis zur Frist am Player vorbei.
  private var pendingSeekInterrupted = false
  /// Spätestens danach gilt der Player wieder als Quelle (Seek-Abschluss kam nie, z. B. Item ausgefallen).
  private static let pendingSeekTimeoutSeconds: TimeInterval = 5
  /// Frist nach abgebrochenem Seek (s. `pendingSeekInterrupted`).
  private static let interruptedSeekTimeoutSeconds: TimeInterval = 1.5
  /// Zählt Seeks hoch — nur der Abschluss des jüngsten Seeks darf `pendingSeekTarget` lösen.
  private var seekGeneration = 0
  /// Zählt Track-Ladevorgänge hoch — ein älteres `loadCurrentTrack` ersetzt das Item nicht mehr,
  /// wenn inzwischen ein neueres gestartet wurde (schnelle Sprünge über Track-Grenzen).
  private var trackLoadGeneration = 0
  /// Chromecast: verbunden übernimmt das Gerät den Ton, der eigene Player bleibt pausiert daneben.
  let cast = CastOutput()
  @Published private(set) var isCasting = false
  /// Spuren, die das Gerät gerade kennt: Adresse → Index in `tracks`.
  private var castTrackIndexes: [String: Int] = [:]
  private var castLoadGeneration = 0
  private var isCastLoading = false
  /// Bis hierhin ist Hörzeit auf dem Gerät schon gezählt.
  private var castListenPosition: Double = 0
  private var castTickTask: Task<Void, Never>?
  /// Dateitypen aus der Server-Session (`audio/mp4` …) je Track-Index.
  private var sessionContentTypes: [Int: String] = [:]
  /// Meldung für den Nutzer (Chromecast kann den Titel nicht laden).
  var onCastError: ((String) -> Void)?
  private var lastListenTick: Date = .init()
  /// Seit dem letzten `lastListenTick` wartet der Player auf Daten: läuft laut Anzeige, zu hören ist nichts.
  private var isListenClockStalled = false
  private var syncTask: Task<Void, Never>?

  private var localRoot: URL?
  /// `true`, wenn die Wiedergabe aus einem lokalen Download-Ordner läuft (kein Auto-Download nötig).
  var isPlaybackFromOfflineDownload: Bool { localRoot != nil }
  /// Wie `playBook`: alle Tracks lokal — sonst Stream trotz Download-Ordner.
  var isUsingLocalTrackFiles: Bool {
    guard let root = localRoot, let book = activeBook else { return false }
    return cachedLocalTracksPresent(root: root, book: book)
  }

  /// `allTracksPresent` mit Cache je Download-Ordner + Titel.
  private func cachedLocalTracksPresent(
    root: URL, book: ABSBook, manifest: ABSDownloadManifest? = nil
  ) -> Bool {
    if let cache = localTracksPresentCache, cache.rootPath == root.path, cache.bookId == book.id {
      return cache.present
    }
    let present = Self.allTracksPresent(
      root: root, book: book, manifest: manifest ?? ABSDownloadManifest.load(from: root))
    localTracksPresentCache = (root.path, book.id, present)
    return present
  }

  /// Es ist gerade wirklich etwas zu hören (nicht nur gewollt).
  var isAudiblyPlaying: Bool { isPlaying && (isCasting || player?.timeControlStatus == .playing) }

  /// Read-along nur bei vollständig heruntergeladenem Titel mit lokalen Audio-Dateien.
  var isReadAlongDownloadReady: Bool { isUsingLocalTrackFiles }

  /// Nach Laden: sofort abspielen oder nur positionieren (App-Start).
  private var shouldAutoPlayAfterLoad = true
  /// Zählt `pause()` hoch — ein Track-Laden, das vor der Pause mit `play: true` begann, startet die
  /// Wiedergabe nach seinem Seek-Abschluss nicht mehr (sonst überstimmt es die Pause des Nutzers
  /// bzw. des Kapitel-Sleep-Timers an einer Track-Grenze).
  private var playIntentGeneration = 0
  /// Läuft gerade eine Session-Recovery? Parallele `flushSync`-Fehler starten keine zweite.
  private var sessionRecoveryTask: Task<Void, Never>?
  private var sessionRecoveryToken = 0
  /// Nach Ende des Unterdrückungsfensters einmal echten Engine-Zustand übernehmen.
  private var enginePauseRecheckTask: Task<Void, Never>?
  /// Ergebnis von `allTracksPresent` für den aktiven Download-Ordner — vermeidet Manifest-Decode und
  /// Datei-Stats pro Render (`isReadAlongDownloadReady`). Ungültig bei Titelwechsel/Download-Änderung.
  private var localTracksPresentCache: (rootPath: String, bookId: String, present: Bool)?
  /// Zuletzt an `MPNowPlayingInfoCenter` gemeldeter Stand — der Tick schreibt nur bei Abweichung.
  private var nowPlayingPushedElapsed: Double = 0
  private var nowPlayingPushedAt: Date = .distantPast
  private var nowPlayingPushedRate: Double = -1

  /// Neues Medium fertig geladen (Tracks stehen) — z. B. für die Transkript-Vorproduktion.
  var onActiveMediaPrepared: (() -> Void)?
  /// Wird bei jedem periodischen Player-Tick aufgerufen (z. B. Smart-Download).
  var onPlaybackTick: (() -> Void)?
  /// Sleep-Timer von selbst abgelaufen, direkt vor der Pause.
  var onSleepTimerExpired: ((SleepTimerMode) -> Void)?
  /// Sleep-Timer außerhalb der App-Oberfläche ausgeschaltet (Live Activity).
  var onSleepTimerTurnedOff: (() -> Void)?
  /// Letzter Track eines Hörbuchs zu Ende (keine Podcast-Folge).
  var onAudiobookPlaybackCompleted: (() -> Void)?
  /// Letzter Track einer Podcast-Folge zu Ende.
  var onPodcastEpisodePlaybackCompleted: (() -> Void)?
  /// Feuert einmal am Ende jedes `seek(global:)` (Vollbild-Player, Sperrbildschirm, CarPlay) — kein
  /// `@Published`, damit Beobachter nur bei Sprüngen und nie pro Tick neu rechnen (Mini-Player-Restzeit).
  let seekDidOccur = PassthroughSubject<Void, Never>()

  /// Stand eines lokalen Syncs ohne Play-Session — Titel und Werte explizit, damit der Empfänger
  /// nicht vom Player-Zustand abhängt (beim Abriss ist `activeBook` danach schon `nil`).
  struct LocalPlaybackSyncSnapshot: Sendable {
    let libraryItemId: String
    let episodeId: String?
    let timeListened: Int
    let position: Double
    let duration: Double
  }

  /// Lokale Download-Wiedergabe ohne aktive Play-Session: PATCH / Offline-Hörzeit (vgl. Absorb).
  /// `@MainActor`: läuft beim Abriss synchron (`Task.immediate`) bis zum ersten echten `await`.
  var onLocalPlaybackWithoutSessionSync: (@MainActor (LocalPlaybackSyncSnapshot) async -> Void)?

  /// Account, dem die Hörzeit des laufenden Titels gehört; beim Laden festgehalten.
  var listeningScope: (@MainActor () -> String)?
  private var activeListeningScope = ""
  /// Hörzeit, die eine Play-Session nicht an den Server bringen konnte.
  var onUndeliveredListening: (@MainActor (LocalPlaybackSyncSnapshot, _ scope: String) -> Void)?
  var onServerRequestFailed: (@MainActor () -> Void)?
  /// Der Stream ist abgerissen und kam auch nach mehreren Versuchen nicht zurück.
  var onStreamLost: (@MainActor () -> Void)?
  private var streamRetryTask: Task<Void, Never>?
  private var lastStreamRetryAt: Date?
  private var streamRetryCount = 0
  var serverAnswers: (@MainActor () async -> Bool)?
  var resolveStartPosition:
    (@MainActor (_ itemId: String, _ episodeId: String?, _ local: Double, _ session: Double) async -> Double)?
  var newerServerPosition:
    (
      @MainActor (
        _ itemId: String, _ episodeId: String?, _ position: Double, _ since: Date, _ lastSent: Double?
      ) async -> Double?
    )?

  /// Wie Absorb `_playFromLocal`: Session starten wenn online (nicht im Offline-Home-Modus).
  private var attemptServerPlaySessionForLocal = true

  private var nowPlayingArtwork: MPMediaItemArtwork?
  private var coverLoadTask: Task<Void, Never>?
  /// Für Cover-Verlauf im Vollplayer (nur Dark); bei Appearance-Wechsel neu anwenden.
  private var lastCoverImageForBarTint: UIImage?
  /// Nur in `deinit` (nicht isoliert) und im Beobachter-Setup verwendet.
  nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
  nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
  nonisolated(unsafe) private var mediaServicesResetObserver: NSObjectProtocol?
  private var cancellables = Set<AnyCancellable>()
  private var sleepWakeTask: Task<Void, Never>?
  /// Verbleibende Laufzeit; bei Pause eingefroren, `sleepEndDate` nur während Wiedergabe.
  private var sleepTimerRemaining: TimeInterval?
  private var sleepTimerPaused = false
  /// Entprellter Abgleich der Sleep-Timer-Live-Activity.
  private var sleepTimerActivitySyncTask: Task<Void, Never>?
  private static let sleepTimerActivitySyncDelayNanoseconds: UInt64 = 250_000_000
  /// > 0, solange `playBook` den Timer über einen Player-Neuaufbau rettet (kein Activity-Ende dazwischen).
  private var sleepTimerActivityHoldCount = 0
  /// Für `.shouldResume` nach Telefonanruf / Unterbrechung.
  private var wasPlayingBeforeInterruption = false
  /// Nach Media-Services-Reset: Player-Item ist unbrauchbar, Track einmal neu laden.
  private var prefersTrackReloadAfterInterruption = false
  /// Zeitpunkt des letzten Unterbrechungsendes bzw. Routenwechsels — manche Autos schicken danach einen
  /// Positionsbefehl auf 0 (CarPlay nach Navi-Ansage); der darf das Hörbuch nicht an den Anfang setzen.
  private var lastAudioDisruptionAt: Date?
  private static let spuriousRemoteSeekWindowSeconds: TimeInterval = 8
  /// Bewusstes Resume/Reload: kurzzeitiges Engine-`.paused` (Seek/Item-Replace) nicht als Pause werten.
  /// Sonst stoppt die Wiedergabe ~1–2 s nach Session-/Track-Neustart wieder.
  private var suppressEnginePauseSyncUntil: Date?
  /// Hält die App beim Track-Wechsel im Hintergrund wach: zwischen Ende des alten und Start des neuen
  /// Tracks läuft kein Audio — iOS darf die App dann suspendieren (im Energiesparmodus schneller),
  /// der Seek-/Play-Abschluss des neuen Tracks liefe nie, die Wiedergabe bliebe stehen.
  private var trackSwitchBackgroundTask: UIBackgroundTaskIdentifier = .invalid
  /// Längste Wartezeit auf den Wiedergabestart nach dem Track-Wechsel (Streaming puffert erst).
  private static let trackSwitchPlaybackWaitSeconds: TimeInterval = 15

  /// Intelligenter Sleep-Timer: letzte Konfiguration + Zeitstempel bei natürlichem Ablauf.
  /// Wenn die Wiedergabe innerhalb von `sleepTimerGraceSeconds` nach Ablauf neu startet,
  /// wird der Timer mit derselben Dauer (nur `.minutes`) automatisch wiederhergestellt.
  private static let sleepTimerGraceSeconds: TimeInterval = 60
  /// Sleep-Timer blendet vor dem Stopp aus, statt abrupt abzuschneiden (weckt sonst auf).
  private static let sleepTimerFadeSeconds: TimeInterval = 15
  private var lastExpiredSleepMode: SleepTimerMode?
  private var lastExpiredSleepSeconds: TimeInterval?
  private var lastExpiredSleepDate: Date?
  /// Ziel-Kapitelindex (0-basiert) für den Kapitel-Sleep-Timer; `nil` = nicht aktiv.
  /// Wanduhr-unabhängig: in `tick()` geprüft, sobald das Ziel-Kapitel erreicht wird.
  private var sleepTimerChapterTarget: Int?

  override init() {
    let sp = AppLog.launchSignposter.beginInterval("playbackControllerInit")
    defer { AppLog.launchSignposter.endInterval("playbackControllerInit", sp) }
    super.init()
    bindCast()
    playbackRate = Self.loadSavedPlaybackRate()
    skipBackwardSeconds = Self.loadSkipBackwardSeconds()
    skipForwardSeconds = Self.loadSkipForwardSeconds()
    // AVAudioSession erst bei Wiedergabe aktivieren — nicht beim Kaltstart (vgl. avkit-Skill).
    configureRemoteCommands()
    interruptionObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let self else { return }
      let info = notification.userInfo
      let typeRaw = (info?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
      let optionRaw = (info?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
      MainActor.assumeIsolated {
        self.handleAudioSessionInterruption(typeRaw: typeRaw, optionRaw: optionRaw)
      }
    }
    routeChangeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] n in
      guard let self else { return }
      let raw = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
      MainActor.assumeIsolated {
        guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        self.lastAudioDisruptionAt = Date()
        if reason == .oldDeviceUnavailable {
          self.streamRetryTask?.cancel()
          self.syncPlayingStateFromPlayerIfNeeded()
        }
      }
    }
    mediaServicesResetObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.mediaServicesWereResetNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      MainActor.assumeIsolated {
        self.handleMediaServicesWereReset()
      }
    }
    liveTranscription.objectWillChange
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)

    Task { @MainActor in
      await liveTranscription.refreshReadAlongAvailability()
    }

    // Download fertig/gelöscht: „alle Tracks lokal“ neu prüfen.
    NotificationCenter.default.publisher(for: .abstandDownloadFolderDidChange)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.localTracksPresentCache = nil
      }
      .store(in: &cancellables)

    $sleepEndDate
      .sink { [weak self] end in
        guard let self else { return }
        if end == nil {
          // Kapitel-Timer nutzt bewusst kein `sleepEndDate` — nicht als „aus" werten.
          if !self.sleepTimerPaused, self.sleepTimerChapterTarget == nil {
            self.sleepTimerMode = .off
            self.sleepTimerRemaining = nil
          }
        } else {
          self.rescheduleSleepWake(for: end)
        }
      }
      .store(in: &cancellables)

    // Live Activity des Sleep-Timers: jede Änderung an Timer, Wiedergabe, Titel oder Kapitel stößt
    // einen (entprellten) Abgleich an. Der erste Lauf räumt verwaiste Activities vom letzten Start weg.
    Publishers.MergeMany(
      $sleepEndDate.map { _ in () }.eraseToAnyPublisher(),
      $sleepTimerMode.map { _ in () }.eraseToAnyPublisher(),
      $isPlaying.map { _ in () }.eraseToAnyPublisher(),
      $activeBook.map { _ in () }.eraseToAnyPublisher(),
      $currentChapterOrdinal.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
    )
    .sink { [weak self] in self?.scheduleSleepTimerActivitySync() }
    .store(in: &cancellables)
    SleepTimerActivityActionHub.handler = { [weak self] action in
      self?.handleSleepTimerActivityAction(action)
    }
  }

  // MARK: - Sleep-Timer Live Activity

  /// Entprellt: Pause/Resume-Flattern (Seek, Track-Wechsel) und mehrere Zuweisungen in einer
  /// Runloop-Runde ergeben genau ein Update mit dem Endzustand.
  private func scheduleSleepTimerActivitySync() {
    sleepTimerActivitySyncTask?.cancel()
    sleepTimerActivitySyncTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: Self.sleepTimerActivitySyncDelayNanoseconds)
      guard !Task.isCancelled, let self else { return }
      // `playBook` baut den Player neu auf und setzt den Timer danach wieder — Activity stehen lassen.
      guard self.sleepTimerActivityHoldCount == 0 else { return }
      SleepTimerLiveActivityController.shared.apply(self.sleepTimerActivityState())
    }
  }

  /// Zustand für die Live Activity; `nil` = kein Timer (Activity beenden).
  private func sleepTimerActivityState() -> SleepTimerActivityAttributes.ContentState? {
    guard sleepTimerMode != .off, let book = activeBook else { return nil }
    let author = book.displayAuthors.trimmingCharacters(in: .whitespacesAndNewlines)
    var state = SleepTimerActivityAttributes.ContentState(
      title: book.displayTitle,
      author: author.isEmpty ? nil : author,
      endDate: nil,
      pausedRemaining: nil,
      totalSeconds: 0,
      chaptersRemaining: nil,
      isPlaying: isPlaying
    )
    if let target = sleepTimerChapterTarget {
      // Positionsbasiert: kein Countdown, nur die Zahl der Kapitel bis zum Stopp.
      let current = currentChapterIndex() ?? target
      state.chaptersRemaining = max(1, target - current + 1)
      return state
    }
    var configured: TimeInterval = 0
    if case .minutes(let minutes) = sleepTimerMode { configured = TimeInterval(minutes * 60) }
    if let end = sleepEndDate, !sleepTimerPaused {
      state.endDate = end
      state.totalSeconds = max(configured, end.timeIntervalSinceNow)
      return state
    }
    if let remaining = sleepTimerRemaining, remaining > 0 {
      state.pausedRemaining = remaining
      state.totalSeconds = max(configured, remaining)
      return state
    }
    return nil
  }

  /// Buttons der Live Activity (`LiveActivityIntent`, läuft im App-Prozess). Ändert nur den Timer —
  /// Wiedergabe und Audio-Session bleiben unberührt.
  private func handleSleepTimerActivityAction(_ action: SleepTimerActivityAction) {
    switch action {
    case .cancel:
      clearSleepTimer()
      sleepTimerMode = .off
      onSleepTimerTurnedOff?()
    case .extend:
      // Nur der Zeit-Timer lässt sich verlängern; der Kapitel-Timer hat keinen Button dafür.
      guard sleepTimerMode != .off, sleepTimerChapterTarget == nil,
        let remaining = sleepTimerDisplaySeconds, remaining > 0
      else { break }
      applySleepTimerRemaining(remaining + TimeInterval(SleepTimerActivityConstants.extendMinutes * 60))
    }
    applySleepTimerFadeVolume()
    scheduleSleepTimerActivitySync()
  }

  /// Countdown für UI — bei Pause konstant, bei Wiedergabe läuft die Uhr weiter.
  /// Kapitel-Timer: Echtzeit bis zum Ende des Ziel-Kapitels (Medienzeit ÷ Tempo).
  var sleepTimerDisplaySeconds: TimeInterval? {
    guard sleepTimerMode != .off else { return nil }
    if let target = sleepTimerChapterTarget, target < sortedChapters.count {
      let mediaRemaining = chapterEndTime(at: target) - playbackGlobalPosition()
      return max(0, mediaRemaining / Double(max(0.1, playbackRate)))
    }
    if sleepTimerPaused {
      return sleepTimerRemaining
    }
    if let end = sleepEndDate {
      return max(0, end.timeIntervalSinceNow)
    }
    if let remaining = sleepTimerRemaining, remaining > 0 {
      return remaining
    }
    return nil
  }

  var isSleepTimerActive: Bool {
    guard sleepTimerMode != .off else { return false }
    if sleepTimerChapterTarget != nil { return true }
    return (sleepTimerDisplaySeconds ?? 0) > 0
  }

  deinit {
    sleepWakeTask?.cancel()
    playResumeTask?.cancel()
    syncTask?.cancel()
    coverLoadTask?.cancel()
    if let interruptionObserver {
      NotificationCenter.default.removeObserver(interruptionObserver)
    }
    if let routeChangeObserver {
      NotificationCenter.default.removeObserver(routeChangeObserver)
    }
    if let mediaServicesResetObserver {
      NotificationCenter.default.removeObserver(mediaServicesResetObserver)
    }
  }

  /// Sleep-Timer komplett aus (manuell „Aus”, Ablauf, Track-Ende).
  func clearSleepTimer() {
    sleepWakeTask?.cancel()
    sleepWakeTask = nil
    sleepTimerRemaining = nil
    sleepTimerPaused = false
    sleepEndDate = nil
    sleepTimerChapterTarget = nil
    // Manuelles „Aus” oder Track-Ende → kein intelligenter Restart mehr.
    lastExpiredSleepMode = nil
    lastExpiredSleepSeconds = nil
    lastExpiredSleepDate = nil
    scheduleSleepTimerActivitySync()
  }

  func applySleepTimerRemaining(_ seconds: TimeInterval) {
    sleepTimerRemaining = max(0, seconds)
    // Minuten-Modus aktiv: Kapitel-Target verwerfen (beide Modi schließen sich gegenseitig aus).
    sleepTimerChapterTarget = nil
    // Konfiguration für intelligenten Restart merken (nur `.minutes` — Kapitel-Dauer wäre nach
    // Restart semantisch falsch). Bei aktivem Timer altes Grace-Fenster verwerfen.
    if seconds > 0, case .minutes(let m) = sleepTimerMode, m > 0 {
      lastExpiredSleepMode = .minutes(m)
      lastExpiredSleepSeconds = TimeInterval(m * 60)
    }
    lastExpiredSleepDate = nil
    if isPlaying {
      sleepTimerPaused = false
      scheduleSleepTimerWakeIfNeeded()
    } else {
      // Erst als pausiert markieren: der `$sleepEndDate`-Sink wertet `nil` sonst als „Timer aus“
      // und verwirft die gerade gewählte Zeit. Start mit dem nächsten Play (`resumeSleepTimerIfNeeded`).
      sleepTimerPaused = true
      sleepWakeTask?.cancel()
      sleepWakeTask = nil
      sleepEndDate = nil
    }
    scheduleSleepTimerActivitySync()
  }

  /// Kapitel-Sleep-Timer setzen: feuert, sobald die Wiedergabe das Ende des Ziel-Kapitels
  /// erreicht. Wanduhr-unabhängig — wird in `tick()` geprüft, nicht über `sleepEndDate`.
  func applySleepTimerChapterTarget(_ targetIndex: Int) {
    sleepTimerChapterTarget = targetIndex
    sleepTimerRemaining = nil
    sleepTimerPaused = false
    sleepEndDate = nil
    sleepWakeTask?.cancel()
    sleepWakeTask = nil
    lastExpiredSleepDate = nil
    scheduleSleepTimerActivitySync()
  }

  /// Laufender Timer zum Retten über einen Player-Neuaufbau (`playBook` → `tearDownPlayer` löscht ihn).
  struct SleepTimerSnapshot {
    let mode: SleepTimerMode
    let remaining: TimeInterval?
    let chapterTarget: Int?
  }

  /// `nil`, wenn kein Timer aktiv ist.
  func sleepTimerSnapshot() -> SleepTimerSnapshot? {
    guard isSleepTimerActive else { return nil }
    return SleepTimerSnapshot(
      mode: sleepTimerMode,
      remaining: sleepTimerChapterTarget == nil ? sleepTimerDisplaySeconds : nil,
      chapterTarget: sleepTimerChapterTarget
    )
  }

  /// Nach `playBook` wieder anwenden — Modus plus Restlaufzeit bzw. Kapitel-Ziel.
  func restoreSleepTimer(_ snapshot: SleepTimerSnapshot) {
    sleepTimerMode = snapshot.mode
    if let target = snapshot.chapterTarget {
      applySleepTimerChapterTarget(target)
    } else if let remaining = snapshot.remaining, remaining > 0 {
      applySleepTimerRemaining(remaining)
    } else {
      clearSleepTimer()
    }
    applySleepTimerFadeVolume()
  }

  private func scheduleSleepTimerWakeIfNeeded() {
    guard let remaining = sleepTimerRemaining, remaining > 0, !sleepTimerPaused, isPlaying else {
      // Restlaufzeit vorhanden, aber keine Wiedergabe: eingefroren halten statt verwerfen.
      if (sleepTimerRemaining ?? 0) > 0, !isPlaying { sleepTimerPaused = true }
      sleepWakeTask?.cancel()
      sleepWakeTask = nil
      sleepEndDate = nil
      return
    }
    sleepEndDate = Date().addingTimeInterval(remaining)
  }

  private func pauseSleepTimer() {
    guard sleepTimerMode != .off else { return }
    guard sleepEndDate != nil || (sleepTimerRemaining ?? 0) > 0 else { return }
    if let end = sleepEndDate {
      sleepTimerRemaining = max(0, end.timeIntervalSinceNow)
    }
    sleepTimerPaused = true
    sleepWakeTask?.cancel()
    sleepWakeTask = nil
    sleepEndDate = nil
  }

  private func resumeSleepTimerIfNeeded() {
    guard sleepTimerMode != .off, let remaining = sleepTimerRemaining, remaining > 0 else { return }
    // Laufender Timer: nie neu ansetzen — `sleepTimerRemaining` stammt aus der letzten Pause und ist
    // veraltet; ein Reschedule (Track-Wechsel, Kickstart) schöbe das Ende sonst immer wieder hinaus.
    if sleepEndDate != nil, !sleepTimerPaused { return }
    // Ohne Wiedergabe pausiert lassen — `scheduleSleepTimerWakeIfNeeded` würde sonst `sleepEndDate = nil`
    // bei `paused == false` setzen, und der `$sleepEndDate`-Sink schaltet den Timer ab.
    guard isPlaying else { return }
    sleepTimerPaused = false
    scheduleSleepTimerWakeIfNeeded()
  }

  /// Wanduhr-basiert: funktioniert auch bei pausiertem Player (nicht nur über `AVPlayer`-Ticks).
  private func rescheduleSleepWake(for end: Date?) {
    sleepWakeTask?.cancel()
    sleepWakeTask = nil
    guard let end else { return }
    let delay = end.timeIntervalSinceNow
    if delay <= 0 {
      markSleepTimerExpired()
      pause()
      return
    }
    let expectedEnd = end
    sleepWakeTask = Task { @MainActor [weak self] in
      do {
        let ns = UInt64(max(1, delay * 1_000_000_000))
        try await Task.sleep(nanoseconds: ns)
      } catch {
        return
      }
      guard let self else { return }
      guard !Task.isCancelled else { return }
      guard self.sleepEndDate == expectedEnd else { return }
      self.markSleepTimerExpired()
      self.pause()
    }
  }

  /// Natürlicher Ablauf: Timer-Daten zurücksetzen, aber Grace-Fenster (60 s) für intelligenten
  /// Restart öffnen — im Gegensatz zu `clearSleepTimer()`, das auch die Grace-Daten löscht.
  private func markSleepTimerExpired() {
    let mode = sleepTimerMode
    let seconds = sleepTimerRemaining
    sleepWakeTask?.cancel()
    sleepWakeTask = nil
    sleepTimerRemaining = nil
    sleepTimerPaused = false
    sleepEndDate = nil
    sleepTimerChapterTarget = nil
    sleepTimerMode = .off
    // Nur `.minutes`-Modus für intelligenten Restart; Konfiguration wurde beim Setzen gemerkt.
    if case .minutes = mode, seconds ?? 0 > 0 {
      lastExpiredSleepDate = Date()
    } else {
      lastExpiredSleepMode = nil
      lastExpiredSleepSeconds = nil
      lastExpiredSleepDate = nil
    }
    onSleepTimerExpired?(mode)
  }

  /// Intelligenter Restart: bei Wiedergabe-Start innerhalb des Grace-Fensters (60 s) nach
  /// natürlichem Ablauf den Sleep-Timer mit derselben Dauer (`.minutes`) automatisch neu starten.
  private func restoreSleepTimerIfWithinGraceIfNeeded() {
    guard let expired = lastExpiredSleepDate,
      Date().timeIntervalSince(expired) <= Self.sleepTimerGraceSeconds,
      case .minutes(let m) = lastExpiredSleepMode ?? .off,
      let seconds = lastExpiredSleepSeconds, seconds > 0, m > 0
    else { return }
    sleepTimerMode = .minutes(m)
    applySleepTimerRemaining(seconds)
    lastExpiredSleepDate = nil
  }

  /// Seek/Item-Replace und Session-Restart melden kurz `.paused` — das ist kein User-Pause.
  private func beginSuppressingEnginePauseSync(for seconds: TimeInterval = 2.5) {
    let until = Date().addingTimeInterval(seconds)
    if let current = suppressEnginePauseSyncUntil {
      suppressEnginePauseSyncUntil = max(current, until)
    } else {
      suppressEnginePauseSyncUntil = until
    }
    scheduleEnginePauseRecheck()
  }

  /// Ein im Fenster verworfenes echtes `.paused` meldet der KVO nicht noch einmal — nach Fensterende
  /// den Engine-Zustand einmal übernehmen, sonst bleibt `isPlaying` stehen und Wanduhrzeit zählt als Hörzeit.
  private func scheduleEnginePauseRecheck() {
    enginePauseRecheckTask?.cancel()
    guard let until = suppressEnginePauseSyncUntil else { return }
    let delay = max(0, until.timeIntervalSinceNow) + 0.1
    enginePauseRecheckTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      guard !Task.isCancelled, let self else { return }
      guard let current = self.suppressEnginePauseSyncUntil, current <= Date() else { return }
      // Track lädt noch: `replacePlayerItem` öffnet gleich ein neues Fenster und prüft danach selbst.
      guard !self.isSwitchingTrack else { return }
      self.suppressEnginePauseSyncUntil = nil
      self.syncPlayingStateFromPlayerIfNeeded()
    }
  }

  /// Display aus / App in den Hintergrund. An der Audio-Session wird hier **nichts** verändert:
  /// mit `.playback` und dem `audio`-Background-Mode hält iOS die laufende Wiedergabe von selbst,
  /// während ein `setCategory`/`setActive` in diesem Moment den Ton abreißen lassen kann.
  /// Nur der Teleprompter wird beendet, weil er ohne Display keinen Zweck hat.
  func handleEnterBackground() {
    disableTeleprompterIfNeeded()
  }

  /// Interruption-Handling nach Apple-Vorgabe: bei `.began` hält das System das Audio bereits an,
  /// wir übernehmen nur den Zustand. Fortgesetzt wird ausschließlich bei `.shouldResume`.
  private func handleAudioSessionInterruption(typeRaw: UInt, optionRaw: UInt) {
    guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
    switch type {
    case .began:
      streamRetryTask?.cancel()
      // Der Ton kommt vom Chromecast: Ein Anruf am iPhone hält ihn nicht an.
      guard !isCasting else { return }
      wasPlayingBeforeInterruption = isPlaying || wasPlayingBeforeInterruption
      DebugLogCollector.shared.log(
        "audioSession interruption began wasPlaying=\(wasPlayingBeforeInterruption)"
      )
      guard isPlaying else { return }
      // Nach Navi-Ansage/Telefonat ist das Item samt EQ-Tap oft „stumm“ (Zeit läuft, kein Ton) —
      // beim Fortsetzen den Track einmal an der letzten guten Position neu binden.
      prefersTrackReloadAfterInterruption = true
      // Kein zusätzliches `player.pause()` — das System hat den Ton schon gestoppt.
      accumulateListenTime()
      isPlaying = false
      pauseSleepTimer()
      updateNowPlaying()
      Task { await flushSync(force: true) }
    case .ended:
      let opts = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
      let shouldResume = opts.contains(.shouldResume)
      let resumePlayback = wasPlayingBeforeInterruption && shouldResume
      wasPlayingBeforeInterruption = false
      lastAudioDisruptionAt = Date()
      DebugLogCollector.shared.log(
        "audioSession interruption ended shouldResume=\(shouldResume) resume=\(resumePlayback)"
      )
      guard resumePlayback else {
        syncPlayingStateFromPlayerIfNeeded()
        return
      }
      // `play()` aktiviert die Session mit Wiederholungen — direkt nach dem Anruf liegt sie
      // noch beim Telefondienst — und holt bei Bedarf Play-Session/Stream-URL neu.
      play()
    @unknown default:
      break
    }
  }

  /// Media-Services-Reset (selten, u. a. nach Telefonat): laut Apple-Doku sind Session-Konfiguration
  /// und alle Audio-Objekte danach ungültig — Session neu aufbauen und Player-Item neu binden.
  private func handleMediaServicesWereReset() {
    let resume = isPlaying && !isCasting
    DebugLogCollector.shared.log("audioSession mediaServicesWereReset resume=\(resume)")
    audioSession.rebuildAfterMediaServicesReset()
    guard activeBook != nil, player != nil else {
      syncPlayingStateFromPlayerIfNeeded()
      return
    }
    // Offset noch vom alten Player lesen, bevor er ersetzt wird.
    let offset = resumeOffsetInCurrentTrack()
    let playIntent = playIntentGeneration
    // Laut Apple sind nach dem Reset alle AV-Objekte ungültig: neuen `AVPlayer` anlegen. Observer,
    // Zeit-Observer und EQ-Tap installiert `replacePlayerItem` am neuen Player/Item neu.
    replacePlayerAfterMediaServicesReset()
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.loadCurrentTrack(
        play: resume, localOffset: offset, pauseOnFailure: false, playIntent: playIntent)
      // Track ist neu gebunden — `performPlayResume` soll ihn nicht ein zweites Mal laden.
      self.prefersTrackReloadAfterInterruption = false
      guard self.player?.currentItem != nil else {
        self.reconcilePlayingStateWithEngine()
        return
      }
      if resume, playIntent == self.playIntentGeneration {
        self.play()
      } else {
        self.syncPlayingStateFromPlayerIfNeeded()
      }
    }
  }

  /// Alten Player samt Observern abbauen und einen leeren neuen Player einsetzen (Media-Services-Reset).
  private func replacePlayerAfterMediaServicesReset() {
    removeTimeObserverIfNeeded()
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    statusObserver?.invalidate()
    statusObserver = nil
    playbackEngineStateObserver?.invalidate()
    playbackEngineStateObserver = nil
    teardownEQTap()
    player?.pause()
    let fresh = AVPlayer()
    applyBackgroundPlaybackPolicy(fresh)
    player = fresh
  }

  /// Abgleich nach App-Rückkehr oder wenn das OS den Player stilllegt (ohne unser `pause()`).
  func refreshPlaybackStateFromEngine() {
    reconcilePlayingStateWithEngine()
  }

  /// Vordergrund nach langer Pause: UI-Zustand angleichen — ohne Auto-Play und ohne
  /// Session-Eingriff (die Session bleibt aktiv, solange die Wiedergabe läuft).
  func handleReturnToForeground() {
    cast.handleForeground()
    refreshPlaybackStateFromEngine()
    reconcileSleepTimerAfterBackground()
  }

  /// Sleep-Timer nach Hintergrund-Phase angleichen: AVPlayer läuft im Hintergrund weiter,
  /// aber `Task.sleep` / periodische Observer sind unzuverlässig. Der Timer kann im Hintergrund
  /// pausiert worden sein (kurzzeitiger `timeControlStatus`-Wechsel) oder sogar abgelaufen sein,
  /// ohne dass `pause()` feuern konnte.
  private func reconcileSleepTimerAfterBackground() {
    guard sleepTimerMode != .off else { return }
    // Kapitel-Timer ist positionsbasiert und braucht keine Wanduhr-Reconcile.
    guard sleepTimerChapterTarget == nil else { return }
    // Timer pausiert im Hintergrund → Restlaufzeit prüfen.
    if sleepTimerPaused, let remaining = sleepTimerRemaining {
      if remaining <= 0 {
        // Im Hintergrund abgelaufen — Wiedergabe stoppen.
        markSleepTimerExpired()
        pause()
      } else if isPlaying {
        // Noch Restlaufzeit und Wiedergabe läuft — Countdown fortsetzen. Pausiert (z. B. nach
        // Kopfhörer-Trennen) bleibt er eingefroren; sonst hielt der Sink den Timer für „aus“.
        resumeSleepTimerIfNeeded()
      }
      return
    }
    // Timer nicht pausiert, aber evtl. im Hintergrund abgelaufen (Observer/Tick nicht gefeuert).
    if let end = sleepEndDate, Date() >= end {
      markSleepTimerExpired()
      pause()
    }
  }

  /// UI/`isPlaying` an echten `AVPlayer`-Zustand — auch wenn `currentItem` fehlt oder Engine pausiert wurde.
  private func reconcilePlayingStateWithEngine() {
    guard !isCasting else { return }
    guard let p = player else {
      if isPlaying {
        isPlaying = false
        updateNowPlaying()
      }
      return
    }
    guard p.currentItem != nil else {
      if isPlaying {
        isPlaying = false
        updateNowPlaying()
      }
      return
    }
    syncPlayingStateFromPlayerIfNeeded()
  }

  /// Echter Abspielzustand (Unterbrechungen, andere Audio-App, Kopfhörer ziehen).
  private static func engineIndicatesPlaying(_ player: AVPlayer) -> Bool {
    switch player.timeControlStatus {
    case .playing, .waitingToPlayAtSpecifiedRate:
      return true
    case .paused:
      return false
    @unknown default:
      return player.rate > 0.001
    }
  }

  private func syncPlayingStateFromPlayerIfNeeded() {
    guard !isCasting else { return }
    guard let p = player, p.currentItem != nil else { return }
    let enginePlaying = Self.engineIndicatesPlaying(p)
    guard isPlaying != enginePlaying else { return }
    DebugLogCollector.shared.log(
      "engine sync isPlaying=\(isPlaying) -> \(enginePlaying) status=\(p.timeControlStatus.rawValue) wait=\(p.reasonForWaitingToPlay?.rawValue ?? "-") item=\(p.currentItem?.status.rawValue ?? -1) rate=\(p.rate) suppressed=\(suppressEnginePauseSyncUntil.map { $0 > Date() } ?? false) bg=\(UIApplication.shared.applicationState == .background)"
    )
    if enginePlaying {
      isPlaying = true
      lastListenTick = Date()
      // Engine-Recovery (z. B. nach Bluetooth-Wechsel / Interruption): der `timeControlStatus`-
      // Observer setzt isPlaying=true, ohne dass `play()` durchläuft. Sleep-Timer hier
      // symmetrisch zum `pauseSleepTimer()` im else-Zweig wiederherstellen, sonst bleibt der
      // Countdown eingefroren und der Timer feuert nie.
      resumeSleepTimerIfNeeded()
    } else {
      // Item-Replace / Seek / Session-Restart: Engine ist kurz pausiert, Absicht bleibt Play.
      if let until = suppressEnginePauseSyncUntil {
        if Date() < until { return }
        suppressEnginePauseSyncUntil = nil
      }
      accumulateListenTime()
      isPlaying = false
      pauseSleepTimer()
      Task { await flushSync(force: true) }
      if p.currentItem?.status == .failed, !isUsingLocalTrackFiles { retryLostStream() }
    }
    updateNowPlaying()
  }

  /// Verbindung zum Server mitten im Hören verloren: an derselben Stelle weiterspielen, sobald er wieder
  /// antwortet. Pause, Titelwechsel, Anruf oder abgezogene Kopfhörer beenden die Versuche.
  private func retryLostStream() {
    if let last = lastStreamRetryAt, Date().timeIntervalSince(last) > 120 { streamRetryCount = 0 }
    let generation = loadGeneration
    let playIntent = playIntentGeneration
    streamRetryTask?.cancel()
    streamRetryTask = Task { @MainActor [weak self] in
      var background = UIBackgroundTaskIdentifier.invalid
      background = UIApplication.shared.beginBackgroundTask(withName: "stream-retry") {
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
      }
      defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
      for delay in [2.0, 5, 10, 20] {
        try? await Task.sleep(for: .seconds(delay))
        guard let self, self.streamRetryCount < 4 else { break }
        guard self.mayRetryStream(generation, playIntent) else { return }
        guard await self.serverAnswers?() ?? false else { continue }
        guard self.mayRetryStream(generation, playIntent) else { return }
        self.streamRetryCount += 1
        self.lastStreamRetryAt = Date()
        DebugLogCollector.shared.log("stream lost: resume attempt \(self.streamRetryCount)")
        self.play()
        return
      }
      guard let self, self.mayRetryStream(generation, playIntent) else { return }
      self.onStreamLost?()
    }
  }

  private func mayRetryStream(_ generation: Int, _ playIntent: Int) -> Bool {
    !Task.isCancelled && generation == loadGeneration && playIntent == playIntentGeneration && !isPlaying
      && !isCasting && activeBook != nil
  }

  private func applyBackgroundPlaybackPolicy(_ player: AVPlayer?) {
    guard let player else { return }
    player.allowsExternalPlayback = true
    // Systemdefault beibehalten: bei leerem Puffer wartet der Player statt zu stallen — im
    // Hintergrund beendet ein Stall sonst die Wiedergabe. Der schnelle Start kommt aus
    // `playImmediately(atRate:)`, das diese Einstellung für den Startmoment ohnehin übergeht.
    player.automaticallyWaitsToMinimizeStalling = true
    if #available(iOS 15.0, macOS 12.0, *) {
      player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }
  }

  private func updateRemoteSkipIntervals() {
    let center = MPRemoteCommandCenter.shared()
    center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBackwardSeconds)]
    center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForwardSeconds)]
  }

  static func gobackwardSystemImage(seconds: Int) -> String {
    guard skipIntervalOptions.contains(seconds) else { return "gobackward.\(defaultSkipBackwardSeconds)" }
    return "gobackward.\(seconds)"
  }

  static func goforwardSystemImage(seconds: Int) -> String {
    guard skipIntervalOptions.contains(seconds) else { return "goforward.\(defaultSkipForwardSeconds)" }
    return "goforward.\(seconds)"
  }

  static func skipAccessibilityLabel(backward: Bool, seconds: Int) -> String {
    backward ? String(localized: "Back \(seconds) seconds") : String(localized: "Forward \(seconds) seconds")
  }

  private static func clampedSkipSeconds(_ value: Int, fallback: Int) -> Int {
    skipIntervalOptions.contains(value) ? value : fallback
  }

  private static func loadSkipBackwardSeconds() -> Int {
    let d = UserDefaults.standard
    guard d.object(forKey: skipBackwardDefaultsKey) != nil else { return defaultSkipBackwardSeconds }
    return clampedSkipSeconds(d.integer(forKey: skipBackwardDefaultsKey), fallback: defaultSkipBackwardSeconds)
  }

  private static func loadSkipForwardSeconds() -> Int {
    let d = UserDefaults.standard
    guard d.object(forKey: skipForwardDefaultsKey) != nil else { return defaultSkipForwardSeconds }
    return clampedSkipSeconds(d.integer(forKey: skipForwardDefaultsKey), fallback: defaultSkipForwardSeconds)
  }

  private func configureRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated { self.play() }
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated { self.pause() }
      return .success
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated { self.togglePlayPause() }
      return .success
    }
    center.skipBackwardCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated {
        self.skip(seconds: -Double(self.skipBackwardSeconds))
      }
      return .success
    }
    center.skipForwardCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated {
        self.skip(seconds: Double(self.skipForwardSeconds))
      }
      return .success
    }
    updateRemoteSkipIntervals()
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      let t = e.positionTime
      guard let self else { return .commandFailed }
      MainActor.assumeIsolated {
        // Fahrzeug-Artefakt: Sprung auf 0 kurz nach Navi-Ansage/Routenwechsel ignorieren.
        if self.isSpuriousRemoteSeekToStart(t) {
          DebugLogCollector.shared.log(
            "remote changePlaybackPosition to \(String(format: "%.1f", t)) ignored (after audio disruption, pos=\(Int(self.globalPosition)))"
          )
          return
        }
        self.seek(global: t)
      }
      return .success
    }
  }

  func setMiniPlayerPlaceholder(_ show: Bool) {
    showMiniPlayerPlaceholder = show
  }

  /// Nach einem Theme-Wechsel die palette-abhängige Cover-Tönung aktualisieren.
  func refreshMiniPlayerBarFillForAppearance() {
    applyMiniPlayerBarFillFromStoredCover()
  }

  /// Teleprompter bei Hintergrund / Display aus beenden (Audio läuft weiter).
  func disableTeleprompterIfNeeded() {
    guard liveTranscription.isTeleprompterModeActive else { return }
    Task { @MainActor in
      await liveTranscription.disable()
    }
  }

  func tearDownPlayer() {
    // Laufende `playBook`-Aufrufe (z. B. langsamer Session-Start) nach Schließen/Logout nicht mehr anwenden.
    loadGeneration &+= 1
    DebugLogCollector.shared.log("tearDownPlayer START activeBook=\(activeBook?.id ?? "nil") episodeId=\(activePlaybackEpisodeId ?? "nil") isPlaying=\(isPlaying)")
    playResumeTask?.cancel()
    playResumeTask = nil
    streamRetryTask?.cancel()
    streamRetryTask = nil
    // Eine Recovery des alten Titels läuft generation-geschützt aus; der neue Titel startet bei Bedarf eine eigene.
    sessionRecoveryTask = nil
    liveTranscription.playbackDidStop()
    clearSleepTimer()
    showMiniPlayerPlaceholder = false
    miniPlayerBarFillColor = AppTheme.card
    lastCoverImageForBarTint = nil
    coverLoadTask?.cancel()
    coverLoadTask = nil
    nowPlayingArtwork = nil
    syncTask?.cancel()
    syncTask = nil
    enginePauseRecheckTask?.cancel()
    enginePauseRecheckTask = nil
    // Hörzeit seit dem letzten Tick einrechnen, bevor sie unten gesendet bzw. verworfen wird.
    accumulateListenTime()
    resetCastMedia()
    if playSessionId == nil, localRoot != nil, activeBook != nil, onLocalPlaybackWithoutSessionSync != nil {
      // Lokale Wiedergabe ohne Session: Rest-Hörzeit + Position über den lokalen Pfad sichern.
      // `Task.immediate` läuft synchron bis zum ersten echten `await` — der Callback liest Titel und
      // Position also noch, bevor der Abriss unten sie löscht.
      Task.immediate { @MainActor [weak self] in
        await self?.flushSync(force: true)
      }
    }
    let undelivered = undeliveredSnapshot(seconds: Int(pendingListenSeconds.rounded(.down)))
    let scope = activeListeningScope
    if playSessionId == nil, localRoot == nil, let undelivered {
      onUndeliveredListening?(undelivered, scope)
    }
    if let sid = playSessionId, let client = apiClient {
      // Noch nicht synchronisierte Hörzeit + Position vor dem Schließen senden — sonst gehen beim
      // Buch-/Account-Wechsel bis zu einem Sync-Intervall Hörstatistik und Fortschritt verloren.
      let keep = onUndeliveredListening
      Task {
        if let undelivered {
          do {
            try await client.syncPlaySession(
              sessionId: sid, timeListened: undelivered.timeListened, currentTime: undelivered.position)
          } catch {
            keep?(undelivered, scope)
          }
        }
        try? await client.closePlaySession(sessionId: sid)
      }
    }
    playSessionId = nil
    apiClient = nil
    removeTimeObserverIfNeeded()
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    statusObserver?.invalidate()
    statusObserver = nil
    playbackEngineStateObserver?.invalidate()
    playbackEngineStateObserver = nil
    player?.pause()
    player = nil
    teardownEQTap()
    tracks = []
    trackStarts = []
    isSwitchingTrack = false
    pendingSeekTarget = nil
    sortedChapters = []
    chapterCount = 0
    currentChapterOrdinal = 0
    currentChapterTitle = ""
    currentTrackIndex = 0
    pendingListenSeconds = 0
    isPlaying = false
    pausedAt = nil
    resumeCheckSince = nil
    lastSentPosition = nil
    hasStartPosition = false
    itemAwaitingStartSeek = nil
    globalPosition = 0
    totalDuration = 0
    isBuffering = false
    activeBook = nil
    activePlaybackEpisodeId = nil
    transcriptionLanguageOverride = nil
    localRoot = nil
    localTracksPresentCache = nil
    nowPlayingPushedRate = -1
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }

  private func undeliveredSnapshot(seconds: Int) -> LocalPlaybackSyncSnapshot? {
    guard seconds > 0, hasStartPosition, let book = activeBook else { return nil }
    return LocalPlaybackSyncSnapshot(
      libraryItemId: book.id, episodeId: activePlaybackEpisodeId, timeListened: seconds,
      position: globalPosition, duration: totalDuration)
  }

  func playBook(
    client: ABSAPIClient,
    book: ABSBook,
    resumeAt resumeHint: Double,
    localDownloadRoot: URL?,
    episodeId: String? = nil,
    transcriptionLanguageOverride: String? = nil,
    autoPlay: Bool = true,
    attemptServerPlaySession: Bool = true,
    /// Bewusst gewählte Stelle (Neustart nach „Fertig“, Kapitel, Lesezeichen): nicht mit dem Server vergleichen.
    preferClientResumePosition: Bool = false
  ) async throws {
    DebugLogCollector.shared.log(
      "playBook book=\(book.id) autoPlay=\(autoPlay) resumeAt=\(Int(resumeHint))\(DebugLogCollector.callerHint(depth: 2))"
    )
    if liveTranscription.isTeleprompterModeActive {
      await liveTranscription.disable()
    }
    // `tearDownPlayer` löscht den Sleep-Timer — ein laufender/pausierter Timer überlebt den
    // Neuaufbau (erneutes „Play“ auf Detailseite/CarPlay, Titelwechsel).
    // Kapitel-Ziel gilt nur für denselben Titel (Kapitelindex wäre im anderen Buch bedeutungslos).
    let sameTitle = activeBook?.id == book.id
      && (activePlaybackEpisodeId ?? "") == (episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    let sleepTimerToKeep = sleepTimerSnapshot().flatMap { $0.chapterTarget != nil && !sameTitle ? nil : $0 }
    // Der Timer wird nach dem Neuaufbau wieder gesetzt — die Live Activity soll dazwischen nicht
    // enden (ein neues `Activity.request` wäre im Hintergrund nicht erlaubt).
    if sleepTimerToKeep != nil { sleepTimerActivityHoldCount += 1 }
    defer {
      if sleepTimerToKeep != nil {
        sleepTimerActivityHoldCount -= 1
        scheduleSleepTimerActivitySync()
      }
    }
    tearDownPlayer()
    loadGeneration &+= 1
    let generation = loadGeneration
    // Launch-Restore (autoPlay: false) darf fremde Wiedergabe nicht unterbrechen — Aktivierung erst bei Play.
    if autoPlay {
      audioSession.activateForPlayback(reclaimingOutput: true)
    }
    shouldAutoPlayAfterLoad = autoPlay
    apiClient = client
    activeListeningScope = listeningScope?() ?? ""
    activeBook = book
    let language = transcriptionLanguageOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.transcriptionLanguageOverride = language.isEmpty ? nil : language
    let trimmedEp = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedEpisodeId: String? = trimmedEp.isEmpty ? nil : trimmedEp
    activePlaybackEpisodeId = resolvedEpisodeId
    // Wer während des Ladens die Stelle liest (Wechsel auf den Download, Offline), bekommt den eigenen Stand statt 0.
    globalPosition = resumeHint.isFinite ? max(0, resumeHint) : 0
    localRoot = localDownloadRoot
    attemptServerPlaySessionForLocal = attemptServerPlaySession

    do {
      if let root = localDownloadRoot, cachedLocalTracksPresent(root: root, book: book) {
        try await startLocalPlayback(
          client: client,
          book: book,
          root: root,
          resumeAt: resumeHint,
          preferClientResumePosition: preferClientResumePosition,
          generation: generation
        )
      } else {
        try await startRemotePlayback(
          client: client,
          book: book,
          resumeAt: resumeHint,
          episodeId: resolvedEpisodeId,
          preferClientResumePosition: preferClientResumePosition,
          generation: generation
        )
      }
      try throwIfSuperseded(generation)
      if let sleepTimerToKeep { restoreSleepTimer(sleepTimerToKeep) }
      scheduleCoverLoad(for: book.id)
      startPeriodicSync()
      if !isPlaying, resumeCheckSince == nil { resumeCheckSince = Date() }
    } catch {
      // Überholt: der neuere Aufruf besitzt den Player — nicht abreißen.
      if generation == loadGeneration {
        tearDownPlayer()
      }
      throw error
    }
  }

  private func throwIfSuperseded(_ generation: Int) throws {
    if generation != loadGeneration { throw CancellationError() }
  }

  /// Nach `await startPlaySession`: überholter Aufruf schließt seine eigene Session, statt sie zu verwaisen.
  private func closeSessionIfSuperseded(_ sessionId: String, client: ABSAPIClient, generation: Int) throws {
    guard generation != loadGeneration else { return }
    Task { try? await client.closePlaySession(sessionId: sessionId) }
    throw CancellationError()
  }

  /// Rotierte Tokens auch in den Client des Players übernehmen — er kann eine eigene Instanz sein
  /// (Offline-Wiedergabe) und würde mit dem alten Refresh-Token beim nächsten Erneuern 401 bekommen.
  /// Compare-and-Swap wie beim App-Client: nur übernehmen, wenn dieser Client noch `previousRefreshToken`
  /// hält — eine verspätete Rotation darf weder einen neueren Stand noch einen anderen Account überschreiben.
  func adoptRefreshedTokens(accessToken: String, refreshToken: String, previousRefreshToken: String) {
    guard let client = apiClient else { return }
    Task {
      await client.adoptRotatedTokens(
        accessToken: accessToken, refreshToken: refreshToken, previousRefreshToken: previousRefreshToken)
    }
  }

  /// Nach erneuter Anmeldung: eigene Client-Instanz (Offline-Pfad) nachziehen, sofern sie noch die alte
  /// Session hält.
  func replaceSession(accessToken: String, refreshToken: String, replacing oldToken: String) async {
    await apiClient?.replaceSession(
      accessToken: accessToken, refreshToken: refreshToken, onlyReplacing: oldToken)
  }

  static func stableDeviceId() -> String {
    let k = "abstand_device_id"
    if let existing = UserDefaults.standard.string(forKey: k) { return existing }
    let id = UUID().uuidString
    UserDefaults.standard.set(id, forKey: k)
    return id
  }

  /// Nur als Vorschlagsname für den Download-Stamm (`track_3`); die echte Endung setzt der Client per MIME/Sniff.
  static func trackFilename(index: Int) -> String {
    "track_\(index).abs"
  }

  /// Asset für eine lokale Track-Datei: präzises Timing, sonst schätzt AVFoundation bei VBR-MP3 Dauer und
  /// Seek-Ziele aus der Bitrate — Position und Teleprompter laufen dann sekundenweise auseinander.
  /// Bewusst nur lokal: beim Streamen würde der Schlüssel das Laden der ganzen Datei erzwingen.
  /// Seek-Toleranz je Item: lokale Dateien springen exakt (Read Along braucht die genaue
  /// Zeitbasis; das Asset ist mit `PreferPreciseDurationAndTiming` geladen). Streams behalten
  /// die Standardtoleranz von `seek(to:)` (unendlich) — exakte Seeks dort wären langsam.
  static func seekTolerance(for item: AVPlayerItem?) -> CMTime {
    guard let asset = item?.asset as? AVURLAsset, asset.url.isFileURL else { return .positiveInfinity }
    return .zero
  }

  static func localTrackAsset(url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
  }

  /// Lokale Track-Datei mit erkennbarer Endung (AVPlayer erkennt `.abs` oft nicht).
  nonisolated static func resolvedLocalTrackURL(root: URL, trackIndex: Int, manifest: ABSDownloadManifest?) -> URL? {
    let preferred =
      manifest?.audioFileExtension?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .replacingOccurrences(of: ".", with: "")
    var exts: [String] = []
    if let p = preferred, !p.isEmpty { exts.append(p) }
    exts.append(contentsOf: ["m4a", "mp3", "aac", "flac", "ogg", "wav", "abs"])
    var seen = Set<String>()
    for ext in exts where seen.insert(ext).inserted {
      let u = root.appendingPathComponent("track_\(trackIndex).\(ext)")
      if FileManager.default.fileExists(atPath: u.path) { return u }
    }
    let prefix = "track_\(trackIndex)."
    guard
      let urls = try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
    else { return nil }
    return urls.first { $0.lastPathComponent.hasPrefix(prefix) }
  }

  private static func allTracksPresent(root: URL, book: ABSBook) -> Bool {
    allTracksPresent(root: root, book: book, manifest: ABSDownloadManifest.load(from: root))
  }

  private static func allTracksPresent(root: URL, book: ABSBook, manifest: ABSDownloadManifest?) -> Bool {
    if let m = manifest, !m.tracks.isEmpty {
      return m.tracks.allSatisfy { tr in
        resolvedLocalTrackURL(root: root, trackIndex: tr.index, manifest: m) != nil
      }
    }
    let list = book.media.tracks ?? []
    guard !list.isEmpty else { return false }
    for t in list {
      if resolvedLocalTrackURL(root: root, trackIndex: t.index, manifest: manifest) == nil {
        return false
      }
    }
    return true
  }

  /// Alle erwarteten Track-Dateien im Download-Ordner vorhanden (z. B. nach abgeschlossenem Download).
  static func allLocalTracksPresentForOfflinePlayback(root: URL, book: ABSBook) -> Bool {
    allTracksPresent(root: root, book: book)
  }

  /// Globale Startzeiten: Server-`startOffset`, falls plausibel (monoton); sonst aus Dauern kumulieren.
  private func rebuildTrackStarts() {
    trackStarts = []
    guard !tracks.isEmpty else { return }
    let offsets = tracks.map(\.startOffset)
    let allOffsetsZero = offsets.allSatisfy { $0 == 0 }
    let monotonic =
      zip(offsets, offsets.dropFirst()).allSatisfy { $0.1 + 0.001 >= $0.0 }
    if tracks.count > 1, allOffsetsZero || !monotonic {
      var t = 0.0
      for tr in tracks {
        trackStarts.append(t)
        t += tr.duration
      }
    } else {
      trackStarts = offsets
    }
  }

  private func trackIndex(forGlobal g: Double) -> Int {
    guard !trackStarts.isEmpty else { return 0 }
    for i in stride(from: trackStarts.count - 1, through: 0, by: -1) {
      if g >= trackStarts[i] { return i }
    }
    return 0
  }

  private func globalTime(trackIndex: Int, localSeconds: Double) -> Double {
    guard trackIndex < trackStarts.count else { return localSeconds }
    return trackStarts[trackIndex] + localSeconds
  }

  /// Play-Session für lokale Dateien (harte Deadline, sonst Offline-Modus mit PATCH/Flush).
  private func startPlaySessionWithTimeout(
    client: ABSAPIClient,
    itemId: String,
    episodeId: String?,
    timeoutSeconds: Double = 3
  ) async -> ABSPlaySession? {
    let deviceId = Self.stableDeviceId()
    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    return await AbstandDeadline.value(within: timeoutSeconds) {
      try? await client.startPlaySession(
        itemId: itemId,
        episodeId: episodeId,
        deviceId: deviceId,
        appVersion: appVersion
      )
    }
  }

  private func adoptStartPosition(_ position: Double) {
    startPosition = position
    globalPosition = position
    hasStartPosition = true
  }

  /// Der neuere Stand gilt, nicht der weiter fortgeschrittene (`ListeningPositionRule`).
  private func startPosition(local: Double, session: ABSPlaySession, prefersLocal: Bool) async -> Double {
    guard !prefersLocal, let resolveStartPosition, let itemId = activeBook?.id else { return local }
    return await resolveStartPosition(itemId, activePlaybackEpisodeId, local, session.currentTime)
  }

  private func startLocalPlayback(
    client: ABSAPIClient,
    book: ABSBook,
    root: URL,
    resumeAt resumeHint: Double,
    preferClientResumePosition: Bool = false,
    generation: Int
  ) async throws {
    playSessionId = nil
    var resumeAt = resumeHint
    let manifest = ABSDownloadManifest.load(from: root)
    let manifestChapters = manifest?.chapters?.map { ABSChapter(manifest: $0) }

    if attemptServerPlaySessionForLocal {
      let session = await startPlaySessionWithTimeout(
        client: client,
        itemId: book.id,
        episodeId: activePlaybackEpisodeId
      )
      if let session {
        try closeSessionIfSuperseded(session.id, client: client, generation: generation)
      }
      // Auch ohne Session (Timeout): ein überholter Aufruf darf Tracks/Kapitel nicht mehr setzen.
      try throwIfSuperseded(generation)
      if let session {
        playSessionId = session.id
        rememberContentTypes(session)
        let uiBook = session.bookForPlayerUI()
        activeBook = uiBook
        applyChapters(
          from: book,
          sessionChapters: session.chapters,
          libraryItemFallback: session.libraryItem,
          manifestChapters: manifestChapters
        )
        let serverResume = await startPosition(
          local: resumeAt, session: session, prefersLocal: preferClientResumePosition)
        try throwIfSuperseded(generation)
        let cap = session.duration > 0 ? session.duration : serverResume
        resumeAt = min(serverResume, cap)
      }
    }

    let fromManifest: [ABSAudioTrack]? = manifest.flatMap { m in
      guard !m.tracks.isEmpty else { return nil }
      return m.tracks.map { row in
        ABSAudioTrack(
          index: row.index,
          startOffset: row.startOffset,
          duration: row.duration,
          title: row.title,
          ino: nil
        )
      }
    }
    let catalogTracks = (book.media.tracks ?? []).sorted { $0.index < $1.index }
    let mediaTracks = (fromManifest ?? catalogTracks).sorted { $0.index < $1.index }
    guard !mediaTracks.isEmpty else { throw ABSPlaybackError.noTracks }
    tracks = mediaTracks
    rebuildTrackStarts()
    defer {
      refreshSubtitles()
      onActiveMediaPrepared?()
    }
    let manifestDur = manifest?.totalDuration.flatMap { $0 > 0 ? $0 : nil }
    totalDuration =
      manifestDur
      ?? book.media.duration
      ?? (trackStarts.last! + tracks.last!.duration)
    if sortedChapters.isEmpty {
      applyChapters(
        from: book,
        sessionChapters: nil,
        libraryItemFallback: activeBook,
        manifestChapters: manifestChapters
      )
    }

    adoptStartPosition(resumeAt)
    currentTrackIndex = trackIndex(forGlobal: resumeAt)
    let offsetInTrack = max(0, resumeAt - trackStarts[currentTrackIndex])

    guard
      let url = Self.resolvedLocalTrackURL(
        root: root, trackIndex: tracks[currentTrackIndex].index, manifest: manifest)
    else { throw ABSPlaybackError.noTracks }
    let asset = Self.localTrackAsset(url: url)
    if #available(iOS 15.0, *) {
      _ = try? await asset.load(.isPlayable)
    }
    try throwIfSuperseded(generation)
    let item = AVPlayerItem(asset: asset)
    player = AVPlayer(playerItem: item)
    applyBackgroundPlaybackPolicy(player)
    installObservers()
    applyEQToCurrentItem()
    let resumeSnapshot = resumeAt
    itemAwaitingStartSeek = item
    let localTolerance = Self.seekTolerance(for: item)
    player?.seek(
      to: CMTime(seconds: offsetInTrack, preferredTimescale: 600),
      toleranceBefore: localTolerance, toleranceAfter: localTolerance
    ) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor [weak self] in
        guard let self, self.loadGeneration == generation else { return }
          self.itemAwaitingStartSeek = nil
          self.globalPosition = resumeSnapshot
          self.updateChapterUI(global: resumeSnapshot)
          self.updateNowPlaying()
          if self.shouldAutoPlayAfterLoad {
            // Play-Tipp während eines Launch-Restores (`autoPlay: false`): `performPlayResume` bricht
            // ohne Player ab, die Session wurde also nie für `.playback` konfiguriert/aktiviert. Ohne das
            // spielt iOS mit der Default-Kategorie — die stoppt beim Wechsel in den Hintergrund (Stille).
            if !self.isCasting { self.audioSession.activateForPlayback(reclaimingOutput: true) }
            // Über `beginPlaybackEngine`: ein von `restoreSleepTimer` pausiert gemerkter Timer läuft
            // sonst nie wieder an (der KVO-Pfad greift nicht, weil `isPlaying` schon passt).
            self.beginPlaybackEngine()
          } else {
            self.player?.pause()
            self.isPlaying = false
          }
          self.lastListenTick = Date()
      }
    }
  }

  private func startRemotePlayback(
    client: ABSAPIClient,
    book: ABSBook,
    resumeAt: Double,
    episodeId: String?,
    preferClientResumePosition: Bool = false,
    generation: Int
  ) async throws {
    let session = try await client.startPlaySession(
      itemId: book.id,
      episodeId: episodeId,
      deviceId: Self.stableDeviceId(),
      appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    )
    try closeSessionIfSuperseded(session.id, client: client, generation: generation)
    playSessionId = session.id
    rememberContentTypes(session)
    let uiBook = session.bookForPlayerUI()
    activeBook = uiBook

    let serverTracks = session.audioTracks ?? book.media.tracks ?? []
    guard !serverTracks.isEmpty else { throw ABSPlaybackError.noTracks }
    tracks = serverTracks.sorted { $0.index < $1.index }
    rebuildTrackStarts()
    defer { refreshSubtitles() }
    applyChapters(
      from: book,
      sessionChapters: session.chapters,
      libraryItemFallback: session.libraryItem
    )

    let serverResume = await startPosition(
      local: resumeAt, session: session, prefersLocal: preferClientResumePosition)
    try throwIfSuperseded(generation)
    let safeResume = min(serverResume, session.duration > 0 ? session.duration : serverResume)
    totalDuration =
      session.duration > 0
      ? session.duration
      : (uiBook.media.duration ?? book.media.duration ?? (trackStarts.last! + tracks.last!.duration))

    adoptStartPosition(safeResume)
    currentTrackIndex = trackIndex(forGlobal: safeResume)
    let offsetInTrack = max(0, safeResume - trackStarts[currentTrackIndex])

    let streamURL = try await client.publicStreamURL(
      sessionId: session.id,
      trackIndex: tracks[currentTrackIndex].index
    )
    let asset = AVURLAsset.serverStream(url: streamURL, token: await client.currentToken())
    try throwIfSuperseded(generation)
    let item = AVPlayerItem(asset: asset)
    player = AVPlayer(playerItem: item)
    applyBackgroundPlaybackPolicy(player)
    installObservers()
    applyEQToCurrentItem()
    let resumeSnapshot = safeResume
    itemAwaitingStartSeek = item
    player?.seek(to: CMTime(seconds: offsetInTrack, preferredTimescale: 600)) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor [weak self] in
        guard let self, self.loadGeneration == generation else { return }
          self.itemAwaitingStartSeek = nil
          self.globalPosition = resumeSnapshot
          self.updateChapterUI(global: resumeSnapshot)
          self.updateNowPlaying()
          if self.shouldAutoPlayAfterLoad {
            // Play-Tipp während eines Launch-Restores (`autoPlay: false`): `performPlayResume` bricht
            // ohne Player ab, die Session wurde also nie für `.playback` konfiguriert/aktiviert. Ohne das
            // spielt iOS mit der Default-Kategorie — die stoppt beim Wechsel in den Hintergrund (Stille).
            if !self.isCasting { self.audioSession.activateForPlayback(reclaimingOutput: true) }
            // Über `beginPlaybackEngine`: ein von `restoreSleepTimer` pausiert gemerkter Timer läuft
            // sonst nie wieder an (der KVO-Pfad greift nicht, weil `isPlaying` schon passt).
            self.beginPlaybackEngine()
          } else {
            self.player?.pause()
            self.isPlaying = false
          }
          self.lastListenTick = Date()
      }
    }
  }

  /// Zeit-Observer-Intervall für Read-Along (0,08 s) vs. normal (0,35 s).
  func setReadAlongHighFrequencyTicks(_ active: Bool) {
    guard readAlongModeWantsHighFrequencyTicks != active else { return }
    readAlongModeWantsHighFrequencyTicks = active
    applyTickRate()
  }

  /// Der Teleprompter rendert nur im geöffneten Vollbild-Player. Ist er zu, reichen die
  /// normalen Ticks — 12,5 Hz statt 60 Hz sparen Rechenzeit und lassen vor allem die
  /// Schließen-Animation nicht gegen den Tick-Strom anlaufen.
  func setNowPlayingUIVisible(_ visible: Bool) {
    guard isNowPlayingUIVisible != visible else { return }
    isNowPlayingUIVisible = visible
    applyTickRate()
  }

  private func applyTickRate() {
    let wanted = readAlongModeWantsHighFrequencyTicks && isNowPlayingUIVisible
    guard readAlongHighFrequencyTicks != wanted else { return }
    readAlongHighFrequencyTicks = wanted
    guard player != nil else { return }
    installPeriodicTimeObserver()
  }

  /// Observer beim registrierenden Player abmelden (nie bei einem anderen).
  private func removeTimeObserverIfNeeded() {
    if let timeObserver, let owner = timeObserverPlayer {
      owner.removeTimeObserver(timeObserver)
    }
    timeObserver = nil
    timeObserverPlayer = nil
  }

  private func installPeriodicTimeObserver() {
    removeTimeObserverIfNeeded()
    guard let p = player else { return }
    let seconds = readAlongHighFrequencyTicks ? 0.08 : 0.35
    let interval = CMTime(seconds: seconds, preferredTimescale: 600)
    timeObserverPlayer = p
    timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      guard let self else { return }
      MainActor.assumeIsolated {
        self.tick()
      }
    }
  }

  private func installObservers() {
    guard player != nil else { return }
    installPeriodicTimeObserver()

    guard let p = player else { return }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: p.currentItem,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      MainActor.assumeIsolated {
        self.advanceToNextTrack()
      }
    }

    statusObserver = p.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
          self.updateBufferingState(for: item)
      }
    }

    playbackEngineStateObserver?.invalidate()
    playbackEngineStateObserver = p.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
      guard let self else { return }
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let item = self.player?.currentItem {
          self.updateBufferingState(for: item)
        }
        if !self.isCasting { self.accumulateListenTime() }
        self.syncPlayingStateFromPlayerIfNeeded()
      }
    }
    if let item = p.currentItem {
      updateBufferingState(for: item)
    }
  }

  private func updateBufferingState(for item: AVPlayerItem) {
    let waiting =
      player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
      && item.status != .failed
    isBuffering = item.status == .unknown || waiting
  }

  private func tick() {
    accumulateListenTime()
    onPlaybackTick?()
    liveTranscription.handlePlaybackTick(player: self)
    refreshGlobalFromPlayer()
    let chapterBefore = currentChapterOrdinal
    updateChapterUI(global: globalPosition)
    // Nur Position/Rate — volles Ersetzen von nowPlayingInfo jedes Tick lässt das Sperrbildschirm-Cover
    // verschwinden. Und nur bei Bedarf: das System extrapoliert die Zeit aus Rate + Startwert selbst.
    if chapterBefore != currentChapterOrdinal || nowPlayingNeedsProgressPush() {
      pushNowPlayingPlaybackProgress()
    }
    // Zeit-Timer: Wanduhr-abhängig.
    if isPlaying, let end = sleepEndDate, Date() >= end {
      // Wie der Wake-Task: abgelaufen markieren (erlaubt den Neustart innerhalb der Grace-Zeit).
      markSleepTimerExpired()
      pause()
    }
    // Kapitel-Timer: feuert, sobald die Wiedergabe das Ende des Ziel-Kapitels erreicht
    // (positionsbasiert, nicht wanduhr-abhängig — immun gegen Pause/Resume-Zyklen).
    if isPlaying, let target = sleepTimerChapterTarget,
      target < sortedChapters.count,
      playbackGlobalPosition() >= chapterEndTime(at: target)
    {
      onSleepTimerExpired?(sleepTimerMode)
      clearSleepTimer()
      // `clearSleepTimer()` lässt den Modus stehen — sonst zeigt das Menü weiter „Ende des Kapitels“.
      sleepTimerMode = .off
      pause()
    }
    applySleepTimerFadeVolume()
  }

  /// Echtzeit bis zum Sleep-Timer-Stopp; `nil` ohne aktiven Timer oder bei Pause.
  /// Kapitel-Timer: Medienzeit bis Kapitelende, umgerechnet über die Wiedergabegeschwindigkeit.
  private func sleepTimerSecondsUntilStop() -> TimeInterval? {
    guard isPlaying else { return nil }
    if let end = sleepEndDate { return end.timeIntervalSinceNow }
    if let target = sleepTimerChapterTarget, target < sortedChapters.count {
      let mediaRemaining = chapterEndTime(at: target) - playbackGlobalPosition()
      return mediaRemaining / Double(max(0.1, isCasting ? CastRules.speed(playbackRate) : playbackRate))
    }
    return nil
  }

  /// Lautstärke in den letzten `sleepTimerFadeSeconds` linear auf 0 — sonst volle Lautstärke.
  /// Pro Tick neu berechnet: Pause, Verlängern oder Ausschalten des Timers stellt sofort 100 % her.
  private func applySleepTimerFadeVolume() {
    guard !isCasting, let player else { return }
    var target: Float = 1
    if let remaining = sleepTimerSecondsUntilStop(), remaining < Self.sleepTimerFadeSeconds {
      target = Float(max(0, remaining / Self.sleepTimerFadeSeconds))
    }
    if abs(player.volume - target) > 0.001 {
      player.volume = target
    }
  }

  private func accumulateListenTime() {
    if isCasting { return accumulateCastListenTime() }
    let now = Date()
    if isPlaying, !isListenClockStalled {
      pendingListenSeconds += now.timeIntervalSince(lastListenTick)
    }
    lastListenTick = now
    isListenClockStalled = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
  }

  /// Position aus dem Player — nur, wenn sie verlässlich ist: kein Track-Wechsel, kein laufender
  /// Seek, Item spielbereit. Ein ausgefallenes (`.failed`) oder noch ladendes Item meldet sonst 0.
  private func reliablePlayerGlobalPosition() -> Double? {
    if isCasting { return castGlobalPosition() }
    guard !isSwitchingTrack, pendingSeekTarget == nil,
      let p = player, let item = p.currentItem, item.status == .readyToPlay, item !== itemAwaitingStartSeek
    else { return nil }
    let local = p.currentTime().seconds
    guard local.isFinite, local >= 0 else { return nil }
    let g = globalTime(trackIndex: currentTrackIndex, localSeconds: local)
    return g.isFinite && g >= 0 ? g : nil
  }

  /// Seek-Ziel lösen, sobald der Player dort steht (Abschluss-Callback verpasst) oder die Frist um ist.
  private func releasePendingSeekIfReached(item: AVPlayerItem) {
    guard let target = pendingSeekTarget, !isSwitchingTrack else { return }
    let timeout = pendingSeekInterrupted ? Self.interruptedSeekTimeoutSeconds : Self.pendingSeekTimeoutSeconds
    if let since = pendingSeekSince, Date().timeIntervalSince(since) > timeout {
      pendingSeekTarget = nil
      return
    }
    guard item.status == .readyToPlay, let p = player else { return }
    // Abgebrochener Seek, Item spielt wieder: die Player-Zeit ist verlässlich, auch wenn sie nicht am Ziel steht.
    if pendingSeekInterrupted, p.timeControlStatus == .playing {
      pendingSeekTarget = nil
      return
    }
    let local = p.currentTime().seconds
    guard local.isFinite else { return }
    if abs(globalTime(trackIndex: currentTrackIndex, localSeconds: local) - target) < 1.5 {
      pendingSeekTarget = nil
    }
  }

  /// Offset im aktuellen Track zum Neu-Laden nach Fehler/Unterbrechung/Reset: verlässliche
  /// Player-Zeit, sonst laufendes Seek-Ziel bzw. letzter bekannter Stand — nie die 0 eines kaputten Items.
  private func resumeOffsetInCurrentTrack() -> Double {
    let g = reliablePlayerGlobalPosition() ?? pendingSeekTarget ?? globalPosition
    guard currentTrackIndex < trackStarts.count else { return max(0, g) }
    return max(0, g - trackStarts[currentTrackIndex])
  }

  private func refreshGlobalFromPlayer() {
    if isCasting {
      if let g = castGlobalPosition() { globalPosition = g }
      return
    }
    guard let item = player?.currentItem else { return }
    releasePendingSeekIfReached(item: item)
    if let g = reliablePlayerGlobalPosition() {
      globalPosition = g
    }
    if item.status == .failed {
      isBuffering = false
    }
  }

  /// Frische Abspielposition (AVPlayer + Track-Offset), z. B. für Lesezeichen — nicht nur gecachtes `globalPosition`.
  func snapshotPlaybackTimeSeconds() -> Int {
    max(0, Int(liveGlobalPlaybackPosition.rounded(.down)))
  }

  /// Live-Position für Read-Along (AVPlayer), falls verfügbar — sonst `globalPosition`.
  var liveGlobalPlaybackPosition: Double {
    if let g = reliablePlayerGlobalPosition() { return g }
    let raw = pendingSeekTarget ?? globalPosition
    guard raw.isFinite, raw >= 0 else { return 0 }
    return raw
  }

  /// Vor dem Wechsel auf einen anderen Track: altes Item anhalten und dessen Ende-Observer lösen —
  /// sonst kann das alte Item während des Ladens noch „zu Ende spielen“ und einen weiteren Track
  /// überspringen, und der Tick rechnet neue Track-Startzeit + alte Item-Zeit.
  private func prepareForTrackSwitch(keepsPlayingIntent: Bool) {
    isSwitchingTrack = true
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    if keepsPlayingIntent { beginSuppressingEnginePauseSync(for: 3) }
    player?.pause()
  }

  private func advanceToNextTrack() {
    guard currentTrackIndex + 1 < tracks.count else {
      DebugLogCollector.shared.log("advanceToNextTrack END OF TRACKS episodeId=\(activePlaybackEpisodeId ?? "nil") isPodcast=\(activePlaybackEpisodeId != nil)")
      globalPosition = totalDuration
      updateChapterUI(global: globalPosition)
      pause()
      if activePlaybackEpisodeId == nil {
        onAudiobookPlaybackCompleted?()
      } else {
        onPodcastEpisodePlaybackCompleted?()
      }
      return
    }
    beginTrackSwitchBackgroundTask()
    prepareForTrackSwitch(keepsPlayingIntent: true)
    currentTrackIndex += 1
    liveTranscription.notifyPlaybackTrackAdvanced()
    let appState = UIApplication.shared.applicationState
    DebugLogCollector.shared.log(
      "advanceToNextTrack -> track \(currentTrackIndex + 1)/\(tracks.count) local=\(localRoot != nil) background=\(appState == .background) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
    )
    // Play-Absicht synchron erfassen: ein `pause()` in derselben Runloop-Runde (z. B. Kapitel-Sleep-Timer
    // am Track-Ende) bumpt die Generation, bevor der Task läuft.
    let playIntent = playIntentGeneration
    Task {
      await loadCurrentTrack(play: true, localOffset: 0, playIntent: playIntent)
      await waitUntilEnginePlaysOrTimeout()
      endTrackSwitchBackgroundTask()
    }
  }

  /// Wartet, bis der neue Track tatsächlich hörbar läuft (Seek-Abschluss + Puffer), höchstens
  /// `trackSwitchPlaybackWaitSeconds` — solange bleibt die Hintergrund-Ausführung reserviert.
  private func waitUntilEnginePlaysOrTimeout() async {
    let deadline = Date().addingTimeInterval(Self.trackSwitchPlaybackWaitSeconds)
    while Date() < deadline {
      if let p = player, p.timeControlStatus == .playing { return }
      if !isPlaying { return }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    DebugLogCollector.shared.log("advanceToNextTrack: engine not playing after \(Int(Self.trackSwitchPlaybackWaitSeconds)) s")
    // Ein im Unterdrückungsfenster verworfenes `.paused` jetzt übernehmen (Fenster ist längst vorbei).
    if let until = suppressEnginePauseSyncUntil, until <= Date() {
      suppressEnginePauseSyncUntil = nil
    }
    syncPlayingStateFromPlayerIfNeeded()
  }

  private func beginTrackSwitchBackgroundTask() {
    endTrackSwitchBackgroundTask()
    trackSwitchBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "abstand.trackSwitch") {
      [weak self] in
      // Ablauf: Hintergrundzeit aufgebraucht — sauber freigeben, sonst beendet iOS die App.
      MainActor.assumeIsolated { self?.endTrackSwitchBackgroundTask() }
    }
  }

  private func endTrackSwitchBackgroundTask() {
    guard trackSwitchBackgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(trackSwitchBackgroundTask)
    trackSwitchBackgroundTask = .invalid
  }

  /// `playIntent`: vom Aufrufer synchron erfasste Play-Absicht. Ohne Angabe gilt die Generation zum
  /// Ladebeginn — Aufrufer, die das Laden über einen `Task` verschieben, müssen sie selbst mitgeben.
  private func loadCurrentTrack(
    play: Bool, localOffset: Double, pauseOnFailure: Bool = true, playIntent capturedPlayIntent: Int? = nil
  ) async {
    trackLoadGeneration &+= 1
    let loadGen = trackLoadGeneration
    // Play-Absicht — eine `pause()` danach hebt sie auf.
    let playIntent = capturedPlayIntent ?? playIntentGeneration
    // Erfolg setzt das Flag schon in `replacePlayerItem` zurück — hier nur für Abbruch-/Fehlerpfade;
    // ein inzwischen gestartetes neueres Laden behält es.
    defer { if loadGen == trackLoadGeneration { isSwitchingTrack = false } }
    guard let book = activeBook else { return }
    let man = localRoot.flatMap { ABSDownloadManifest.load(from: $0) }
    if let root = localRoot, cachedLocalTracksPresent(root: root, book: book, manifest: man) {
      guard
        let url = Self.resolvedLocalTrackURL(
          root: root, trackIndex: tracks[currentTrackIndex].index, manifest: man)
      else {
        if pauseOnFailure { pause() }
        return
      }
      let asset = Self.localTrackAsset(url: url)
      if #available(iOS 15.0, *) {
        _ = try? await asset.load(.isPlayable)
      }
      guard loadGen == trackLoadGeneration else { return }
      replacePlayerItem(
        AVPlayerItem(asset: asset), localOffset: localOffset, play: play, playIntent: playIntent)
      return
    }
    guard let client = apiClient, let sid = playSessionId else {
      if pauseOnFailure { pause() }
      return
    }
    do {
      let streamURL = try await client.publicStreamURL(
        sessionId: sid,
        trackIndex: tracks[currentTrackIndex].index
      )
      let asset = AVURLAsset.serverStream(url: streamURL, token: await client.currentToken())
      guard loadGen == trackLoadGeneration else { return }
      replacePlayerItem(
        AVPlayerItem(asset: asset), localOffset: localOffset, play: play, playIntent: playIntent)
    } catch {
      if pauseOnFailure {
        pause()
      }
    }
  }

  private func replacePlayerItem(_ item: AVPlayerItem, localOffset: Double, play: Bool, playIntent: Int) {
    isSwitchingTrack = false
    removeTimeObserverIfNeeded()
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    statusObserver?.invalidate()
    statusObserver = nil

    // Replace + Seek melden `.paused` — bei play=true nicht als echte Pause übernehmen.
    if play { beginSuppressingEnginePauseSync(for: 3) }

    // Kam während des Ladens ein weiterer Sprung in diesen Track, gilt dessen Ziel.
    var effectiveOffset = localOffset
    if let target = pendingSeekTarget, currentTrackIndex < trackStarts.count,
      trackIndex(forGlobal: target) == currentTrackIndex
    {
      effectiveOffset = max(0, target - trackStarts[currentTrackIndex])
    }
    seekGeneration &+= 1
    let generation = seekGeneration
    pendingSeekTarget = globalTime(trackIndex: currentTrackIndex, localSeconds: effectiveOffset)

    player?.replaceCurrentItem(with: item)
    installObservers()
    applyEQToCurrentItem()
    let offsetSnapshot = effectiveOffset
    let tolerance = Self.seekTolerance(for: item)
    player?.seek(
      to: CMTime(seconds: effectiveOffset, preferredTimescale: 600),
      toleranceBefore: tolerance, toleranceAfter: tolerance
    ) { [weak self] _ in
      guard let self else { return }
      let shouldPlay = play
      Task { @MainActor [weak self] in
        guard let self else { return }
          if generation == self.seekGeneration { self.pendingSeekTarget = nil }
          let g = self.globalTime(trackIndex: self.currentTrackIndex, localSeconds: offsetSnapshot)
          self.globalPosition = g
          self.updateChapterUI(global: g)
          self.updateNowPlaying()
          // Inzwischen pausiert (Nutzer, Sleep-Timer): Absicht vom Ladebeginn nicht mehr anwenden.
          if shouldPlay, playIntent == self.playIntentGeneration {
            self.beginSuppressingEnginePauseSync(for: 2)
            self.applyPlayingRate()
            self.isPlaying = true
            self.resumeSleepTimerIfNeeded()
          }
      }
    }
  }

  /// Startet die Wiedergabe mit der gewählten `playbackRate` (nach Störung / neuem Item / Play).
  private func applyPlayingRate() {
    if isCasting { return castPlay() }
    guard let p = player else { return }
    if #available(iOS 15.0, *) {
      p.playImmediately(atRate: playbackRate)
    } else {
      p.play()
      p.rate = playbackRate
    }
  }

  func setPlaybackRate(_ rate: Float) {
    let snapped = Self.snappedPlaybackRate(rate)
    playbackRate = snapped
    UserDefaults.standard.set(Double(snapped), forKey: Self.playbackRateDefaultsKey)
    if isCasting {
      cast.setRate(snapped)
    } else if isPlaying {
      player?.rate = snapped
    }
    updateNowPlaying()
  }

  private static func loadSavedPlaybackRate() -> Float {
    let v = UserDefaults.standard.double(forKey: playbackRateDefaultsKey)
    guard v > 0.09 else { return 1.0 }
    return snappedPlaybackRate(Float(v))
  }

  // MARK: - EQ

  /// Setzt das EQ-Preset und wendet es auf das aktuelle Player-Item an.
  /// Live-Reconfigure des Processors — kein Tap-Rebuild, kein audioMix-Swap während
  /// der Audio-Realtime-Thread läuft (das wäre die Crash-Ursache beim Preset-Wechsel).
  func setEQPreset(_ preset: AudioEQPreset) {
    guard preset != eqPreset else { return }
    eqPreset = preset
    UserDefaults.standard.set(preset.rawValue, forKey: Self.eqPresetDefaultsKey)
    if let ctx = eqTapContext {
      // Tap existiert schon: nur Filterkoeffizienten tauschen (thread-sicher im Processor).
      ctx.reconfigure(filters: activeEQFilters)
    } else {
      // Noch kein Tap (z. B. Player noch nicht geladen) — beim nächsten Apply greift das neue Preset.
      applyEQToCurrentItem()
    }
  }

  /// Bänder aus dem EQ-Panel, live beim Ziehen. `persist` erst am Ende der Geste.
  func setEQCustomGains(_ gains: [Double], persist: Bool) {
    guard gains.count == AudioEQBands.frequencies.count else { return }
    eqCustomGains = gains
    if persist {
      AudioEQBands.save(gains)
    }
    if eqPreset != .custom {
      setEQPreset(.custom)
    } else if let ctx = eqTapContext {
      ctx.reconfigure(filters: activeEQFilters)
    }
  }

  /// Hängt den EQ-Tap ans aktive `AVPlayerItem`. Bei Preset-Wechsel wird der Tap
  /// NICHT neu gebaut — stattdessen rekonfiguriert `setEQPreset` den Processor live.
  /// Der Tap bleibt auch bei `.flat` bestehen (Processor mit leerer Filterliste = Passthrough),
  /// damit ein späterer Wechsel kein audioMix-Swap-while-playing braucht.
  /// Bei Item-Wechsel (anderes `currentItem`) muss der alte Tap abgerissen werden —
  /// erkannt daran, dass `eqTapPlayerItem` nicht mehr das aktuelle Item ist.
  func applyEQToCurrentItem() {
    guard let item = player?.currentItem else { return }
    // Bereits am selben Item? Nichts tun.
    if eqTapContext != nil, eqTapPlayerItem === item { return }
    // Anderes Item (Trackwechsel) — alten Tap sauber abreißen.
    teardownEQTap()

    guard let eq = makeEQ(for: item) else { return }
    eqTap = eq.tap
    eqTapContext = eq.context
    eqTapPlayerItem = item
  }

  private func makeEQ(for item: AVPlayerItem) -> (tap: MTAudioProcessingTap, context: AudioEQTapContext)? {
    let processor = AudioEQProcessor()
    let context = AudioEQTapContext(processor: processor, filters: activeEQFilters, leveling: evenOutVolume)
    guard let tap = AudioEQTapFactory.makeTap(context: context) else { return nil }

    let params = AVMutableAudioMixInputParameters()
    params.audioTapProcessor = tap
    let mix = AVMutableAudioMix()
    mix.inputParameters = [params]
    item.audioMix = mix
    return (tap, context)
  }

  /// Laufenden Stream ohne hörbare Lücke auf die fertig geladenen Dateien umstellen: Ein zweiter Player
  /// spielt die Datei stumm und synchron mit, dann wechselt nur die Lautstärke.
  /// - Returns: `false`, wenn es gerade nicht geht — dann läuft der Stream unverändert weiter.
  func handOverToLocalFiles(root: URL) async -> Bool {
    guard !isCasting, localRoot == nil, let book = activeBook, let old = player, let oldItem = old.currentItem,
      let manifest = ABSDownloadManifest.load(from: root),
      Self.allTracksPresent(root: root, book: book, manifest: manifest)
    else { return false }
    // Andere Aufteilung als im Stream: Zeiten und Track-Nummern passten nicht zusammen.
    let files = manifest.tracks.sorted { $0.index < $1.index }
    guard files.count == tracks.count, currentTrackIndex < tracks.count,
      zip(files, tracks).allSatisfy({ $0.index == $1.index && abs($0.startOffset - $1.startOffset) < 1 }),
      let url = Self.resolvedLocalTrackURL(
        root: root, trackIndex: tracks[currentTrackIndex].index, manifest: manifest)
    else { return false }

    let load = loadGeneration, trackLoad = trackLoadGeneration, seek = seekGeneration
    let intent = playIntentGeneration, rate = playbackRate
    // Pause, Sprung, Titelwechsel, Tempo oder Chromecast in der Zwischenzeit: abbrechen.
    func isStillValid() -> Bool {
      load == loadGeneration && trackLoad == trackLoadGeneration && seek == seekGeneration
        && intent == playIntentGeneration && rate == playbackRate && !isCasting && !isSwitchingTrack
        && isPlaying && player === old && old.currentItem === oldItem && old.timeControlStatus == .playing
    }
    guard isStillValid() else { return false }

    let item = AVPlayerItem(asset: Self.localTrackAsset(url: url))
    let eq = makeEQ(for: item)
    let fresh = AVPlayer(playerItem: item)
    fresh.isMuted = true
    // Nötig für den Start zu einem festen Zeitpunkt; danach gilt wieder die normale Einstellung.
    fresh.automaticallyWaitsToMinimizeStalling = false
    var isHandedOver = false
    defer {
      if !isHandedOver {
        fresh.pause()
        item.audioMix = nil
      }
    }
    for _ in 0..<100 where item.status == .unknown {
      try? await Task.sleep(for: .milliseconds(50))
    }
    guard item.status == .readyToPlay, isStillValid() else {
      DebugLogCollector.shared.log("local handover aborted: item status \(item.status.rawValue)")
      return false
    }

    let lead = 1.5
    let target = CMTimeAdd(
      old.currentTime(), CMTime(seconds: lead * Double(rate), preferredTimescale: 44_100))
    // Kurz vor dem Dateiende lohnt es nicht: Der Versuch danach übernimmt in der nächsten Datei.
    guard target.seconds.isFinite, target.seconds + 5 < tracks[currentTrackIndex].duration else { return false }
    guard await fresh.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero),
      await fresh.preroll(atRate: rate), isStillValid(), let timebase = oldItem.timebase
    else {
      DebugLogCollector.shared.log("local handover aborted: preroll")
      return false
    }
    let clock = CMClockGetHostTimeClock()
    let start = CMSyncConvertTime(target, from: timebase, to: clock)
    let wait = CMTimeSubtract(start, CMClockGetTime(clock)).seconds
    guard wait.isFinite, wait > 0.05, wait < 5 else {
      DebugLogCollector.shared.log("local handover aborted: wait \(wait)")
      return false
    }
    // Erst kurz vor dem Startzeitpunkt auslösen: AVPlayer rechnet die Wartezeit bis dahin mit Tempo 1 und
    // läge bei schnellerem Tempo sonst um Sekundenbruchteile daneben.
    try? await Task.sleep(for: .seconds(max(0, wait - 0.02)))
    guard isStillValid() else { return false }
    fresh.setRate(rate, time: target, atHostTime: start)
    try? await Task.sleep(for: .seconds(0.4))
    let drift = fresh.currentTime().seconds - old.currentTime().seconds
    guard isStillValid(), fresh.timeControlStatus == .playing, abs(drift) < 0.08 else {
      DebugLogCollector.shared.log("local handover aborted drift=\(drift)")
      return false
    }

    isHandedOver = true
    accumulateListenTime()
    streamRetryTask?.cancel()
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = nil
    statusObserver?.invalidate()
    let oldEQ = (eqTap, eqTapContext)
    fresh.volume = old.volume
    fresh.isMuted = false
    old.isMuted = true
    player = fresh
    applyBackgroundPlaybackPolicy(fresh)
    installObservers()
    // Klang-Einstellungen können sich während der Vorbereitung geändert haben.
    eq?.context.reconfigure(filters: activeEQFilters)
    eq?.context.setLeveling(evenOutVolume)
    eqTap = eq?.tap
    eqTapContext = eq?.context
    eqTapPlayerItem = eq == nil ? nil : item
    localRoot = root
    localTracksPresentCache = nil
    attemptServerPlaySessionForLocal = true
    objectWillChange.send()
    updateNowPlaying()
    refreshSubtitles()
    onActiveMediaPrepared?()
    DebugLogCollector.shared.log("local handover done drift=\(drift)")
    try? await Task.sleep(for: .milliseconds(100))
    old.pause()
    withExtendedLifetime(oldEQ) { oldItem.audioMix = nil }
    old.replaceCurrentItem(with: nil)
    return true
  }

  /// Gibt den aktuellen EQ-Tap + Context frei. Zuerst `audioMix` am Item abhängen —
  /// triggert `finalize` auf dem Tap, bevor der Controller seine Context-Referenz loslässt.
  private func teardownEQTap() {
    eqTapPlayerItem?.audioMix = nil
    eqTap = nil
    eqTapContext = nil
    eqTapPlayerItem = nil
  }

  func play() {
    // Der Nutzer will hören: ein gerade ladender Launch-Restore (`autoPlay: false`) darf den Titel nach dem
    // Laden nicht wieder pausieren und auf die alte Position setzen.
    shouldAutoPlayAfterLoad = true
    playResumeTask?.cancel()
    playResumeTask = Task { @MainActor [weak self] in
      await self?.performPlayResume()
    }
  }

  /// Beim Weiterhören ein Stück zurück, damit man wieder in den Satz findet.
  private func applyRewindAfterPause() {
    guard let since = pausedAt else { return }
    pausedAt = nil
    guard rewindAfterPause, !isPlaying else { return }
    let position = playbackGlobalPosition()
    let chapterStart = chapterIndex(for: position).map { sortedChapters[$0].start }
    // Nicht in die vorige Datei zurück: das würde den Start durch Neuladen verzögern.
    let trackStart = currentTrackIndex < trackStarts.count ? trackStarts[currentTrackIndex] : nil
    guard
      let target = Self.rewindTarget(
        position: position, pause: Date().timeIntervalSince(since),
        chapterStart: [chapterStart, trackStart].compactMap { $0 }.max())
    else { return }
    DebugLogCollector.shared.log(
      "rewindAfterPause \(String(format: "%.1f", position)) -> \(String(format: "%.1f", target))")
    seek(global: target)
  }

  /// Inzwischen auf einem anderen Gerät weitergehört: dort weitermachen.
  private func jumpToNewerServerPosition(since: Date, position: Double) async {
    guard Date().timeIntervalSince(since) >= ListeningPositionRule.resumeCheckAfterPause,
      let newerServerPosition, let itemId = activeBook?.id
    else { return }
    let generation = loadGeneration
    let seekBefore = seekGeneration
    let target = await newerServerPosition(itemId, activePlaybackEpisodeId, position, since, lastSentPosition)
    // Inzwischen anderer Titel, Pause oder ein eigener Sprung: nichts mehr verschieben.
    guard let target, !Task.isCancelled, generation == loadGeneration, seekBefore == seekGeneration,
      !trackStarts.isEmpty
    else { return }
    let g = min(max(0, target), max(totalDuration - 0.25, 0))
    let index = trackIndex(forGlobal: g)
    DebugLogCollector.shared.log("resume: newer server position \(Int(position)) -> \(Int(g))")
    guard index != currentTrackIndex else { return seek(global: g) }
    // Andere Datei: hier selbst laden und abwarten, sonst startet `performPlayResume` noch die alte.
    seekGeneration &+= 1
    pausedAt = nil
    pendingSeekTarget = g
    globalPosition = g
    prepareForTrackSwitch(keepsPlayingIntent: true)
    currentTrackIndex = index
    liveTranscription.notifyPlaybackTrackAdvanced()
    updateChapterUI(global: g)
    updateNowPlaying()
    seekDidOccur.send()
    // Stream ohne Session: die Wiederherstellung danach lädt gleich an der neuen Stelle.
    guard isUsingLocalTrackFiles || playSessionId != nil else {
      isSwitchingTrack = false
      return
    }
    await loadCurrentTrack(play: true, localOffset: g - trackStarts[index], pauseOnFailure: false)
  }

  /// Resume nach Pause, Unterbrechung oder Fremd-App: Session + Stream ggf. neu verbinden.
  private func performPlayResume() async {
    guard !Task.isCancelled else { return }
    // Play-Command (Kopfhörer/Sperrbildschirm) ohne geladenen Titel: keine Session aktivieren,
    // kein falsches „spielt“ — sonst würde fremde Wiedergabe grundlos unterbrochen.
    guard activeBook != nil, player != nil else { return }
    let stoppedAt = isPlaying ? nil : resumeCheckSince
    let stoppedPosition = playbackGlobalPosition()
    applyRewindAfterPause()
    if isCasting { return beginPlaybackEngine() }
    beginSuppressingEnginePauseSync(for: 3)

    // Nach Telefonat/Fremd-App kann die Session einen Moment belegt sein — mit Wiederholungen.
    if await audioSession.activateForPlayback(retries: 2) == false {
      DebugLogCollector.shared.log("playResume: audio session not active")
    }
    guard !Task.isCancelled else { return }

    if let stoppedAt { await jumpToNewerServerPosition(since: stoppedAt, position: stoppedPosition) }
    guard !Task.isCancelled else { return }

    if localRoot != nil, playSessionId == nil, attemptServerPlaySessionForLocal {
      await recreatePlaySessionForLocalPlaybackIfNeeded()
    }

    if !isUsingLocalTrackFiles, activeBook != nil, apiClient != nil, playSessionId == nil {
      await recoverPlaySessionAfterSyncFailure(lostTimeListened: 0)
    }

    if let item = player?.currentItem, item.status == .failed {
      let offset = resumeOffsetInCurrentTrack()
      prefersTrackReloadAfterInterruption = false
      await loadCurrentTrack(play: true, localOffset: offset)
      // `pause()` (auch aus einem fehlgeschlagenen Laden) bricht diesen Task ab.
      guard !Task.isCancelled else { return }
      beginPlaybackEngine()
      await schedulePlaybackEngineKickstartIfStillPaused(alreadyReloadedTrack: true)
      return
    }

    // Nach Telefonat: EQ-Tap / Item oft unbrauchbar — Track einmal neu binden (nicht nochmal im Kickstart).
    let reloadedAfterInterruption: Bool
    if prefersTrackReloadAfterInterruption, player?.currentItem != nil {
      prefersTrackReloadAfterInterruption = false
      reloadedAfterInterruption = true
      let offset = resumeOffsetInCurrentTrack()
      DebugLogCollector.shared.log(
        "playResume: reload track after interruption offset=\(String(format: "%.1f", offset))"
      )
      await loadCurrentTrack(play: true, localOffset: offset, pauseOnFailure: false)
    } else {
      reloadedAfterInterruption = false
    }

    guard !Task.isCancelled else { return }
    beginPlaybackEngine()
    await schedulePlaybackEngineKickstartIfStillPaused(
      alreadyReloadedTrack: reloadedAfterInterruption
    )
  }

  private func beginPlaybackEngine() {
    beginSuppressingEnginePauseSync(for: 2)
    applyPlayingRate()
    isPlaying = true
    lastListenTick = Date()
    // Intelligenter Restart: nur greifen, wenn gerade kein aktiver Timer läuft (sonst hat der User
    // nach Ablauf selbst neu gesetzt → dessen Wahl respektieren).
    if sleepTimerMode == .off {
      restoreSleepTimerIfWithinGraceIfNeeded()
    }
    resumeSleepTimerIfNeeded()
    applySleepTimerFadeVolume()
    updateNowPlaying()
  }

  /// Kurz nach `play()`: Session/Stream erneuern, falls iOS den Engine-Start verschluckt hat.
  /// `alreadyReloadedTrack`: kein zweites `loadCurrentTrack` — das killt sonst die gerade gestartete Wiedergabe.
  private func schedulePlaybackEngineKickstartIfStillPaused(
    alreadyReloadedTrack: Bool = false
  ) async {
    try? await Task.sleep(nanoseconds: 450_000_000)
    guard !Task.isCancelled else { return }
    guard isPlaying, let p = player, let item = p.currentItem else { return }
    // Item noch nicht bereit: warten, nicht sofort als „hängengeblieben“ werten.
    if item.status == .unknown {
      try? await Task.sleep(nanoseconds: 500_000_000)
      guard !Task.isCancelled, isPlaying else { return }
    }
    guard let pReady = player, pReady.currentItem != nil else { return }
    guard !Self.engineIndicatesPlaying(pReady) else { return }

    beginSuppressingEnginePauseSync(for: 3)
    audioSession.activateForPlayback(reclaimingOutput: true)
    applyPlayingRate()

    try? await Task.sleep(nanoseconds: 350_000_000)
    guard !Task.isCancelled else { return }
    guard isPlaying, let p2 = player, p2.currentItem != nil else { return }
    guard !Self.engineIndicatesPlaying(p2) else { return }

    // Nach langer Pause / Fremd-App: oft abgelaufene Session oder stale Stream-URL.
    if await recoverStaleRemotePlaybackIfNeeded(wantPlay: true) {
      guard !Task.isCancelled else { return }
      beginPlaybackEngine()
      return
    }

    // Lokale Dateien: nur wenn in diesem Resume noch nicht neu gebunden.
    if !alreadyReloadedTrack, isUsingLocalTrackFiles || localRoot != nil {
      let offset = resumeOffsetInCurrentTrack()
      DebugLogCollector.shared.log(
        "playKickstart: reload local track offset=\(String(format: "%.1f", offset))"
      )
      await loadCurrentTrack(play: true, localOffset: offset, pauseOnFailure: false)
      guard !Task.isCancelled else { return }
      beginPlaybackEngine()
      try? await Task.sleep(nanoseconds: 400_000_000)
      guard !Task.isCancelled else { return }
      if let p3 = player, Self.engineIndicatesPlaying(p3) { return }
    }

    // Noch einmal warten: Seek-Completion kann verzögert playImmediately auslösen.
    try? await Task.sleep(nanoseconds: 500_000_000)
    guard !Task.isCancelled, isPlaying else { return }
    if let stalledPlayer = player, !Self.engineIndicatesPlaying(stalledPlayer) {
      DebugLogCollector.shared.log("playKickstart: engine still paused after recovery")
      suppressEnginePauseSyncUntil = nil
      isPlaying = false
      pauseSleepTimer()
      updateNowPlaying()
    }
  }

  /// Remote-Wiedergabe: Play-Session und Stream-URL an aktuelle Position neu anbinden.
  private func recoverStaleRemotePlaybackIfNeeded(wantPlay: Bool = false) async -> Bool {
    guard activeBook != nil, apiClient != nil, !isUsingLocalTrackFiles, !tracks.isEmpty else { return false }
    let resumeAt = playbackGlobalPosition()
    currentTrackIndex = trackIndex(forGlobal: resumeAt)
    guard currentTrackIndex < trackStarts.count else { return false }
    let offsetInTrack = max(0, resumeAt - trackStarts[currentTrackIndex])

    if playSessionId == nil {
      await recoverPlaySessionAfterSyncFailure(lostTimeListened: 0)
      guard playSessionId != nil else { return false }
    }

    beginSuppressingEnginePauseSync(for: 3)
    await loadCurrentTrack(play: wantPlay, localOffset: offsetInTrack, pauseOnFailure: false)
    if player?.currentItem?.status == .failed {
      await recoverPlaySessionAfterSyncFailure(lostTimeListened: 0)
      guard playSessionId != nil else { return false }
      await loadCurrentTrack(play: wantPlay, localOffset: offsetInTrack, pauseOnFailure: false)
    }
    return player?.currentItem != nil && player?.currentItem?.status != .failed
  }

  /// Der Server ist jetzt unter seiner anderen Adresse erreichbar: laufenden Stream dort weiterführen.
  func serverAddressDidChange() {
    // Der Chromecast lädt selbst; neue Adressen gelten für ihn ab dem nächsten Laden.
    guard !isCasting, activeBook != nil, !isUsingLocalTrackFiles, playSessionId != nil,
      player?.currentItem != nil
    else { return }
    let wantPlay = isPlaying
    Task { @MainActor [weak self] in
      _ = await self?.recoverStaleRemotePlaybackIfNeeded(wantPlay: wantPlay)
    }
  }

  /// Absorb `_resumeServerSync`: Session nach Pause/Offline erneut anlegen.
  private func recreatePlaySessionForLocalPlaybackIfNeeded() async {
    guard playSessionId == nil,
      let client = apiClient,
      let book = activeBook,
      attemptServerPlaySessionForLocal
    else { return }
    let generation = loadGeneration
    guard
      let session = await startPlaySessionWithTimeout(
        client: client,
        itemId: book.id,
        episodeId: activePlaybackEpisodeId
      )
    else { return }
    // Inzwischen anderer Titel oder schon eine Session (paralleles Resume): diese nicht verwaisen lassen.
    guard generation == loadGeneration, playSessionId == nil else {
      Task { try? await client.closePlaySession(sessionId: session.id) }
      return
    }
    playSessionId = session.id
    rememberContentTypes(session)
  }

  func pause() {
    DebugLogCollector.shared.log("pause()\(DebugLogCollector.callerHint())")
    // Laufende Play-Absichten aufheben: Initial-Laden, Track-Wechsel und Resume starten danach nicht neu.
    shouldAutoPlayAfterLoad = false
    playIntentGeneration &+= 1
    playResumeTask?.cancel()
    playResumeTask = nil
    accumulateListenTime()
    pauseSleepTimer()
    player?.pause()
    if isCasting { cast.pause() }
    // Nach Sleep-Timer-Ausblenden: nächstes Play wieder in voller Lautstärke.
    player?.volume = 1
    isPlaying = false
    updateNowPlaying()
    Task { await flushSync(force: true) }
  }

  func togglePlayPause() {
    if isPlaying { pause() } else { play() }
  }

  func skip(seconds: Double) {
    // Mehrfach schnell hintereinander: vom Ziel des noch laufenden Seeks weiterrechnen.
    seek(global: (pendingSeekTarget ?? globalPosition) + seconds)
  }

  /// Remote-Sprung an den Anfang, der direkt nach einer Unterbrechung/Routenwechsel ankommt, während
  /// das Hörbuch deutlich weiter ist — von manchen CarPlay-Autos nach Navi-Ansagen gesendet.
  private func isSpuriousRemoteSeekToStart(_ target: Double) -> Bool {
    guard target < 2, (pendingSeekTarget ?? globalPosition) > 30,
      let at = lastAudioDisruptionAt,
      Date().timeIntervalSince(at) < Self.spuriousRemoteSeekWindowSeconds
    else { return false }
    return true
  }

  /// Vorheriges Kapitel: zuerst Kapitelanfang, sonst vorheriges Kapitel.
  func skipToPreviousChapter() {
    guard let idx = chapterIndex(for: globalPosition) else { return }
    let start = sortedChapters[idx].start
    if globalPosition > start + 1.5 {
      seek(global: start)
    } else if idx > 0 {
      seek(global: sortedChapters[idx - 1].start)
    } else {
      seek(global: 0)
    }
  }

  /// Nächstes Kapitel (Anfang).
  func skipToNextChapter() {
    guard let idx = chapterIndex(for: globalPosition), idx + 1 < sortedChapters.count else { return }
    seek(global: sortedChapters[idx + 1].start)
  }

  var canSkipToPreviousChapter: Bool {
    guard let idx = chapterIndex(for: globalPosition) else { return false }
    return idx > 0 || globalPosition > sortedChapters[idx].start + 1.5
  }

  var canSkipToNextChapter: Bool {
    guard let idx = chapterIndex(for: globalPosition) else { return false }
    return idx + 1 < sortedChapters.count
  }

  /// Aktuelle Abspielposition (frisch vom Player, falls möglich).
  func playbackGlobalPosition() -> Double {
    if let g = reliablePlayerGlobalPosition() {
      globalPosition = g
      return g
    }
    return pendingSeekTarget ?? globalPosition
  }

  /// Index des laufenden Kapitels (0-basiert); laufendes Kapitel zählt als 1.
  func currentChapterIndex() -> Int? {
    guard !sortedChapters.isEmpty else { return nil }
    return chapterIndex(for: playbackGlobalPosition())
  }

  /// Fortschritt im aktuellen Kapitel — für den Kapitel-Fortschrittsbalken im Vollplayer.
  func currentChapterProgress(global override: Double? = nil) -> (position: Double, duration: Double, start: Double)? {
    guard !sortedChapters.isEmpty else { return nil }
    let g = override ?? playbackGlobalPosition()
    guard let idx = chapterIndex(for: g) else { return nil }
    let start = sortedChapters[idx].start
    let end = chapterEndTime(at: idx)
    let duration = max(end - start, 0.001)
    let position = min(max(g - start, 0), duration)
    return (position, duration, start)
  }

  /// Ziel-Kapitelindex (0-basiert) für den Kapitel-Sleep-Timer; `count == 1` = aktuelles Kapitel.
  func chapterTargetIndex(forCount count: Int) -> Int? {
    guard count >= 1, let idx = currentChapterIndex() else { return nil }
    let targetIndex = idx + count - 1
    guard targetIndex < sortedChapters.count else { return nil }
    return targetIndex
  }

  /// Relative Kapitelgrenzen (0…1) für Markierungen im Fortschrittsbalken; ohne Start bei 0.
  var chapterMarkerFractions: [Double] {
    guard totalDuration > 0, sortedChapters.count > 1 else { return [] }
    let minGap = max(2.0, totalDuration * 0.005)
    return sortedChapters.dropFirst()
      .map(\.start)
      .filter { $0 >= minGap && $0 <= totalDuration - minGap }
      .map { min(1, max(0, $0 / totalDuration)) }
  }

  /// Wie viele Kapitel wählbar (laufendes = 1, bis zum letzten Kapitel).
  func maxSleepChapterCount() -> Int {
    _ = playbackGlobalPosition()
    if let idx = currentChapterIndex() {
      return max(1, sortedChapters.count - idx)
    }
    if chapterCount > 0, currentChapterOrdinal > 0 {
      return max(1, chapterCount - currentChapterOrdinal + 1)
    }
    return chapterCount > 0 ? chapterCount : 0
  }

  func seek(global: Double) {
    // Remote-Command (Sperrbildschirm, Kopfhörer, CarPlay) während Laden/nach Abriss: nichts zu seeken.
    guard activeBook != nil, !trackStarts.isEmpty else { return }
    // Bewusst gewählte Stelle: danach nicht noch einmal zurückspringen.
    pausedAt = nil
    if !isPlaying { resumeCheckSince = Date() }
    let g = min(max(0, global), max(totalDuration - 0.25, 0))
    let idx = trackIndex(forGlobal: g)
    guard idx < trackStarts.count else { return }
    let offset = g - trackStarts[idx]
    seekGeneration &+= 1
    let generation = seekGeneration
    pendingSeekTarget = g
    if isCasting {
      castSeek(to: g, trackIndex: idx, offset: offset, generation: generation)
    } else if idx != currentTrackIndex {
      let wasPlaying = isPlaying
      // Synchron erfassen — ein `pause()` direkt nach dem Seek muss den verschobenen Ladevorgang stoppen.
      let playIntent = playIntentGeneration
      prepareForTrackSwitch(keepsPlayingIntent: wasPlaying)
      currentTrackIndex = idx
      liveTranscription.notifyPlaybackTrackAdvanced()
      Task {
        await loadCurrentTrack(play: wasPlaying, localOffset: offset, playIntent: playIntent)
      }
    } else if isSwitchingTrack {
      // Dieser Track lädt gerade noch: kein Seek aufs alte Item — `replacePlayerItem` springt
      // direkt ans jüngste Ziel (`pendingSeekTarget`).
    } else {
      let position = g
      let tolerance = Self.seekTolerance(for: player?.currentItem)
      player?.seek(
        to: CMTime(seconds: offset, preferredTimescale: 600),
        toleranceBefore: tolerance, toleranceAfter: tolerance
      ) { [weak self] finished in
        guard let self else { return }
        Task { @MainActor [weak self] in
          guard let self, generation == self.seekGeneration else { return }
          // Ein neuerer Seek kehrt oben über die Generation zurück (Ziel bleibt maßgeblich, schnelles
          // Skippen rechnet weiter davon). Hier wurde der jüngste Seek selbst abgebrochen: Ziel nur noch
          // kurz halten bzw. lösen, sobald das Item wieder spielt.
          guard finished else {
            self.pendingSeekInterrupted = true
            if let item = self.player?.currentItem { self.releasePendingSeekIfReached(item: item) }
            return
          }
          self.pendingSeekTarget = nil
          self.globalPosition = position
          self.updateChapterUI(global: position)
          self.updateNowPlaying()
        }
      }
    }
    globalPosition = g
    updateChapterUI(global: g)
    updateNowPlaying()
    seekDidOccur.send()
  }

  /// Nach Metadaten-/Cover-Änderung: Titel/Autor/Cover des laufenden Hörbuchs ohne Neu-Start
  /// übernehmen (Mini-Player, Now Playing). Tracks und Kapitel bleiben unangetastet.
  func refreshActiveBookMetadata(_ fresh: ABSBook) {
    guard let current = activeBook, current.id == fresh.id else { return }
    let ep = activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard ep.isEmpty else { return }
    activeBook = current.replacingMetadata(from: fresh)
    nowPlayingArtwork = nil
    scheduleCoverLoad(for: fresh.id)
    updateNowPlaying()
  }

  /// Nach „Edit Chapters“: Kapitel der aktiven Hörbuch-Wiedergabe ohne Neu-Start aktualisieren.
  func refreshActiveBookChapters(libraryItemId: String, chapters: [ABSChapter]) {
    guard activeBook?.id == libraryItemId else { return }
    let ep = activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard ep.isEmpty else { return }

    if !chapters.isEmpty, let book = activeBook {
      activeBook = book.withChapters(chapters)
    }
    guard let book = activeBook else { return }
    applyChapters(
      from: book,
      sessionChapters: chapters.isEmpty ? nil : chapters
    )
  }

  private func applyChapters(
    from book: ABSBook,
    sessionChapters: [ABSChapter]?,
    libraryItemFallback: ABSBook? = nil,
    manifestChapters: [ABSChapter]? = nil
  ) {
    // Play session often returns `chapters: []`; `??` alone would discard embedded item chapters.
    let fromSession = sessionChapters ?? []
    let fromManifest = manifestChapters ?? []
    let fromBook = book.media.chapters ?? []
    let fromFallback = libraryItemFallback?.media.chapters ?? []
    let raw: [ABSChapter]
    if !fromSession.isEmpty {
      raw = fromSession
    } else if !fromManifest.isEmpty {
      raw = fromManifest
    } else if !fromBook.isEmpty {
      raw = fromBook
    } else {
      raw = fromFallback
    }
    sortedChapters = raw.sorted { $0.start < $1.start }
    chapterCount = sortedChapters.count
    updateChapterUI(global: globalPosition)
  }

  /// Kapiteltitel an einer globalen Position (z. B. für die Rückfrage vor einem Sprung).
  func chapterTitle(atGlobal global: Double) -> String? {
    chapterIndex(for: global).map { sortedChapters[$0].title }
  }

  private func chapterIndex(for global: Double) -> Int? {
    guard !sortedChapters.isEmpty else { return nil }
    var idx = 0
    for (i, ch) in sortedChapters.enumerated() {
      if global >= ch.start { idx = i }
    }
    return idx
  }

  /// Kapitelende: Start des nächsten Kapitels (nicht `chapter.end`, falls der die Buchlänge trägt).
  private func chapterEndTime(at index: Int) -> Double {
    let ch = sortedChapters[index]
    if index + 1 < sortedChapters.count {
      let nextStart = sortedChapters[index + 1].start
      if ch.end > ch.start + 0.5, ch.end <= nextStart + 0.5 {
        return ch.end
      }
      return nextStart
    }
    // Letztes Kapitel reicht bis zum Buchende — auch wenn der Server eine unvollständige
    // Kapitelliste liefert, die vor dem Buchende aufhört (sonst „Kapitel voll, 0:00“).
    let bookEnd = totalDuration > 0 ? totalDuration : ch.end
    return max(bookEnd, ch.start + 1)
  }

  /// Läuft pro Tick — `@Published` nur bei echter Änderung setzen, sonst invalidiert jede Zuweisung die UI.
  private func updateChapterUI(global: Double) {
    let count: Int
    let ordinal: Int
    let title: String
    if sortedChapters.isEmpty {
      (count, ordinal, title) = (0, 0, "")
    } else {
      let idx = chapterIndex(for: global) ?? 0
      (count, ordinal, title) = (sortedChapters.count, idx + 1, sortedChapters[idx].title)
    }
    if chapterCount != count { chapterCount = count }
    if currentChapterOrdinal != ordinal { currentChapterOrdinal = ordinal }
    if currentChapterTitle != title { currentChapterTitle = title }
  }

  private func startPeriodicSync() {
    syncTask?.cancel()
    syncTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        await self?.flushSync(force: false)
      }
    }
  }

  private func flushSync(force: Bool) async {
    guard hasStartPosition else { return }
    accumulateListenTime()
    let raw = pendingListenSeconds
    let tl = Int(floor(raw))
    if !force, tl < 1, playSessionId != nil { return }

    if let sid = playSessionId, let client = apiClient {
      if tl < 1, !force { return }
      pendingListenSeconds = max(0, raw - Double(tl))
      let generation = loadGeneration
      let position = globalPosition
      do {
        try await client.syncPlaySession(
          sessionId: sid, timeListened: max(0, tl), currentTime: position)
        if generation == loadGeneration { lastSentPosition = position }
      } catch {
        // Inzwischen anderer Titel geladen: Zeit nicht dem neuen Titel gutschreiben, keine
        // Session-Recovery für ihn anstoßen (der Abriss hat die alte Session bereits final gesynct).
        guard generation == loadGeneration, playSessionId == sid else { return }
        if Self.isTransientNetworkError(error) {
          pendingListenSeconds += Double(tl)
          // Nur im Speicher ginge die Zeit verloren, wenn iOS die App beendet.
          if force || pendingListenSeconds >= 60, onUndeliveredListening != nil,
            let snapshot = undeliveredSnapshot(seconds: consumePendingListenSeconds())
          {
            onUndeliveredListening?(snapshot, activeListeningScope)
          }
          onServerRequestFailed?()
          return
        }
        // Die Recovery schickt `tl` an die neue Session (oder legt es bei Misserfolg zurück) — nicht
        // zusätzlich in den Zähler, sonst zählt der nächste Sync dieselben Sekunden ein zweites Mal.
        await recoverPlaySessionAfterSyncFailure(lostTimeListened: tl)
      }
      return
    }

    guard localRoot != nil, tl > 0 || force, let book = activeBook else { return }
    pendingListenSeconds = max(0, raw - Double(tl))
    let snapshot = LocalPlaybackSyncSnapshot(
      libraryItemId: book.id,
      episodeId: activePlaybackEpisodeId,
      timeListened: max(0, tl),
      position: globalPosition,
      duration: totalDuration
    )
    lastSentPosition = globalPosition
    await onLocalPlaybackWithoutSessionSync?(snapshot)
  }

  /// Keine neue Play-Session bei Netzwerkfehler — sonst wirkt die alte Server-Session „gelöscht“.
  static func isTransientNetworkError(_ error: Error) -> Bool {
    // Der Proxy antwortet, Audiobookshelf dahinter nicht (Neustart, Update).
    if case ABSAPIError.httpStatus(let code, _) = error, [502, 503, 504].contains(code) || (520...530).contains(code) {
      return true
    }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      switch ns.code {
      case NSURLErrorNotConnectedToInternet,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorCannotFindHost,
        NSURLErrorTimedOut,
        NSURLErrorDNSLookupFailed,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorDataNotAllowed:
        return true
      default:
        break
      }
    }
    if let urlError = error as? URLError {
      switch urlError.code {
      case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut,
        .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
        return true
      default:
        break
      }
    }
    return false
  }

  /// Absorb: bei ungültiger Session neue starten und verlorene Hörzeit nachsyncen.
  /// Single-Flight: läuft schon eine Recovery, wartet der Aufrufer auf sie — seine verlorene Hörzeit
  /// geht zurück in den Zähler und mit dem nächsten Sync an die neue Session.
  private func recoverPlaySessionAfterSyncFailure(lostTimeListened: Int) async {
    if let running = sessionRecoveryTask {
      if lostTimeListened > 0 { pendingListenSeconds += Double(lostTimeListened) }
      await running.value
      return
    }
    sessionRecoveryToken &+= 1
    let token = sessionRecoveryToken
    let task = Task { @MainActor [weak self] () -> Void in
      guard let self else { return }
      await self.performPlaySessionRecovery(lostTimeListened: lostTimeListened)
    }
    sessionRecoveryTask = task
    await task.value
    // `tearDownPlayer` leert den Slot; eine danach gestartete Recovery hier nicht austragen.
    if token == sessionRecoveryToken { sessionRecoveryTask = nil }
  }

  private func performPlaySessionRecovery(lostTimeListened: Int) async {
    let generation = loadGeneration
    // Nicht an den Server gebrachte Hörzeit bleibt im Zähler (gleicher Titel vorausgesetzt).
    var undelivered = lostTimeListened
    defer {
      if undelivered > 0, generation == loadGeneration {
        pendingListenSeconds += Double(undelivered)
      }
    }
    guard let client = apiClient, let book = activeBook else { return }
    let resumeAt = playbackGlobalPosition()
    let wantPlay = isPlaying
    let playIntent = playIntentGeneration
    let ep = activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let episodeId = (ep?.isEmpty == false) ? ep : nil
    do {
      let session = try await client.startPlaySession(
        itemId: book.id,
        episodeId: episodeId,
        deviceId: Self.stableDeviceId(),
        appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
      )
      // Inzwischen anderer Titel: Session des alten Titels nicht in den neuen schreiben, sondern schließen.
      guard generation == loadGeneration else {
        Task { try? await client.closePlaySession(sessionId: session.id) }
        return
      }
      playSessionId = session.id
      rememberContentTypes(session)
      if undelivered > 0 {
        try await client.syncPlaySession(
          sessionId: session.id,
          timeListened: max(0, undelivered),
          currentTime: resumeAt
        )
        undelivered = 0
      }
      guard generation == loadGeneration else { return }
      if isCasting {
        // Die Stream-Adressen der alten Session sind tot: Gerät mit der neuen laden.
        if wantPlay, playIntent == playIntentGeneration { startCastLoad(at: resumeAt) }
        return
      }
      guard !isUsingLocalTrackFiles, !tracks.isEmpty else { return }
      currentTrackIndex = trackIndex(forGlobal: resumeAt)
      guard currentTrackIndex < trackStarts.count else { return }
      let offsetInTrack = max(0, resumeAt - trackStarts[currentTrackIndex])
      // Stream-URL neu: Seek meldet `.paused` — Absicht (`wantPlay`) nicht verlieren.
      if wantPlay { beginSuppressingEnginePauseSync(for: 3) }
      await loadCurrentTrack(
        play: wantPlay, localOffset: offsetInTrack, pauseOnFailure: false, playIntent: playIntent)
      guard generation == loadGeneration else { return }
      if wantPlay, playIntent == playIntentGeneration {
        beginPlaybackEngine()
      }
    } catch {
      guard generation == loadGeneration else { return }
      if !Self.isTransientNetworkError(error) {
        playSessionId = nil
      }
    }
  }

  private func updateNowPlaying() {
    guard let book = activeBook else { return }
    ensureNowPlayingArtworkFromCache()
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: book.displayTitle,
      MPMediaItemPropertyArtist: book.displayAuthors,
      MPMediaItemPropertyPlaybackDuration: totalDuration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: globalPosition,
      MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(playbackRate),
      MPNowPlayingInfoPropertyMediaType: NSNumber(value: MPMediaType.audioBook.rawValue),
    ]
    if let art = nowPlayingArtwork {
      info[MPMediaItemPropertyArtwork] = art
    } else if let existing = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork]
    {
      info[MPMediaItemPropertyArtwork] = existing
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    recordNowPlayingPush()
  }

  /// Gemeldeten Stand merken (Basis für die Drift-Prüfung im Tick).
  private func recordNowPlayingPush() {
    nowPlayingPushedElapsed = globalPosition
    nowPlayingPushedAt = Date()
    nowPlayingPushedRate = isPlaying ? Double(playbackRate) : 0
  }

  /// `true`, wenn Rate/Spielzustand abweichen oder die vom System hochgerechnete Zeit > 1 s danebenliegt.
  private func nowPlayingNeedsProgressPush() -> Bool {
    let rate = isPlaying ? Double(playbackRate) : 0
    guard rate == nowPlayingPushedRate else { return true }
    let expected = nowPlayingPushedElapsed + Date().timeIntervalSince(nowPlayingPushedAt) * rate
    return abs(expected - globalPosition) > 1
  }

  /// Leichte Progress-Aktualisierung — Artwork/Titel unverändert lassen (Sperrbildschirm).
  private func pushNowPlayingPlaybackProgress() {
    guard activeBook != nil else { return }
    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
    if info[MPMediaItemPropertyTitle] == nil {
      updateNowPlaying()
      return
    }
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = globalPosition
    info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(playbackRate)
    info[MPMediaItemPropertyPlaybackDuration] = totalDuration
    if info[MPMediaItemPropertyArtwork] == nil {
      ensureNowPlayingArtworkFromCache()
      if let art = nowPlayingArtwork {
        info[MPMediaItemPropertyArtwork] = art
      }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    recordNowPlayingPush()
  }

  /// Cover aus letztem Tint-Bild oder Memory-Cache wiederherstellen (ohne Netz).
  private func ensureNowPlayingArtworkFromCache() {
    if nowPlayingArtwork != nil { return }
    if let image = lastCoverImageForBarTint {
      nowPlayingArtwork = Self.makeNowPlayingArtwork(from: image)
      return
    }
    guard let bookId = activeBook?.id else { return }
    for key in [bookId, "\(bookId)#cover-hero"] {
      if let image = CoverImageCache.memoryImage(itemId: key) {
        lastCoverImageForBarTint = image
        nowPlayingArtwork = Self.makeNowPlayingArtwork(from: image)
        return
      }
    }
  }

  private func scheduleCoverLoad(for bookId: String) {
    coverLoadTask?.cancel()
    // Sofort aus Cache/Tint — Sperrbildschirm nicht auf Netz warten lassen.
    ensureNowPlayingArtworkFromCache()
    if nowPlayingArtwork != nil {
      updateNowPlaying()
    }
    coverLoadTask = Task { [weak self] in
      await self?.loadNowPlayingArtwork(bookId: bookId)
    }
  }

  private func loadNowPlayingArtwork(bookId: String) async {
    guard let client = apiClient else { return }
    // Bereits vorhanden (Cache) — optional Netz-Refresh, Cover behalten bei Fehler.
    let url = await client.coverURL(itemId: bookId, tier: .hero)
    let data: Data
    do {
      data = try await client.authenticatedData(from: url)
    } catch {
      ensureNowPlayingArtworkFromCache()
      if nowPlayingArtwork != nil { updateNowPlaying() }
      return
    }
    guard !Task.isCancelled, activeBook?.id == bookId else { return }
    guard let image = UIImage(data: data) else { return }
    lastCoverImageForBarTint = image
    CoverImageCache.storeMemory(itemId: bookId, image: image)
    CoverImageCache.storeMemory(itemId: "\(bookId)#cover-hero", image: image)
    applyMiniPlayerBarFillFromStoredCover()
    let artwork = Self.makeNowPlayingArtwork(from: image)
    nowPlayingArtwork = artwork
    updateNowPlaying()
  }

  private func applyMiniPlayerBarFillFromStoredCover() {
    if let image = lastCoverImageForBarTint {
      // Dieselbe palette-sichere Cover-Tönung wie die Detailansichten; die
      // Mini-Player-Leiste kann damit in hellen und dunklen Themes sichtbar reagieren.
      miniPlayerBarFillColor = coverDominantBackgroundTint(from: image)
    } else {
      miniPlayerBarFillColor = AppTheme.card
    }
  }

  /// RGB wie in `coverBarTintFromCoverImage` (z. B. für Platten-Cache der Continue-Hero-Karten).
  static func coverBarTintRGB(from image: UIImage) -> (Double, Double, Double)? {
    guard let ciImage = CIImage(image: image) else { return nil }
    var extent = ciImage.extent
    if !extent.width.isFinite || extent.width < 1 || !extent.height.isFinite || extent.height < 1 {
      extent = CGRect(origin: .zero, size: image.size)
    }
    guard extent.width >= 1, extent.height >= 1,
      let filter = CIFilter(
        name: "CIAreaAverage",
        parameters: [kCIInputImageKey: ciImage, kCIInputExtentKey: CIVector(cgRect: extent)]
      ),
      let output = filter.outputImage
    else { return nil }
    var bitmap = [UInt8](repeating: 0, count: 4)
    let ctx = CIContext(options: [.workingColorSpace: NSNull()])
    ctx.render(
      output,
      toBitmap: &bitmap,
      rowBytes: 4,
      bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
      format: .RGBA8,
      colorSpace: CGColorSpaceCreateDeviceRGB()
    )
    let r = CGFloat(bitmap[0]) / 255
    let g = CGFloat(bitmap[1]) / 255
    let b = CGFloat(bitmap[2]) / 255
    let mix: CGFloat = 0.44
    let floor: CGFloat = 0.07
    let nr = min(1, r * mix + floor)
    let ng = min(1, g * mix + floor)
    let nb = min(1, b * mix + floor)
    return (Double(nr), Double(ng), Double(nb))
  }

  /// Hintergrundfarbe aus Cover-Mittel (Mini-Player, Continue-Hero-Karten, …).
  static func coverBarTintFromCoverImage(_ image: UIImage) -> Color {
    guard let (r, g, b) = coverBarTintRGB(from: image) else { return AppTheme.card }
    return Color(red: r, green: g, blue: b)
  }

  private static func makeNowPlayingArtwork(from image: UIImage) -> MPMediaItemArtwork {
    let preview = scaleImage(image, maxSide: 512)
    let w = preview.size.width
    let h = preview.size.height
    let bounds =
      w > 0 && h > 0
      ? CGSize(width: w, height: h)
      : CGSize(width: 320, height: 320)
    return MPMediaItemArtwork(boundsSize: bounds) { requested in
      let side = max(64, min(1024, max(requested.width, requested.height)))
      return scaleImage(image, maxSide: side)
    }
  }

  private static func scaleImage(_ image: UIImage, maxSide: CGFloat) -> UIImage {
    let w = image.size.width
    let h = image.size.height
    guard w > 0, h > 0, maxSide > 0 else { return image }
    let longest = max(w, h)
    guard longest > maxSide else { return image }
    let scale = maxSide / longest
    let nw = max(1, floor(w * scale))
    let nh = max(1, floor(h * scale))
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = image.scale
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: nw, height: nh), format: format)
    return renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: CGSize(width: nw, height: nh)))
    }
  }

  /// Offline-Modus: keine weiteren Play-Session- oder Cover-Requests.
  /// Vorher `flushPendingPlaySessionSync()` + `consumePendingListenSeconds()` — Session absichtlich offen lassen.
  func suspendServerNetworkingForOfflineMode() {
    // Bei Downloads weiterlaufen lassen: Der Takt sichert Position und Hörzeit auf dem Gerät.
    if !isUsingLocalTrackFiles {
      syncTask?.cancel()
      syncTask = nil
    }
    coverLoadTask?.cancel()
    coverLoadTask = nil
    playSessionId = nil
    apiClient = nil
  }

  /// Aufgelaufene Hörsekunden abholen und Zähler leeren (Offline-Persistenz vor Session-Clear).
  func consumePendingListenSeconds() -> Int {
    accumulateListenTime()
    let raw = pendingListenSeconds
    let tl = Int(floor(raw))
    pendingListenSeconds = max(0, raw - Double(tl))
    return max(0, tl)
  }

  func closeSessionIfNeeded() async {
    await flushSync(force: true)
    if let sid = playSessionId, let client = apiClient {
      try? await client.closePlaySession(sessionId: sid)
    }
    playSessionId = nil
  }

  /// Für `AppModel.syncOfflineProgressToServer`: offene Play-Session-Zeit an den Server schreiben.
  func flushPendingPlaySessionSync() async {
    await flushSync(force: true)
  }

  // MARK: Untertitel-Dateien

  /// Untertitel-Datei zur laufenden Audiodatei vorhanden?
  var currentSubtitleSource: SubtitleSource? {
    guard let storageId = transcriptionStorageId, subtitles?.storageId == storageId,
      currentTrackIndex < tracks.count
    else { return nil }
    return subtitles?.byTrackIndex[tracks[currentTrackIndex].index]
  }

  /// Mitlesen geht mit Untertitel-Datei immer, sonst per Texterkennung nur mit lokalen Audiodateien.
  var canStartReadAlong: Bool {
    currentSubtitleSource != nil || (liveTranscription.isReadAlongAvailable && isReadAlongDownloadReady)
  }

  func loadCurrentSubtitleWords() async -> [PlayerTranscriptTrackCache.Word] {
    guard let source = currentSubtitleSource else { return [] }
    return await loadWords(of: source)
  }

  func loadWords(of source: SubtitleSource) async -> [PlayerTranscriptTrackCache.Word] {
    await source.loadWords(client: apiClient)
  }

  /// Sprünge zwischen Hörbuch und eBook brauchen Text: aus Untertitel-Dateien oder aus der Erkennung
  /// lokaler Audiodateien.
  var canMatchEbook: Bool { hasSubtitles || isReadAlongDownloadReady }

  private var hasSubtitles: Bool {
    guard let subtitles else { return false }
    return subtitles.storageId == transcriptionStorageId && !subtitles.byTrackIndex.isEmpty
  }

  /// Wartet, bis feststeht, ob es Untertitel-Dateien gibt (Dateiliste vom Server).
  func waitForSubtitles() async { await subtitlesTask?.value }

  /// Alle Tracks mit ihrer Untertitel-Datei, falls vorhanden — Grundlage für den eBook-Abgleich.
  var narrationTracks: [EbookNarrationTrack] {
    guard activeBook != nil, tracks.count == trackStarts.count else { return [] }
    let sources = hasSubtitles ? subtitles?.byTrackIndex ?? [:] : [:]
    return tracks.enumerated().map { index, track in
      EbookNarrationTrack(
        index: index, globalOffset: trackStarts[index], duration: track.duration, subtitle: sources[track.index])
    }
  }

  /// Anfang des laufenden Tracks in globaler Zeit und seine Position in der Trackliste.
  var currentTranscriptionTrackPosition: (index: Int, offset: Double)? {
    guard currentTrackIndex < trackStarts.count else { return nil }
    return (currentTrackIndex, trackStarts[currentTrackIndex])
  }

  /// Der Hintergrund-Abgleich hat Untertitel-Dateien in den Download gelegt.
  func subtitleFilesArrived(storageId: String) {
    guard transcriptionStorageId == storageId, !hasSubtitles else { return }
    refreshSubtitles()
  }

  /// Erst der Download-Ordner, sonst die Dateiliste vom Server.
  private func refreshSubtitles() {
    subtitlesTask?.cancel()
    subtitles = nil
    guard let book = activeBook, let storageId = transcriptionStorageId else { return }
    let isPodcast = activePlaybackEpisodeId?.isEmpty == false
    if let root = localRoot {
      var local: [Int: SubtitleSource] = [:]
      for track in tracks {
        local[track.index] = SubtitleDownloads.existing(root: root, trackIndex: track.index)
      }
      if !local.isEmpty {
        subtitles = SubtitleSet(storageId: storageId, byTrackIndex: local)
        return
      }
    }
    guard let client = apiClient else { return }
    let playingTracks = tracks
    // Beim Streamen frisch fragen: Der gespeicherte Titel kennt Dateien anderer Geräte noch nicht.
    // Für Downloads holt sie der Abgleich im Hintergrund (`TranscriptSharing`).
    let isStreaming = localRoot == nil
    subtitlesTask = Task { [weak self] in
      var detail = isStreaming ? try? await client.item(id: book.id, expanded: true) : nil
      if detail == nil, !Task.isCancelled { detail = await SubtitleSource.detailWithFiles(client: client, book: book) }
      guard let detail, !Task.isCancelled else { return }
      // Tracks aus einem Download kennen ihren Dateinamen nicht, die Trackliste des Titels schon.
      let serverTracks = isPodcast ? [] : detail.media.tracks ?? []
      let known = Dictionary(serverTracks.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
      let found = SubtitleSource.sources(
        itemId: detail.id, files: detail.libraryFiles ?? [], tracks: playingTracks.map { known[$0.index] ?? $0 },
        language: detail.media.metadata.language, isPodcast: isPodcast)
      guard let self, self.transcriptionStorageId == storageId, !found.isEmpty else { return }
      self.subtitles = SubtitleSet(storageId: storageId, byTrackIndex: found)
    }
  }

  var transcriptionTrackKey: String {
    let bookId = activeBook?.id ?? ""
    return "\(bookId)-\(currentTrackIndex)"
  }

  /// Schlüssel der Transkriptdateien — wie der Download-Ordner: Hörbuch = Item-ID,
  /// Podcast-Folge = `<Show-ID>-<Folgen-ID>`. Mit der Show-ID allein teilten sich alle Folgen
  /// einer Sendung dieselben Transkripte (Track 0) und vermischten sich.
  var transcriptionStorageId: String? {
    guard let book = activeBook else { return nil }
    let ep = activePlaybackEpisodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let bookId = book.id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !ep.isEmpty else { return bookId }
    return "\(bookId)-\(ep)".replacingOccurrences(of: "/", with: "_")
  }

  var preferredTranscriptionLanguageTag: String? {
    if let transcriptionLanguageOverride { return transcriptionLanguageOverride }
    let own = activeBook?.media.metadata.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !own.isEmpty { return own }
    // Aus `download.json` gebaute Bücher kennen ihre Sprache nicht — ohne Nachschlagen liefe ein
    // deutsches Buch mit der englischen Erkennung, sobald das Gerät auf Englisch steht.
    guard let storageId = transcriptionStorageId else { return nil }
    return PlayerTranscriptPrefetcher.current?.languageTag(forStorageId: storageId)
  }

  func setTranscriptionLanguageOverride(_ languageTag: String?) {
    let language = languageTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    transcriptionLanguageOverride = language.isEmpty ? nil : language
  }

  /// AVPlayer-Zeit in `globalPosition` übernehmen (Read-Along nach Pause/Neustart).
  func syncGlobalPositionFromPlayer() {
    refreshGlobalFromPlayer()
  }

  /// Dauer des aktuell wiedergegebenen Tracks — Obergrenze für die Transkript-Produktion.
  var currentTranscriptionTrackDuration: Double {
    guard currentTrackIndex < tracks.count else { return 0 }
    return tracks[currentTrackIndex].duration
  }

  /// Lokale Audiodatei des laufenden Tracks für die Erkennung.
  var currentTranscriptionSource: PlayerTranscriptTrackSource? {
    localTranscriptionTrackSources().first { $0.trackIndex == currentTrackIndex }
  }

  /// Alle lokalen Tracks des aktiven Downloads — Grundlage für die Hintergrund-Vorproduktion
  /// von Read-Along-Transkripten (`PlayerTranscriptPrefetcher`).
  func localTranscriptionTrackSources() -> [PlayerTranscriptTrackSource] {
    guard
      activeBook != nil,
      isUsingLocalTrackFiles,
      let root = localRoot,
      tracks.count == trackStarts.count
    else { return [] }
    let manifest = ABSDownloadManifest.load(from: root)
    return tracks.enumerated().compactMap { index, track in
      guard
        let url = Self.resolvedLocalTrackURL(root: root, trackIndex: track.index, manifest: manifest)
      else { return nil }
      return PlayerTranscriptTrackSource(
        trackIndex: index,
        assetURL: url,
        globalOffset: trackStarts[index],
        duration: track.duration
      )
    }
  }
}

private extension Array {
  subscript(safe index: Int) -> Element? {
    guard indices.contains(index) else { return nil }
    return self[index]
  }
}

// MARK: - Chromecast

extension PlaybackController {
  /// Einmalig beim Start: Rückmeldungen des Cast-Geräts annehmen.
  fileprivate func bindCast() {
    cast.onConnected = { [weak self] in self?.castDidConnect() }
    cast.onDisconnected = { [weak self] in self?.castDidDisconnect() }
    cast.onStatus = { [weak self] in self?.castStatusDidChange() }
  }

  /// Das Gerät übernimmt an derselben Stelle; pausiert bleibt es still, bis „Play“ kommt.
  private func castDidConnect() {
    let position = playbackGlobalPosition()
    accumulateListenTime()
    playResumeTask?.cancel()
    enginePauseRecheckTask?.cancel()
    wasPlayingBeforeInterruption = false
    isCasting = true
    player?.pause()
    player?.volume = 1
    pendingSeekTarget = nil
    globalPosition = position
    castListenPosition = position
    lastListenTick = Date()
    isBuffering = false
    castTickTask?.cancel()
    castTickTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled, let self else { return }
        if self.activeBook != nil { self.tick() }
      }
    }
    DebugLogCollector.shared.log("cast connected playing=\(isPlaying)")
    if isPlaying { startCastLoad(at: position) }
  }

  /// Getrennt (gewollt oder abgerissen): Hier geht es pausiert an derselben Stelle weiter.
  private func castDidDisconnect() {
    guard isCasting else { return }
    accumulateListenTime()
    let position = playbackGlobalPosition()
    castTickTask?.cancel()
    castTickTask = nil
    castLoadGeneration &+= 1
    isCastLoading = false
    castTrackIndexes = [:]
    isCasting = false
    isBuffering = false
    pendingSeekTarget = nil
    globalPosition = position
    lastListenTick = Date()
    DebugLogCollector.shared.log("cast disconnected playing=\(isPlaying)")
    guard activeBook != nil, !trackStarts.isEmpty else { return }
    pause()
    currentTrackIndex = trackIndex(forGlobal: position)
    guard currentTrackIndex < trackStarts.count else { return }
    let offset = max(0, position - trackStarts[currentTrackIndex])
    prepareForTrackSwitch(keepsPlayingIntent: false)
    Task { await loadCurrentTrack(play: false, localOffset: offset, pauseOnFailure: false) }
  }

  /// Titel wechselt oder wird geschlossen.
  private func resetCastMedia() {
    sessionContentTypes = [:]
    guard isCasting else { return }
    castLoadGeneration &+= 1
    isCastLoading = false
    castTrackIndexes = [:]
    cast.stopMedia()
  }

  private func rememberContentTypes(_ session: ABSPlaySession) {
    for track in session.audioTracks ?? [] {
      if let type = track.mimeType { sessionContentTypes[track.index] = type }
    }
  }

  private func castGlobalPosition() -> Double? {
    guard !isCastLoading, pendingSeekTarget == nil, let local = cast.position,
      let index = cast.url.flatMap({ castTrackIndexes[$0] }), index < trackStarts.count
    else { return nil }
    return globalTime(trackIndex: index, localSeconds: local)
  }

  /// Hörzeit folgt der Position des Geräts: So zählt auch, was lief, während iOS die App angehalten hatte.
  private func accumulateCastListenTime() {
    guard isPlaying else {
      lastListenTick = Date()
      castListenPosition = globalPosition
      return
    }
    guard cast.isFresh, let position = castGlobalPosition() else { return }
    let now = Date()
    let heard = (position - castListenPosition) / Double(CastRules.speed(playbackRate))
    if heard > 0 {
      pendingListenSeconds += min(heard, now.timeIntervalSince(lastListenTick))
    }
    lastListenTick = now
    castListenPosition = position
  }

  private func castPlay() {
    if isCastLoading { return }
    if cast.hasMedia, !castTrackIndexes.isEmpty {
      cast.play()
    } else {
      startCastLoad(at: pendingSeekTarget ?? globalPosition)
    }
  }

  private func castSeek(to position: Double, trackIndex index: Int, offset: Double, generation: Int) {
    if index != currentTrackIndex {
      currentTrackIndex = index
      liveTranscription.notifyPlaybackTrackAdvanced()
    }
    accumulateCastListenTime()
    castListenPosition = position
    let playsIndex = cast.url.flatMap { castTrackIndexes[$0] }
    if !isCastLoading, cast.hasMedia, playsIndex == index {
      cast.seek(offset) { [weak self] ok in
        guard let self, generation == self.seekGeneration else { return }
        self.pendingSeekTarget = nil
        guard !ok, self.isCasting, !self.cast.isResuming else { return }
        if self.isPlaying { self.startCastLoad(at: position) } else { self.unloadCast() }
      }
    } else if isPlaying {
      startCastLoad(at: position)
    } else {
      // Pausiert in eine andere Datei: erst beim nächsten Play laden.
      unloadCast()
      pendingSeekTarget = nil
    }
  }

  private func unloadCast() {
    castLoadGeneration &+= 1
    isCastLoading = false
    castTrackIndexes = [:]
    cast.stopMedia()
  }

  private func startCastLoad(at position: Double) {
    castLoadGeneration &+= 1
    let generation = castLoadGeneration
    isCastLoading = true
    isBuffering = true
    castTrackIndexes = [:]
    globalPosition = position
    castListenPosition = position
    Task { await loadCast(at: position, generation: generation, isRetry: false) }
  }

  private func loadCast(at position: Double, generation: Int, isRetry: Bool) async {
    guard let client = apiClient, let book = activeBook, !tracks.isEmpty else {
      return castLoadFailed(generation, message: nil)
    }
    if playSessionId == nil {
      // Geladener Titel ohne Server-Session: Das Gerät braucht eine, um vom Server zu streamen.
      if let session = await startPlaySessionWithTimeout(
        client: client, itemId: book.id, episodeId: activePlaybackEpisodeId)
      {
        guard generation == castLoadGeneration, playSessionId == nil else {
          Task { try? await client.closePlaySession(sessionId: session.id) }
          return
        }
        playSessionId = session.id
        rememberContentTypes(session)
      }
    }
    guard generation == castLoadGeneration else { return }
    guard let sessionId = playSessionId else {
      return castLoadFailed(
        generation,
        message: String(localized: "Your server can’t be reached. A Chromecast plays directly from the server."))
    }
    let first = trackIndex(forGlobal: position)
    guard first < trackStarts.count else { return castLoadFailed(generation, message: nil) }
    let artwork = await client.coverURL(itemId: book.id)
    var list: [CastTrack] = []
    var indexes: [String: Int] = [:]
    for index in first..<min(tracks.count, first + CastRules.window) {
      guard
        let url = try? await client.publicStreamURL(sessionId: sessionId, trackIndex: tracks[index].index)
      else { continue }
      indexes[url.absoluteString] = index
      list.append(
        CastTrack(
          url: url, contentType: sessionContentTypes[tracks[index].index] ?? "audio/mpeg",
          title: book.displayTitle, artist: book.displayAuthors, artworkURL: artwork,
          duration: tracks[index].duration))
    }
    guard generation == castLoadGeneration else { return }
    if let url = list.first?.url,
      AbstandCertificateStore.usesSelfSigned(url) || !AbstandCustomHeadersStore.headers(for: url).isEmpty
    {
      return castLoadFailed(
        generation,
        message: String(
          localized: "A Chromecast can’t use servers with a self-signed certificate or custom headers."))
    }
    currentTrackIndex = first
    castTrackIndexes = indexes
    let rate = playbackRate
    cast.load(list, at: max(0, position - trackStarts[first]), play: isPlaying, rate: rate) { [weak self] ok in
      guard let self, generation == self.castLoadGeneration else { return }
      guard ok else {
        if isRetry || self.cast.isResuming {
          self.castLoadFailed(
            generation,
            message: String(
              localized: "The Chromecast couldn’t load this title. It must be able to reach your server itself."))
          return
        }
        // Einmal mit frischer Session: Die alte kann auf dem Server abgelaufen sein.
        self.playSessionId = nil
        Task { await self.loadCast(at: position, generation: generation, isRetry: true) }
        return
      }
      self.isCastLoading = false
      self.pendingSeekTarget = nil
      // Während des Ladens geändert: nachreichen.
      if !self.isPlaying { self.cast.pause() }
      if rate != self.playbackRate { self.cast.setRate(self.playbackRate) }
      self.lastListenTick = Date()
      self.updateNowPlaying()
    }
  }

  private func castLoadFailed(_ generation: Int, message: String?) {
    guard generation == castLoadGeneration else { return }
    unloadCast()
    isBuffering = false
    pendingSeekTarget = nil
    pause()
    if let message { onCastError?(message) }
  }

  private func castStatusDidChange() {
    guard isCasting, activeBook != nil, !isCastLoading, !castTrackIndexes.isEmpty else { return }
    if let index = cast.url.flatMap({ castTrackIndexes[$0] }), index != currentTrackIndex,
      pendingSeekTarget == nil
    {
      currentTrackIndex = index
      liveTranscription.notifyPlaybackTrackAdvanced()
    }
    isBuffering = cast.phase == .loading || cast.phase == .buffering
    switch cast.phase {
    case .playing where !cast.hasPendingCommands && !isPlaying:
      // Auf der Fernbedienung oder in einer anderen App gestartet.
      isPlaying = true
      lastListenTick = Date()
      castListenPosition = castGlobalPosition() ?? globalPosition
      resumeSleepTimerIfNeeded()
      updateNowPlaying()
    case .paused where !cast.hasPendingCommands && isPlaying:
      stopCastPlayback()
    case .finished:
      castWindowFinished()
    case .stopped, .failed:
      castStoppedByDevice()
    default:
      break
    }
    reconcileSleepTimerAfterBackground()
  }

  private func stopCastPlayback() {
    accumulateListenTime()
    if let g = castGlobalPosition() { globalPosition = g }
    isPlaying = false
    pauseSleepTimer()
    updateNowPlaying()
    Task { await flushSync(force: true) }
  }

  /// Alle geladenen Spuren sind durch: nächster Abschnitt oder Ende des Titels.
  private func castWindowFinished() {
    let last = castTrackIndexes.values.max() ?? currentTrackIndex
    guard last < trackStarts.count else { return }
    let end = trackStarts[last] + tracks[last].duration
    if isPlaying {
      let heard = max(0, end - castListenPosition) / Double(CastRules.speed(playbackRate))
      pendingListenSeconds += min(heard, Date().timeIntervalSince(lastListenTick))
      lastListenTick = Date()
    }
    castTrackIndexes = [:]
    guard last + 1 < tracks.count else {
      currentTrackIndex = last
      globalPosition = totalDuration
      castListenPosition = totalDuration
      updateChapterUI(global: globalPosition)
      pause()
      if activePlaybackEpisodeId == nil {
        onAudiobookPlaybackCompleted?()
      } else {
        onPodcastEpisodePlaybackCompleted?()
      }
      return
    }
    currentTrackIndex = last + 1
    globalPosition = trackStarts[last + 1]
    castListenPosition = globalPosition
    if isPlaying { startCastLoad(at: globalPosition) }
  }

  /// Von außen beendet oder ersetzt: pausiert stehen bleiben, das nächste Play lädt neu.
  private func castStoppedByDevice() {
    let last = castTrackIndexes.values.max() ?? currentTrackIndex
    if cast.phase == .stopped, isPlaying, last < trackStarts.count {
      // Titel lief zu Ende, während iOS die App angehalten hatte.
      let end = trackStarts[last] + tracks[last].duration
      let possible = Date().timeIntervalSince(lastListenTick) * Double(CastRules.speed(playbackRate))
      let remaining = end - castListenPosition
      if possible > 30, remaining <= possible { return castWindowFinished() }
    }
    castTrackIndexes = [:]
    if isPlaying { stopCastPlayback() }
  }
}
