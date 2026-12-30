import Combine
import Foundation
import Speech
import SwiftUI
import UIKit

enum PlayerLiveTranscriptionError: LocalizedError {
  case noActivePlayback
  case speechRecognitionDenied
  case localeNotSupported
  case modelDownloadFailed
  case conversionFailed
  case audioSourceUnavailable
  case downloadRequired
  case transcriptionProgressStalled

  var errorDescription: String? {
    switch self {
    case .noActivePlayback:
      return String(localized: "Nothing is playing.", comment: "Live transcript error")
    case .speechRecognitionDenied:
      return String(
        localized:
          "Speech recognition is not allowed. You can enable it in Settings → Privacy & Security → Speech Recognition.",
        comment: "Live transcript error")
    case .localeNotSupported:
      return String(
        localized:
          "Speech recognition is not available for this language on this device. Try setting the book language in Audiobookshelf or install the language in iOS Settings.",
        comment: "Live transcript error")
    case .modelDownloadFailed:
      return String(
        localized: "Could not download the speech model. Check your connection and try again.",
        comment: "Live transcript error")
    case .conversionFailed:
      return String(localized: "Audio could not be prepared for transcription.", comment: "Live transcript error")
    case .audioSourceUnavailable:
      return String(localized: "No audio source for transcription.", comment: "Live transcript error")
    case .downloadRequired:
      return String(
        localized: "Read along only works when the audiobook or podcast is fully downloaded.",
        comment: "Read along download required alert")
    case .transcriptionProgressStalled:
      return String(
        localized: "Transcription stopped making progress. Try again.",
        comment: "Live transcript error")
    }
  }

  /// Verständliche Meldung für jeden Fehler aus Start oder Texterzeugung.
  static func message(for error: Error) -> String {
    switch error {
    case PlayerTranscriptProducerError.audioUnavailable: Self.audioSourceUnavailable.localizedDescription
    case PlayerTranscriptProducerError.conversionFailed: Self.conversionFailed.localizedDescription
    case is PlayerTranscriptProducerError: Self.transcriptionProgressStalled.localizedDescription
    default: error.localizedDescription
    }
  }
}

/// Ein Wort (oder Leerzeichen) mit Zeitfenster für Highlight / Scroll.
struct PlayerTranscriptWord: Identifiable, Equatable {
  let id: String
  let text: String
  let globalStart: Double
  let globalEnd: Double

  var isWhitespaceOnly: Bool {
    text.allSatisfy(\.isWhitespace)
  }
}

/// Read Along im Player: zeigt das Transkript des laufenden Tracks. Es kommt aus einer Untertitel-Datei
/// oder aus dem gespeicherten Transkript; was davon fehlt, erzeugt `PlayerTranscriptLibrary` — derselbe
/// Weg wie bei der Vorproduktion (`PlayerTranscriptPrefetcher`), nur mit Vorrang und Live-Anzeige.
@MainActor
final class PlayerLiveTranscriptionController: ObservableObject {
  /// Liegt für die Abspielstelle Text vor?
  enum SpotState: Equatable {
    case ready
    /// Wird gerade erzeugt oder geladen.
    case loading
    /// Erkennung an dieser Stelle gescheitert — neuer Versuch über `retryCurrentSpot()`.
    case unavailable
  }

  static let preRollSeconds: Double = 4
  /// So weit darf die Wiedergabe vor dem Produktionsstand liegen, bevor neu aufgesetzt wird.
  static let productionFollowToleranceSeconds: Double = 30
  /// Nach einem Fehler einmal neu versuchen, danach stehen bleiben (kein Dauerlauf, der den Akku leert).
  static let productionRetryDelayNanoseconds: UInt64 = 2_000_000_000
  /// So weit von der gescheiterten Stelle entfernt wird von selbst wieder probiert.
  static let stalledRetryDistanceSeconds: Double = 120

  /// Nutzer hat Read-Along/Teleprompter eingeschaltet — steuert UI und Lebenszyklus.
  @Published private(set) var isTeleprompterModeActive = false
  @Published private(set) var isEnabled = false
  @Published private(set) var isPreparing = false
  /// Start/Stop läuft — Button blockieren, kein paralleler Toggle.
  @Published private(set) var isSessionBusy = false
  @Published private(set) var spotState: SpotState = .loading
  @Published private(set) var errorMessage: String?
  @Published private(set) var transcriptLines: [PlayerTranscriptLine] = [] {
    didSet {
      transcriptParagraphIndices = PlayerTranscriptParagraphs.paragraphIndices(for: transcriptLines)
      linesRevision &+= 1
    }
  }
  /// Zählt jede Änderung von `transcriptLines` — billiger Vergleich für die View.
  private(set) var linesRevision: UInt = 0
  /// Je Zeile ihr Absatz (`PlayerTranscriptParagraphs`) — der Teleprompter markiert ganze Absätze.
  private(set) var transcriptParagraphIndices: [Int] = []
  @Published private(set) var modelDownloadProgress: Double?
  /// `false` auf Geräten ohne `SpeechTranscriber` (z. B. iPhone 11).
  @Published private(set) var isReadAlongAvailable = SpeechTranscriber.isAvailable
  /// Wort-Lookup-Sheet wird am stabilen Vollplayer-Root präsentiert — nicht an der
  /// volatilen Teleprompter-View (Translation-Session crasht, wenn ihre Anker-View verschwindet).
  @Published var wordLookupSelection: PlayerTranscriptWordLookupSelection?

  /// Sprache der laufenden Transkription (für Wort-Übersetzung).
  var transcriptionLocale: Locale? { activeTrack?.locale }

  private struct ActiveTrack {
    let key: String
    /// Schlüssel der Transkriptdateien.
    let storageId: String
    let locale: Locale
    let trackIndex: Int
    let globalOffset: Double
    let duration: Double
    /// `nil`: Text kommt aus einer Untertitel-Datei — keine Erkennung, nichts speichern.
    let source: PlayerTranscriptTrackSource?
  }

  private var activeTrack: ActiveTrack?
  /// Transkript des aktiven Tracks (gespeichert + frisch erzeugt).
  private var trackCache: PlayerTranscriptTrackCache?
  /// Erkennungswörter des aktiven Tracks — der Teleprompter zeigt immer das Transkript,
  /// nie eBook-Text (eBook-Abgleich nur noch für die Sprung-Buttons, siehe `EbookReadAlong`).
  private var finalizedWords: [PlayerTranscriptWord] = []
  private let lineAccumulator = PlayerTranscriptLineAccumulator()
  /// Letztes Teleprompter-Layout für Reflow bei Schriftgrößenwechsel.
  private var teleprompterReflowFontSize: CGFloat = 0
  private var teleprompterReflowWidth: CGFloat = 0

  /// Je Session einmal bestimmt (Freigabe, Sprache und Modell geprüft).
  private var sessionLocale: Locale?
  private var isActivatingTrack = false
  private var productionTask: Task<Void, Never>?
  /// Nur der jüngste Lauf darf Zustand zurücksetzen; ein auslaufender Vorgänger nicht.
  private var productionRunId: UInt = 0
  /// Lokale Track-Sekunden, die der laufende Lauf schon erzeugt hat. `nil` = kein Lauf.
  private var productionRange: ClosedRange<Double>?
  /// Abspielstelle (lokale Track-Sekunde), bei der die Erkennung aufgegeben hat.
  private var stalledAt: Double?

  private weak var boundPlayer: PlaybackController?
  private var playerObservers: Set<AnyCancellable> = []
  private var isPlayerPlaying = false

  /// Laufender Start-Task — bei `disable()` abbrechen, damit kein Zombie-Session bleibt.
  private var enableTask: Task<Void, Never>?
  /// Wartet ggf. auf laufendes `stopSession()` — verhindert parallele SpeechAnalyzer.
  private var stopSessionTask: Task<Void, Never>?
  /// Inkrementiert bei jedem Start — Tasks ignorieren veraltete Generationen.
  private var sessionGeneration: UInt = 0
  /// Start-Absicht. `disable()` erhöht sie, damit `startTeleprompterMode` nach einem
  /// `await` nicht eine Session aufsetzt, die inzwischen beendet wurde.
  private var teleprompterIntentGeneration: UInt = 0

  // MARK: - Ein- und Ausschalten

  func refreshReadAlongAvailability() async {
    isReadAlongAvailable = await SpeechTranscriberAvailability.isSupported()
  }

  func toggle(player: PlaybackController) async {
    guard player.canStartReadAlong else { return }

    resetZombieTeleprompterModeIfNeeded()

    // Auch ein noch laufender Start zählt als „an“ — der Tap bricht ihn dann ab.
    if isTeleprompterModeActive || isEnabled || isSessionBusy {
      errorMessage = nil
      await disable()
      return
    }

    await startTeleprompterMode(player: player)
  }

  /// Steuer-UI: hängende Busy-Flags ohne laufenden Task zurücksetzen.
  func sanitizeInteractionStateForControls() {
    resetZombieTeleprompterModeIfNeeded()
    guard enableTask == nil else { return }
    if !isTeleprompterModeActive {
      isSessionBusy = false
      isPreparing = false
    }
  }

  /// UI-Modus an, Session nie gestartet — blockiert sonst jeden Neustart.
  private func resetZombieTeleprompterModeIfNeeded() {
    guard isTeleprompterModeActive, !isEnabled, !isSessionBusy, enableTask == nil else { return }
    finishTeleprompterMode()
  }

  /// Teleprompter-Modus einschalten: UI sofort, Session asynchron starten.
  /// Jedes Einschalten beginnt eine **neue** Session — vorheriger Modus, hängender Start und
  /// alter Analyzer werden vorher hart abgeräumt, statt den Aufruf still zu verwerfen.
  func startTeleprompterMode(player: PlaybackController) async {
    guard player.canStartReadAlong else { return }

    errorMessage = nil
    guard player.activeBook != nil else {
      errorMessage = PlayerLiveTranscriptionError.noActivePlayback.localizedDescription
      return
    }

    teleprompterIntentGeneration &+= 1
    let intent = teleprompterIntentGeneration

    // Modus und Busy sofort — nicht erst nach dem Teardown. Sonst ist
    // `isTeleprompterModeActive` während `await stopSession` kurz false, `playBook`
    // überspringt disable(), und `playbackDidStop` räumt die neue Session wieder weg.
    isTeleprompterModeActive = true
    isSessionBusy = true
    isPreparing = true
    applyTeleprompterSideEffects()

    await teardownForFreshStart()

    guard teleprompterIntentGeneration == intent else { return }
    guard player.activeBook != nil else {
      errorMessage = PlayerLiveTranscriptionError.noActivePlayback.localizedDescription
      await disable(resetError: false)
      return
    }

    sessionGeneration &+= 1
    let generation = sessionGeneration
    bind(player)
    isTeleprompterModeActive = true
    applyTeleprompterSideEffects()

    enableTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.runEnableSession(player: player, generation: generation)
    }
  }

  /// Alles aus einer eventuell noch laufenden Session beenden, damit der folgende Start auf
  /// leerem Zustand aufsetzt. `isTeleprompterModeActive` bleibt gesetzt — der Aufrufer will den
  /// Modus anlassen; ein kurzes false würde `playBook` den Disable-Guard überspringen lassen.
  private func teardownForFreshStart() async {
    sessionGeneration &+= 1

    enableTask?.cancel()
    let pendingEnable = enableTask
    enableTask = nil
    await pendingEnable?.value

    setSessionRunning(false)

    let pendingStop = stopSessionTask
    stopSessionTask = nil
    await pendingStop?.value

    await stopSession()
    resetTranscriptContent()
  }

  private func runEnableSession(player: PlaybackController, generation: UInt) async {
    isPreparing = true
    isSessionBusy = true
    defer {
      isPreparing = false
      isSessionBusy = false
      applyTeleprompterSideEffects()
    }

    do {
      player.syncGlobalPositionFromPlayer()
      try await activateCurrentTrack(player: player, generation: generation)

      try Task.checkCancellation()
      guard sessionIsCurrent(generation) else { throw CancellationError() }
      setSessionRunning(true)
      // Start erfolgreich abgeschlossen — kein hängender Task mehr für Recovery-Prüfungen.
      enableTask = nil
    } catch {
      guard sessionGeneration == generation else { return }
      // Kein `disable()` hier: das wartet auf genau diesen Task (Deadlock).
      if !Task.isCancelled, !AbstandErrorFilter.isBenignCancellation(error) {
        errorMessage = PlayerLiveTranscriptionError.message(for: error)
      }
      sessionGeneration &+= 1
      finishTeleprompterMode()
      await stopSession()
      enableTask = nil
    }
  }

  /// Fehlerkarte manuell verworfen (z. B. anderes Panel geöffnet, View verlassen) — Session bereits beendet.
  func dismissError() {
    errorMessage = nil
  }

  /// Modus beenden und Session vollständig stoppen (idempotent).
  func disable(resetError: Bool = true) async {
    teleprompterIntentGeneration &+= 1
    if resetError {
      errorMessage = nil
    }
    enableTask?.cancel()
    let pendingEnable = enableTask
    enableTask = nil
    await pendingEnable?.value

    sessionGeneration &+= 1
    finishTeleprompterMode()

    // Alten Stop-Lauf abwarten — zwei überlappende `stopSession()` räumen sich sonst
    // gegenseitig den Zustand unter den Füßen weg.
    let pendingStop = stopSessionTask
    let stopTask = Task { @MainActor [weak self] in
      await pendingStop?.value
      await self?.stopSession()
    }
    stopSessionTask = stopTask
    await stopTask.value
    if stopSessionTask == stopTask {
      stopSessionTask = nil
    }
    isSessionBusy = false
  }

  /// Modus-Flags zurücksetzen (ohne async Stop — nur intern).
  private func finishTeleprompterMode() {
    isTeleprompterModeActive = false
    setSessionRunning(false)
    isPreparing = false
    isSessionBusy = false
    playerObservers = []
    applyTeleprompterSideEffects()
    resetTranscriptContent()
    modelDownloadProgress = nil
  }

  func playbackDidStop() {
    let intentAtStop = teleprompterIntentGeneration
    Task { @MainActor in
      // Veralteter Stop darf einen neueren Start nicht mehr abwürgen.
      guard self.teleprompterIntentGeneration == intentAtStop else { return }
      guard self.isTeleprompterModeActive else { return }
      await self.disable()
    }
  }

  private func failSession(message: String, generation: UInt) async {
    guard sessionIsCurrent(generation) else { return }
    errorMessage = message
    await disable(resetError: false)
  }

  private func sessionIsCurrent(_ generation: UInt) -> Bool {
    isTeleprompterModeActive && sessionGeneration == generation
  }

  private func setSessionRunning(_ running: Bool) {
    guard isEnabled != running else { return }
    isEnabled = running
    applyTeleprompterSideEffects()
  }

  private func bind(_ player: PlaybackController) {
    boundPlayer = player
    isPlayerPlaying = player.isPlaying
    // `@Published` meldet im `willSet` — deshalb den gelieferten Wert merken, nicht nachlesen.
    playerObservers = [
      player.$isPlaying.removeDuplicates().sink { [weak self] playing in
        self?.isPlayerPlaying = playing
        self?.applyTeleprompterSideEffects()
      },
      // In der Pause kommt kein Tick — ein Sprung muss den Text trotzdem holen.
      player.seekDidOccur.sink { [weak self] in
        self?.notifyPlaybackTrackAdvanced()
      },
    ]
  }

  private func applyTeleprompterSideEffects() {
    // Nur beim Hören (oder Vorbereiten) wach bleiben — in der Pause darf das Display ausgehen.
    UIApplication.shared.isIdleTimerDisabled = isTeleprompterModeActive && (isPlayerPlaying || isPreparing)
    // Hohe Tick-Rate erst bei laufender Session — nicht während Modell-Download/Vorbereitung.
    boundPlayer?.setReadAlongHighFrequencyTicks(isTeleprompterModeActive && isEnabled)
  }

  // MARK: - Track aktivieren

  /// Text des laufenden Tracks bereitstellen: Untertitel-Datei, sonst gespeichertes Transkript;
  /// was ab der Abspielstelle fehlt, wird erzeugt.
  private func activateCurrentTrack(player: PlaybackController, generation: UInt) async throws {
    // Alten Lauf erst abwarten: er sichert noch und gehört zum alten Track.
    await stopProduction()
    guard sessionIsCurrent(generation) else { return }
    guard player.activeBook != nil, let storageId = player.transcriptionStorageId else {
      throw PlayerLiveTranscriptionError.noActivePlayback
    }
    let key = player.transcriptionTrackKey

    if player.currentSubtitleSource != nil {
      let words = await player.loadCurrentSubtitleWords()
      guard sessionIsCurrent(generation), player.transcriptionTrackKey == key else { return }
      if !words.isEmpty, let position = player.currentTranscriptionTrackPosition {
        let duration = player.currentTranscriptionTrackDuration
        let locale =
          SubtitleMatcher.languageCode(player.preferredTranscriptionLanguageTag)
          .map(Locale.init(identifier:)) ?? Locale.current
        activeTrack = ActiveTrack(
          key: key, storageId: storageId, locale: locale, trackIndex: position.index,
          globalOffset: position.offset, duration: duration, source: nil)
        show(
          PlayerTranscriptTrackCache(
            localeIdentifier: locale.identifier(.bcp47), trackIndex: position.index,
            segments: [.init(start: 0, end: max(duration, words.last?.e ?? 0) + 1, words: words)]))
        return
      }
    }

    guard isReadAlongAvailable, player.isReadAlongDownloadReady else {
      throw PlayerLiveTranscriptionError.downloadRequired
    }
    let locale = try await preparedSpeechLocale(player: player)
    guard sessionIsCurrent(generation), player.transcriptionTrackKey == key else { return }
    guard let source = player.currentTranscriptionSource else {
      throw PlayerLiveTranscriptionError.audioSourceUnavailable
    }
    let loaded = await PlayerTranscriptLibrary.cache(
      bookId: storageId, trackIndex: source.trackIndex, locale: locale)
    guard sessionIsCurrent(generation), player.transcriptionTrackKey == key else { return }
    // Alter Stand (unverfeinerte Wortanfänge) nur, wenn er den Track ganz abdeckt — dann wird nichts
    // produziert und die Anzeige-Heuristik greift. Mit Lücken gleich frisch beginnen, statt alte und
    // neue Wörter zu mischen.
    let usable = loaded.flatMap { cache in
      cache.isOnsetRefined || cache.firstUncoveredTime(from: 0, duration: source.duration) == nil ? cache : nil
    }
    activeTrack = ActiveTrack(
      key: key, storageId: storageId, locale: locale, trackIndex: source.trackIndex,
      globalOffset: source.globalOffset, duration: source.duration, source: source)
    show(
      usable
        ?? PlayerTranscriptTrackCache(
          localeIdentifier: locale.identifier(.bcp47), trackIndex: source.trackIndex))
    produceAroundPlaybackIfNeeded(player: player)
  }

  /// Transkript übernehmen und anzeigen (lokale Track-Zeit → globale Hörbuchzeit).
  private func show(_ cache: PlayerTranscriptTrackCache) {
    guard let track = activeTrack else { return }
    trackCache = cache
    let words = cache.allWords.map { Self.displayWord($0.t, start: $0.s, end: $0.e, offset: track.globalOffset) }
    // Verfeinerte Transkripte tragen schon die akustischen Einsätze. Nur alte Stände (Version 2)
    // bekommen beim Anzeigen die Heuristik für in Pausen vorgezogene Wortanfänge.
    finalizedWords = cache.isOnsetRefined ? words : ReadAlongWordTiming.corrected(words)
    lineAccumulator.rebuildLines(
      from: finalizedWords, maxCharactersPerLine: lineAccumulator.maxCharactersPerLine)
    publishWords()
  }

  /// IDs vergibt der Zeilenumbruch (`PlayerTranscriptLineAccumulator`).
  private static func displayWord(
    _ text: String, start: Double, end: Double, offset: Double
  ) -> PlayerTranscriptWord {
    PlayerTranscriptWord(
      id: "", text: text + " ", globalStart: offset + start, globalEnd: offset + max(start, end))
  }

  // MARK: - Wiedergabe folgen

  func handlePlaybackTick(player: PlaybackController) {
    guard isTeleprompterModeActive, isEnabled else { return }
    followPlaybackPosition(player: player)
    // Keine Veröffentlichung pro Tick (12,5 Hz): der Teleprompter leitet seine Position selbst aus
    // der Zeit ab, und jede Meldung schlüge als `objectWillChange` auf den ganzen Player durch.
    refreshSpotState()
  }

  /// Bei Track-Wechsel und Sprung: nicht auf den nächsten Tick warten.
  func notifyPlaybackTrackAdvanced() {
    guard isTeleprompterModeActive, isEnabled, let player = boundPlayer else { return }
    followPlaybackPosition(player: player)
    refreshSpotState()
  }

  /// „Try again“ an einer Stelle, an der die Erkennung aufgegeben hat.
  func retryCurrentSpot() {
    stalledAt = nil
    guard isEnabled, let player = boundPlayer else { return }
    followPlaybackPosition(player: player)
    refreshSpotState()
  }

  /// Track-Wechsel und Sprünge: Text an der neuen Stelle bereitstellen.
  private func followPlaybackPosition(player: PlaybackController) {
    guard player.transcriptionTrackKey != activeTrack?.key else {
      produceAroundPlaybackIfNeeded(player: player)
      return
    }
    // Der Tick feuert mehrmals pro Sekunde; `activeTrack` steht erst nach dem `await`.
    guard !isActivatingTrack else { return }
    isActivatingTrack = true
    let generation = sessionGeneration
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isActivatingTrack = false }
      guard self.sessionIsCurrent(generation) else { return }
      do {
        try await self.activateCurrentTrack(player: player, generation: generation)
      } catch {
        guard !AbstandErrorFilter.isBenignCancellation(error) else { return }
        await self.failSession(
          message: PlayerLiveTranscriptionError.message(for: error), generation: generation)
      }
    }
  }

  private func localPlaybackTime(player: PlaybackController, track: ActiveTrack) -> Double {
    max(0, player.liveGlobalPlaybackPosition - track.globalOffset)
  }

  /// Fehlt der Text an der Abspielstelle und läuft noch niemand darauf zu: erzeugen.
  private func produceAroundPlaybackIfNeeded(player: PlaybackController) {
    guard let track = activeTrack, let source = track.source, let cache = trackCache else { return }
    let local = localPlaybackTime(player: player, track: track)
    // Beim ersten Lauf auch dann, wenn nur später etwas fehlt; sonst genügt die Stelle selbst.
    let from = max(0, local - Self.preRollSeconds)
    guard cache.firstUncoveredTime(from: from, duration: track.duration) != nil else { return }
    if let range = productionRange {
      if cache.covers(local) { return }
      if local >= range.lowerBound - 1, local <= range.upperBound + Self.productionFollowToleranceSeconds { return }
    }
    if let stalledAt, abs(local - stalledAt) < Self.stalledRetryDistanceSeconds { return }
    stalledAt = nil
    startProduction(track: track, source: source, from: from)
  }

  private func refreshSpotState() {
    let state = currentSpotState()
    if state != spotState { spotState = state }
  }

  private func currentSpotState() -> SpotState {
    guard isTeleprompterModeActive, let player = boundPlayer, let track = activeTrack, let cache = trackCache,
      player.transcriptionTrackKey == track.key
    else { return .loading }
    let local = localPlaybackTime(player: player, track: track)
    // Die letzte Sekunde eines Tracks zählt nie als Lücke (`firstUncoveredTime`).
    let covered =
      productionRange?.contains(local) == true || cache.covers(local)
      || cache.firstUncoveredTime(from: local, duration: track.duration) == nil
    if covered {
      // Lauf hat noch kein Wort geliefert (Musik am Anfang): weiter als „lädt“ zeigen.
      return transcriptLines.isEmpty && productionRange != nil ? .loading : .ready
    }
    return stalledAt == nil ? .loading : .unavailable
  }

  // MARK: - Fehlenden Text erzeugen

  private func startProduction(track: ActiveTrack, source: PlayerTranscriptTrackSource, from: Double) {
    productionRunId &+= 1
    let runId = productionRunId
    let generation = sessionGeneration
    let previous = productionTask
    previous?.cancel()
    productionRange = from...from
    productionTask = Task { @MainActor [weak self] in
      // Hintergrund-Vorproduktion pausiert, solange der Teleprompter selbst produziert.
      PlayerTranscriptLibrary.beginPriorityWork()
      defer { PlayerTranscriptLibrary.endPriorityWork() }
      await previous?.value
      await self?.produce(track: track, source: source, from: from, runId: runId, generation: generation)
    }
  }

  /// Ab `from` alle Lücken des Tracks füllen, der Reihe nach bis zum Track-Ende.
  private func produce(
    track: ActiveTrack, source: PlayerTranscriptTrackSource, from: Double, runId: UInt, generation: UInt
  ) async {
    func isCurrent() -> Bool {
      !Task.isCancelled && productionRunId == runId && sessionIsCurrent(generation)
    }
    defer {
      if productionRunId == runId {
        productionRange = nil
        refreshSpotState()
      }
    }

    var cursor = from
    var lastFilledGapStart: Double?
    var failedAt: Double?
    while isCurrent() {
      await adoptStoredTranscript(track: track, from: cursor)
      guard isCurrent(), let cache = trackCache,
        let gapStart = cache.firstUncoveredTime(from: cursor, duration: track.duration)
      else { break }
      // Gefüllt, aber wieder offen: nicht endlos dieselbe Stelle erkennen.
      if let lastFilledGapStart, gapStart <= lastFilledGapStart + 0.5 {
        giveUp(error: PlayerLiveTranscriptionError.transcriptionProgressStalled, track: track, generation: generation)
        return
      }
      let gapEnd = cache.nextCoveredStart(after: gapStart)
      let window = PlayerTranscriptRunWindow(gapStart: gapStart, gapEnd: gapEnd)
      productionRange = min(from, gapStart)...gapStart
      do {
        cursor = try await PlayerTranscriptLibrary.fillGap(
          bookId: track.storageId, source: source, locale: track.locale,
          gapStart: gapStart, gapEnd: gapEnd, priority: .userInitiated,
          isCurrent: isCurrent,
          onBatch: { [weak self] batch in
            guard let self, self.sessionIsCurrent(generation), self.activeTrack?.key == track.key else {
              throw CancellationError()
            }
            // Erst anzeigen, dann prüfen: auch der letzte Batch eines überholten Laufs wird gespeichert.
            self.appendProducedWords(batch.words.filter { window.keeps(start: $0.start) }, track: track)
            guard self.productionRunId == runId, let range = self.productionRange else {
              throw CancellationError()
            }
            self.productionRange = range.lowerBound...max(range.upperBound, batch.processedThrough)
            self.refreshSpotState()
          },
          onSaved: { [weak self] segment in
            guard let self, self.activeTrack?.key == track.key else { return }
            self.trackCache?.insert(segment: segment)
          }
        )
        lastFilledGapStart = gapStart
      } catch {
        guard isCurrent() else { return }
        DebugLogCollector.shared.log("readAlong production failed at \(gapStart): \(error.localizedDescription)")
        // Zweimal ohne nennenswerten Fortschritt dazwischen: aufgeben.
        if let failedAt, gapStart < failedAt + 60 {
          giveUp(error: error, track: track, generation: generation)
          return
        }
        failedAt = gapStart
        cursor = gapStart
        try? await Task.sleep(nanoseconds: Self.productionRetryDelayNanoseconds)
      }
    }
    guard isCurrent(), transcriptLines.isEmpty else { return }
    // Durchgelaufen ohne ein einziges Wort — sonst bliebe die Karte leer.
    failSessionLater(
      message: PlayerLiveTranscriptionError.transcriptionProgressStalled.localizedDescription,
      generation: generation)
  }

  /// Hat die Vorproduktion inzwischen mehr gespeichert als angezeigt wird, deren Stand übernehmen.
  private func adoptStoredTranscript(track: ActiveTrack, from: Double) async {
    guard
      let stored = await PlayerTranscriptLibrary.cache(
        bookId: track.storageId, trackIndex: track.trackIndex, locale: track.locale),
      stored.isOnsetRefined, let shown = trackCache, activeTrack?.key == track.key,
      let shownEnd = shown.firstUncoveredTime(from: from, duration: track.duration)
    else { return }
    let storedEnd = stored.firstUncoveredTime(from: from, duration: track.duration) ?? .infinity
    if storedEnd > shownEnd + 1 { show(stored) }
  }

  /// Zweimal gescheitert: stehen bleiben. Ohne jeden Text endet die Session mit der Meldung; sonst
  /// bleibt der vorhandene Text nutzbar und nur die fehlende Stelle bietet „Try again“ an.
  private func giveUp(error: Error, track: ActiveTrack, generation: UInt) {
    guard !transcriptLines.isEmpty else {
      failSessionLater(message: PlayerLiveTranscriptionError.message(for: error), generation: generation)
      return
    }
    stalledAt = boundPlayer.map { localPlaybackTime(player: $0, track: track) } ?? 0
  }

  /// Nicht im Produktionslauf abwarten: `disable()` wartet auf genau diesen Task (Selbst-Deadlock).
  private func failSessionLater(message: String, generation: UInt) {
    Task { @MainActor [weak self] in
      await self?.failSession(message: message, generation: generation)
    }
  }

  /// Frisch produzierte Wörter anhängen (Normalfall: zeitlich hinter allem Bisherigen).
  private func appendProducedWords(_ words: [PlayerTranscriptProducedWord], track: ActiveTrack) {
    // Frisch produzierte Wörter sind verfeinert (`SpeechOnsetRefiner`) — keine Anzeige-Heuristik.
    let mapped = words.map { Self.displayWord($0.text, start: $0.start, end: $0.end, offset: track.globalOffset) }
    guard let firstStart = mapped.first?.globalStart else { return }
    if firstStart > finalizedWords.last?.globalStart ?? -1 {
      finalizedWords.append(contentsOf: mapped)
      lineAccumulator.appendFinalizedWords(mapped)
    } else {
      // Es gibt schon ein späteres Segment (z. B. früher gehörtes Kapitelende): einsortieren und nur
      // ab der betroffenen Zeile neu umbrechen.
      let earliest = mapped.lazy.map(\.globalStart).min() ?? firstStart
      let insertion = Self.firstIndex(in: finalizedWords, startingAfter: earliest)
      finalizedWords = Self.mergedByTime(existing: finalizedWords, from: insertion, adding: mapped)
      lineAccumulator.rebuildLines(from: finalizedWords, unchangedPrefix: insertion)
    }
    publishWords()
  }

  /// Erster Index mit `globalStart > time` (Wörter sind nach Startzeit sortiert).
  private static func firstIndex(in words: [PlayerTranscriptWord], startingAfter time: Double) -> Int {
    var low = 0
    var high = words.count
    while low < high {
      let mid = (low + high) / 2
      if words[mid].globalStart <= time { low = mid + 1 } else { high = mid }
    }
    return low
  }

  /// `existing[from...]` und `adding` nach Startzeit mischen (bei gleicher Zeit Bestehendes zuerst,
  /// wie eine stabile Sortierung) und Wörter im selben Zeitfenster nur einmal behalten. Der Teil vor
  /// `from` bleibt unverändert.
  private static func mergedByTime(
    existing: [PlayerTranscriptWord], from start: Int, adding: [PlayerTranscriptWord]
  ) -> [PlayerTranscriptWord] {
    let added = adding.sorted { $0.globalStart < $1.globalStart }
    var out = Array(existing[..<start])
    out.reserveCapacity(existing.count + added.count)
    func append(_ word: PlayerTranscriptWord) {
      if let last = out.last, abs(last.globalStart - word.globalStart) < 0.05, last.text == word.text {
        return
      }
      out.append(word)
    }
    var i = start
    var j = 0
    while i < existing.count || j < added.count {
      if j >= added.count || (i < existing.count && existing[i].globalStart <= added[j].globalStart) {
        append(existing[i])
        i += 1
      } else {
        append(added[j])
        j += 1
      }
    }
    return out
  }

  // MARK: - Beenden

  private func stopProduction() async {
    productionRunId &+= 1
    let task = productionTask
    productionTask = nil
    productionRange = nil
    stalledAt = nil
    task?.cancel()
    await task?.value
  }

  /// Produktion stoppen; der bisher erzeugte Stand wird dabei gesichert.
  private func stopSession() async {
    await stopProduction()
    trackCache = nil
    activeTrack = nil
    sessionLocale = nil
  }

  // MARK: - Berechtigung

  /// `SpeechAnalyzer` nutzt dieselbe Nutzerfreigabe wie `SFSpeechRecognizer`.
  private func ensureSpeechRecognitionAuthorized() async throws {
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized:
      return
    case .notDetermined:
      let status = await withCheckedContinuation { continuation in
        SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
      }
      guard status == .authorized else {
        throw PlayerLiveTranscriptionError.speechRecognitionDenied
      }
    case .denied, .restricted:
      throw PlayerLiveTranscriptionError.speechRecognitionDenied
    @unknown default:
      throw PlayerLiveTranscriptionError.speechRecognitionDenied
    }
  }

  /// Freigabe, Sprache und Modell für die Erkennung. Nur in der Sprache des Buchs: in einer anderen
  /// käme unbrauchbarer Text heraus, der auch noch gespeichert würde.
  private func preparedSpeechLocale(player: PlaybackController) async throws -> Locale {
    if let sessionLocale { return sessionLocale }
    let generation = sessionGeneration
    try await ensureSpeechRecognitionAuthorized()
    let resolution = try await SpeechTranscriptionLocaleResolver.resolve(
      preferredLanguageTag: player.preferredTranscriptionLanguageTag)
    guard !resolution.usedFallback else { throw PlayerLiveTranscriptionError.localeNotSupported }
    try await ensureSpeechModel(locale: resolution.locale)
    if sessionIsCurrent(generation) { sessionLocale = resolution.locale }
    return resolution.locale
  }

  private func ensureSpeechModel(locale: Locale) async throws {
    let supported = await SpeechTranscriber.supportedLocales
    guard let installLocale = SpeechTranscriptionLocaleResolver.matchLocale(locale, in: supported)
    else {
      throw PlayerLiveTranscriptionError.localeNotSupported
    }
    let installed = await SpeechTranscriber.installedLocales
    if SpeechTranscriptionLocaleResolver.isInstalled(installLocale, in: installed) {
      return
    }

    // Gleiche Konfiguration wie der Producer — das Modell wird für genau diese Nutzung geladen.
    let installerModule = SpeechTranscriber(
      locale: installLocale,
      transcriptionOptions: [],
      reportingOptions: [],
      attributeOptions: [.audioTimeRange]
    )
    guard let downloader = try await AssetInventory.assetInstallationRequest(supporting: [installerModule])
    else {
      throw PlayerLiveTranscriptionError.modelDownloadFailed
    }

    modelDownloadProgress = 0
    let progress = downloader.progress
    let progressTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        self?.modelDownloadProgress = progress.fractionCompleted
        try? await Task.sleep(nanoseconds: 200_000_000)
      }
    }
    defer {
      progressTask.cancel()
      modelDownloadProgress = nil
    }
    try await downloader.downloadAndInstall()
  }

  // MARK: - Anzeige

  private func resetTranscriptContent() {
    finalizedWords = []
    lineAccumulator.reset()
    transcriptLines = []
    spotState = .loading
    teleprompterReflowFontSize = 0
    teleprompterReflowWidth = 0
  }

  /// Die Views lesen ausschließlich `transcriptLines`, nie das Wort-Array.
  private func publishWords() {
    transcriptLines = finalizedWords.isEmpty ? [] : lineAccumulator.publishedLines()
    refreshSpotState()
  }

  /// Zeilenumbruch an Display-Breite und Schriftgröße anpassen; bestehende Zeilen neu umbrechen.
  func updateTeleprompterContentWidth(
    _ width: CGFloat,
    layout: PlayerTeleprompterLayout = PlayerTeleprompterMetrics.defaultLayout
  ) {
    let limit = PlayerTeleprompterMetrics.characterLimit(forContentWidth: width, layout: layout)
    let layoutChanged = abs(teleprompterReflowFontSize - layout.fontSize) > 0.01
      || abs(teleprompterReflowWidth - width) > 0.01
    let limitChanged = lineAccumulator.maxCharactersPerLine != limit
    guard layoutChanged || limitChanged else { return }

    teleprompterReflowFontSize = layout.fontSize
    teleprompterReflowWidth = width

    if finalizedWords.isEmpty {
      lineAccumulator.maxCharactersPerLine = limit
      return
    }
    lineAccumulator.rebuildLines(from: finalizedWords, maxCharactersPerLine: limit)
    publishWords()
  }

  /// Aktives Wort samt Zeilenindex: in der aktiven Zeile das letzte Wort mit Start ≤ `globalTime`.
  /// In Pausen zwischen Wörtern (und nach dem Zeilenende bis zur nächsten Zeile) bleibt es aktiv —
  /// die Markierung darf dort nicht verschwinden oder springen. Binärsuche über die Zeilen, die
  /// Wörter einer Zeile sind wenige.
  func activeWordHit(at globalTime: Double) -> (lineIndex: Int, word: PlayerTranscriptWord)? {
    let lines = transcriptLines
    guard !lines.isEmpty else { return nil }
    let idx = activeLineIndex(in: lines, at: globalTime)
    let line = lines[idx]
    guard globalTime >= line.globalStart else { return nil }
    guard let word = activeWord(in: line, at: globalTime) else { return nil }
    return (idx, word)
  }

  private func activeWord(in line: PlayerTranscriptLine, at globalTime: Double) -> PlayerTranscriptWord? {
    line.words.last { !$0.isWhitespaceOnly && $0.globalStart <= globalTime }
  }

  func activeLineIndex(at globalTime: Double) -> Int {
    activeLineIndex(in: transcriptLines, at: globalTime)
  }

  /// Fortlaufende Zeilenposition für das Scrollen (Ganzzahl = Zeile steht mittig).
  /// Zeilengebunden: siehe `ReadAlongLinePosition`.
  func fractionalActiveLinePosition(at globalTime: Double) -> Double {
    let lines = transcriptLines
    guard !lines.isEmpty else { return 0 }
    return ReadAlongLinePosition.position(
      lineCount: lines.count,
      start: { lines[$0].globalStart },
      end: { lines[$0].globalEnd },
      activeIndex: activeLineIndex(in: lines, at: globalTime),
      at: globalTime
    )
  }

  /// Letzte Zeile, die nicht nach `globalTime` beginnt. Zeilen sind zeitlich sortiert
  /// (Rücksprünge ankern das Transkript neu), deshalb genügt eine Binärsuche — eine
  /// lineare Suche würde bei 60 fps mit der Transkriptlänge immer teurer.
  private func activeLineIndex(in lines: [PlayerTranscriptLine], at globalTime: Double) -> Int {
    guard !lines.isEmpty else { return 0 }
    var low = 0
    var high = lines.count - 1
    var candidate = 0
    while low <= high {
      let mid = low + (high - low) / 2
      if lines[mid].globalStart <= globalTime {
        candidate = mid
        low = mid + 1
      } else {
        high = mid - 1
      }
    }
    return candidate
  }
}

// MARK: - Zeilengebundene Scroll-Position

/// Scroll-Position des Teleprompters aus der Wiedergabezeit (identisch auf Android).
///
/// Sei `i` die letzte Zeile mit `start_i ≤ t`. Die Position ist exakt `i`, solange die Zeile
/// gesprochen wird — auch in Pausen nach ihrem Ende. Nur um jeden Zeilenstart `s_k` (k ≥ 1)
/// gleitet sie im Fenster `[s_k − h_k, s_k + h_k]` per Smoothstep von `k − 1` nach `k`
/// (bei `t = s_k` genau `k − 0,5`). `h_k = min(τ/2, (s_k − s_{k−1})/2, (s_{k+1} − s_k)/2)`,
/// damit sich Fenster eng liegender Zeilen nie überlappen — die Funktion bleibt stetig und
/// monoton. Hinter dem Ende der letzten Zeile (Transkript hinkt der Wiedergabe hinterher)
/// scrollt sie nach `endHoldSeconds` linear in den leeren Bereich.
///
/// `s_k` ist dabei der Anzeige-Start `displayStart(k)`: Beginnt eine Zeile erst nach dem Ende der
/// vorigen (Sprechpause), liegt ihr Start `pauseOnsetDelaySeconds` hinter dem Wortanfang.
enum ReadAlongLinePosition {
  /// Übergangsdauer τ zwischen zwei Zeilen (s).
  static let transitionSeconds: Double = 0.3
  /// Wortanfänge nach Sprechpausen legt der Refiner `SpeechOnsetRefiner.leadSeconds` (10 ms) vor
  /// den Anfang des ersten Hüllkurvenfensters über der Schwelle. Für den Zeilenwechsel wird dieser
  /// Vorlauf zurückgenommen: Die Zeile wechselt am Fensteranfang, nie nach dem Einsatz. Gemessen
  /// (Gerät DE 126 Tracks, EN echt, Synthetik mit exakten Phrasenanfängen): „Fenster korrekt"
  /// +0,6…+0,7 Pp gegen alle Wahrheiten, Synthetik bestes bei 10 ms (15 ms schon schlechter),
  /// Zeilenwechsel ±0,15 s unverändert. Nur die Scroll-Position — Wortmarkierung unverändert;
  /// wirkt auch auf bereits gespeicherte Transkripte.
  static let pauseOnsetDelaySeconds: Double = 0.01
  /// So lange bleibt die letzte Zeile nach ihrem Ende noch stehen (s).
  static let endHoldSeconds: Double = 0.25
  /// Mindest-Zeilendauer für das Weiterscrollen hinter der letzten Zeile (s).
  static let endMinimumSpan: Double = 0.35
  /// Höchstens so viele Zeilen in den leeren Bereich hinter der letzten Zeile scrollen.
  static let endMaximumOvershoot: Double = 3.5

  /// `activeIndex` = letzte Zeile mit rohem Start `start(i) ≤ t` (Binärsuche des Aufrufers).
  static func position(
    lineCount: Int,
    start rawStart: (Int) -> Double,
    end: (Int) -> Double,
    activeIndex: Int,
    at t: Double
  ) -> Double {
    guard lineCount > 0 else { return 0 }
    func start(_ k: Int) -> Double {
      displayStart(k, lineCount: lineCount, start: rawStart, end: end)
    }
    if t <= start(0) { return 0 }
    let lastIdx = lineCount - 1
    let lastLineEnd = end(lastIdx)
    // Anzeige-Starts liegen höchstens einen Vorlauf hinter den rohen: Zeile `i` kann für die
    // Anzeige noch nicht begonnen haben, dann ist es die vorige.
    var i = min(max(0, activeIndex), lastIdx)
    if i > 0, t < start(i) { i -= 1 }

    // Übergang in die nächste Zeile (erste Hälfte des Fensters um s_{i+1}).
    if i < lastIdx {
      let h = halfWindow(boundary: i + 1, lineCount: lineCount, start: start)
      let windowStart = start(i + 1) - h
      if t >= windowStart {
        return Double(i) + smoothFraction(t - windowStart, width: 2 * h)
      }
    }
    // Ausklang des Übergangs aus der vorigen Zeile (zweite Hälfte des Fensters um s_i).
    var holdUntil = start(i)
    if i >= 1 {
      let h = halfWindow(boundary: i, lineCount: lineCount, start: start)
      let windowStart = start(i) - h
      holdUntil = start(i) + h
      if t < holdUntil {
        return Double(i - 1) + smoothFraction(t - windowStart, width: 2 * h)
      }
    }
    // Hinter der letzten Zeile: kurz stehen bleiben, dann in den leeren Bereich scrollen.
    if i == lastIdx {
      let endStart = max(lastLineEnd, holdUntil) + endHoldSeconds
      if t > endStart {
        let span = max(endMinimumSpan, lastLineEnd - rawStart(lastIdx))
        return Double(lastIdx) + min(endMaximumOvershoot, (t - endStart) / span)
      }
    }
    return Double(i)
  }

  /// Anzeige-Start der Zeile `k`: nach einer Sprechpause (Start hinter dem Ende der Vorzeile)
  /// `pauseOnsetDelaySeconds` später, höchstens bis zum Start der Folgezeile — so bleiben die
  /// Starts aufsteigend und die Position stetig und monoton. Sonst der rohe Start.
  static func displayStart(
    _ k: Int,
    lineCount: Int,
    start: (Int) -> Double,
    end: (Int) -> Double
  ) -> Double {
    let raw = start(k)
    guard k >= 1, raw > end(k - 1) else { return raw }
    var shifted = raw + pauseOnsetDelaySeconds
    if k + 1 < lineCount { shifted = min(shifted, start(k + 1)) }
    return max(raw, shifted)
  }

  /// Halbe Fensterbreite um den Start von Zeile `k` (k ≥ 1), an die Nachbarabstände geklemmt.
  static func halfWindow(boundary k: Int, lineCount: Int, start: (Int) -> Double) -> Double {
    var h = transitionSeconds / 2
    h = min(h, max(0, start(k) - start(k - 1)) / 2)
    if k + 1 < lineCount {
      h = min(h, max(0, start(k + 1) - start(k)) / 2)
    }
    return h
  }

  /// Smoothstep 3x² − 2x³ über `[0, width]`; Breite 0 = harter Schritt.
  static func smoothFraction(_ elapsed: Double, width: Double) -> Double {
    guard width > 0 else { return elapsed >= 0 ? 1 : 0 }
    let x = min(1, max(0, elapsed / width))
    return x * x * (3 - 2 * x)
  }
}
