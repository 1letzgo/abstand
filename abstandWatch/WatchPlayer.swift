import AVFoundation
import Combine
import MediaPlayer
import Observation

/// Spielt Titel von der Uhr selbst, auch bei gesenktem Arm und ohne iPhone.
@MainActor
@Observable
final class WatchPlayer {
  private static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
  private static let rateKey = "abstand_watch_rate"
  private static let recordSeconds = 10.0
  private static let reportSeconds = 60.0
  /// So viele Dateien liegen höchstens in der Warteschlange; der Rest folgt beim Weiterspielen.
  private static let queuedFiles = 3

  private(set) var now: WatchNowPlaying?
  private(set) var isStarting = false

  @ObservationIgnored var onReport: () -> Void = {}

  @ObservationIgnored private let library: WatchLibrary
  @ObservationIgnored private let phone: PhoneLink
  @ObservationIgnored private let player = AVQueuePlayer()
  @ObservationIgnored private var stored: StoredTitle?
  /// Eingereihte Dateien mit ihrem Listenplatz in `stored`.
  @ObservationIgnored private var items: [(item: AVPlayerItem, index: Int)] = []
  @ObservationIgnored private var seekTarget: Double?
  @ObservationIgnored private var lastTick: ContinuousClock.Instant?
  @ObservationIgnored private var listened = 0.0
  @ObservationIgnored private var lastRecord = ContinuousClock.now
  @ObservationIgnored private var lastReport = ContinuousClock.now
  @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
  @ObservationIgnored private var rate: Float

  private var backSeconds: Int { phone.state?.backSeconds ?? 15 }
  private var forwardSeconds: Int { phone.state?.forwardSeconds ?? 30 }

  init(library: WatchLibrary, phone: PhoneLink) {
    self.library = library
    self.phone = phone
    let saved = UserDefaults.standard.float(forKey: Self.rateKey)
    rate = saved > 0 ? saved : 1
    observe()
    registerCommands()
  }

  func isPlaying(_ key: String) -> Bool { now?.isPlaying == true && now?.title.key == key }

  // MARK: - Steuerung

  /// Startet an der letzten Stelle; läuft derselbe Titel gerade auf dem iPhone, genau dort weiter.
  func play(_ key: String) async {
    guard !isStarting, library.title(key)?.isComplete == true else { return }
    isStarting = true
    defer { isStarting = false }
    guard await activateSession() else { return }
    if phone.isReachable == true, let state = phone.state, let remote = state.nowPlaying, remote.isPlaying {
      let elapsed = Double((ContinuousClock.now - phone.receivedAt).components.seconds)
      if remote.title.key == key {
        library.move(key, to: remote.position(after: elapsed))
        rate = remote.rate
      }
      phone.control(.pause)
    }
    if now?.isPlaying == true { pause() }
    guard let stored = library.title(key) else { return }
    self.stored = stored
    let isAtEnd = stored.contents.title.duration > 0 && stored.position >= stored.contents.title.duration - 1
    load(position: isAtEnd ? 0 : stored.position)
    resume()
  }

  func toggle() {
    if now?.isPlaying == true { pause() } else { Task { if await activateSession() { resume() } } }
  }

  func pause() {
    player.pause()
    record()
    refresh()
    onReport()
  }

  func back() { seek(to: position - Double(backSeconds)) }
  func forward() { seek(to: position + Double(forwardSeconds)) }

  func nextRate() {
    rate = Self.rates.first { $0 > rate + 0.01 } ?? Self.rates[0]
    UserDefaults.standard.set(rate, forKey: Self.rateKey)
    player.defaultRate = rate
    if player.timeControlStatus != .paused { player.rate = rate }
    refresh()
  }

  /// Vor dem Löschen eines Titels.
  func stop(key: String) {
    guard stored?.key == key else { return }
    if now?.isPlaying == true { pause() }
    clear()
  }

  private func resume() {
    guard stored != nil else { return }
    if items.isEmpty { load(position: 0) }
    lastTick = .now
    player.defaultRate = rate
    player.play()
    refresh()
  }

  private func seek(to target: Double) {
    guard let stored else { return }
    let target = min(max(0, target), max(0, stored.contents.title.duration - 1))
    let place = WatchTracks.locate(stored.contents.tracks, position: target)
    guard let current = currentIndex, current == place.index else {
      let wasPlaying = player.timeControlStatus != .paused
      load(position: target)
      if wasPlaying { resume() } else { refresh() }
      return
    }
    seekInFile(target: target, seconds: place.seconds)
    refresh()
  }

  private func seekInFile(target: Double, seconds: Double) {
    seekTarget = target
    let item = player.currentItem
    player.seek(
      to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero
    ) { [weak self] finished in
      Task { @MainActor [weak self] in
        // Ein neuerer Sprung hat diesen abgelöst: dessen Ziel gilt weiter.
        guard let self, finished, self.player.currentItem === item, self.seekTarget == target else { return }
        self.seekTarget = nil
        self.refresh()
      }
    }
  }

  // MARK: - Dateien

  private func load(position: Double) {
    guard let stored else { return }
    player.pause()
    player.removeAllItems()
    items = []
    let place = WatchTracks.locate(stored.contents.tracks, position: position)
    enqueue(from: place.index)
    seekInFile(target: position, seconds: place.seconds)
  }

  private func enqueue(from start: Int) {
    guard let stored else { return }
    var index = start
    while items.count < Self.queuedFiles, stored.contents.tracks.indices.contains(index) {
      let item = AVPlayerItem(url: library.file(of: stored, stored.contents.tracks[index]))
      item.audioTimePitchAlgorithm = .timeDomain
      guard player.canInsert(item, after: nil) else { return }
      player.insert(item, after: nil)
      items.append((item, index))
      index += 1
    }
  }

  private var currentIndex: Int? {
    items.first { $0.item === player.currentItem }?.index
  }

  /// Nach einem Dateiwechsel Gespieltes vergessen und die nächste Datei nachlegen.
  private func fileChanged() {
    guard let current = items.firstIndex(where: { $0.item === player.currentItem }), current > 0 else { return }
    items.removeFirst(current)
    if let last = items.last { enqueue(from: last.index + 1) }
    refresh()
  }

  private var position: Double {
    if let seekTarget { return seekTarget }
    guard let stored, let index = currentIndex else { return now?.title.position ?? 0 }
    let seconds = player.currentTime().seconds
    return WatchTracks.position(stored.contents.tracks, index: index, seconds: seconds.isFinite ? seconds : 0)
  }

  private func clear() {
    player.pause()
    player.removeAllItems()
    items = []
    stored = nil
    seekTarget = nil
    now = nil
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }

  // MARK: - Beobachten

  private func observe() {
    player.actionAtItemEnd = .advance
    player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.refresh() }
      .store(in: &cancellables)
    player.publisher(for: \.currentItem).receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.fileChanged() }
      .store(in: &cancellables)
    let center = NotificationCenter.default
    center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification).receive(on: DispatchQueue.main)
      .sink { [weak self] note in self?.fileEnded(note.object as? AVPlayerItem) }
      .store(in: &cancellables)
    center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification).receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.pause() }
      .store(in: &cancellables)
    center.publisher(for: AVAudioSession.interruptionNotification).receive(on: DispatchQueue.main)
      .sink { [weak self] note in self?.interrupted(note) }
      .store(in: &cancellables)
    center.publisher(for: AVAudioSession.routeChangeNotification).receive(on: DispatchQueue.main)
      .sink { [weak self] note in
        // Kopfhörer weg: nicht über den Lautsprecher weiterspielen.
        let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self?.pause() }
      }
      .store(in: &cancellables)
  }

  private func tick() {
    let instant = ContinuousClock.now
    if player.timeControlStatus == .playing, let lastTick {
      let step = (instant - lastTick) / .seconds(1)
      // Lange Lücke = App war angehalten, nicht gehört.
      if step < 5 { listened += step }
    }
    lastTick = instant
    refresh()
    guard now?.isPlaying == true else { return }
    if instant - lastRecord > .seconds(Self.recordSeconds) { record() }
    if instant - lastReport > .seconds(Self.reportSeconds) {
      lastReport = instant
      onReport()
    }
  }

  private func record(isFinished: Bool = false) {
    guard let stored, isFinished || listened >= 1 else { return }
    lastRecord = .now
    let seconds = Int(listened)
    listened -= Double(seconds)
    library.record(
      stored.key, position: isFinished ? stored.contents.title.duration : position, listenedSeconds: seconds,
      isFinished: isFinished)
  }

  private func fileEnded(_ item: AVPlayerItem?) {
    guard let stored, let entry = items.first(where: { $0.item === item }),
      entry.index == stored.contents.tracks.count - 1
    else { return }
    record(isFinished: true)
    clear()
    onReport()
  }

  private func interrupted(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: raw)
    else { return }
    if type == .began { return pause() }
    let options = AVAudioSession.InterruptionOptions(
      rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
    if options.contains(.shouldResume) { resume() }
  }

  private func refresh() {
    guard let stored else { return }
    var title = stored.contents.title
    title.position = position
    let playing = WatchNowPlaying(
      title: title, chapter: WatchTracks.chapter(stored.contents.chapters, position: title.position),
      isPlaying: player.timeControlStatus != .paused, rate: rate)
    guard playing != now else { return }
    let needsInfo =
      now?.title.key != title.key || now?.isPlaying != playing.isPlaying || now?.rate != rate
      || now?.chapter != playing.chapter || abs(title.position - (now?.title.position ?? 0)) > 2
    now = playing
    if needsInfo { publishNowPlaying(playing) }
  }

  // MARK: - System

  /// Öffnet bei Bedarf die Auswahl der Kopfhörer; `false`, wenn der Nutzer sie schließt.
  private func activateSession() async -> Bool {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
      return try await session.activate(options: [])
    } catch { return false }
  }

  private func publishNowPlaying(_ playing: WatchNowPlaying) {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: playing.title.title,
      MPMediaItemPropertyArtist: playing.title.author,
      MPMediaItemPropertyPlaybackDuration: playing.title.duration,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: playing.title.position,
      MPNowPlayingInfoPropertyPlaybackRate: playing.isPlaying ? Double(playing.rate) : 0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(playing.rate),
    ]
    if !playing.chapter.isEmpty { info[MPMediaItemPropertyAlbumTitle] = playing.chapter }
    if let cover = phone.covers[playing.title.itemId] {
      info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cover.size) { @Sendable _ in cover }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    let commands = MPRemoteCommandCenter.shared()
    commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: backSeconds)]
    commands.skipForwardCommand.preferredIntervals = [NSNumber(value: forwardSeconds)]
  }

  private func registerCommands() {
    let commands = MPRemoteCommandCenter.shared()
    func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor (WatchPlayer) -> Void) {
      command.addTarget { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.stored != nil else { return .noActionableNowPlayingItem }
          action(self)
          return .success
        }
      }
    }
    handle(commands.playCommand) { $0.resume() }
    handle(commands.pauseCommand) { $0.pause() }
    handle(commands.togglePlayPauseCommand) { $0.toggle() }
    handle(commands.skipBackwardCommand) { $0.back() }
    handle(commands.skipForwardCommand) { $0.forward() }
  }
}
