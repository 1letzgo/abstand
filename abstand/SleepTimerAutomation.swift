import AVFoundation
import Combine
import CoreMotion

/// Zeitraum in Minuten seit Mitternacht, darf über Mitternacht gehen. Gleicher Anfang und Ende = immer.
struct SleepNightWindow {
  let from: Int
  let until: Int

  func contains(minute: Int) -> Bool {
    if from == until { return true }
    return from < until ? (from..<until).contains(minute) : minute >= from || minute < until
  }

  func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
    contains(minute: Self.minuteOfDay(date, calendar: calendar))
  }

  static func minuteOfDay(_ date: Date, calendar: Calendar = .current) -> Int {
    let parts = calendar.dateComponents([.hour, .minute], from: date)
    return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
  }
}

/// Sleep-Timer nachts automatisch starten und durch Schütteln verlängern.
@MainActor
final class SleepTimerAutomation: ObservableObject {
  private typealias Keys = AppModel.Keys

  static let durationOptions = [10, 15, 20, 30, 45, 60, 90]
  private static let shakeWindowSeconds: TimeInterval = 60
  private static let defaultFromMinutes = 22 * 60
  private static let defaultUntilMinutes = 6 * 60
  private static let defaultDurationMinutes = 30

  @Published var startsAtNight = UserDefaults.standard.bool(forKey: Keys.sleepNightAuto) {
    didSet {
      UserDefaults.standard.set(startsAtNight, forKey: Keys.sleepNightAuto)
      skipsCurrentNight = false
    }
  }
  @Published var fromMinutes = storedInt(Keys.sleepNightFrom, fallback: defaultFromMinutes) {
    didSet { UserDefaults.standard.set(fromMinutes, forKey: Keys.sleepNightFrom) }
  }
  @Published var untilMinutes = storedInt(Keys.sleepNightUntil, fallback: defaultUntilMinutes) {
    didSet { UserDefaults.standard.set(untilMinutes, forKey: Keys.sleepNightUntil) }
  }
  @Published var durationMinutes = storedInt(Keys.sleepNightDuration, fallback: defaultDurationMinutes) {
    didSet { UserDefaults.standard.set(durationMinutes, forKey: Keys.sleepNightDuration) }
  }
  @Published var shakeExtends = UserDefaults.standard.bool(forKey: Keys.sleepShakeExtend) {
    didSet {
      UserDefaults.standard.set(shakeExtends, forKey: Keys.sleepShakeExtend)
      if !shakeExtends { endListening() }
    }
  }

  /// Von Hand ausgeschaltet: in dieser Nacht nicht gleich wieder einschalten.
  private var skipsCurrentNight = false
  /// Der gerade abgelaufene Timer, solange Schütteln ihn noch zurückholt.
  private var expiredMode: SleepTimerMode?
  private var expiryTask: Task<Void, Never>?
  private let shakeDetector = ShakeDetector()
  private let silence = SilentAudioKeeper()
  private unowned let model: AppModel

  init(model: AppModel) {
    self.model = model
    shakeDetector.onShake = { [weak self] in self?.handleShake() }
  }

  private static func storedInt(_ key: String, fallback: Int) -> Int {
    UserDefaults.standard.object(forKey: key) as? Int ?? fallback
  }

  var isShakeAvailable: Bool { shakeDetector.isAvailable }

  // MARK: Vom Player

  func handlePlaybackTick() {
    startNightTimerIfNeeded()
    updateShakeListening()
  }

  func timerTurnedOffByUser() {
    skipsCurrentNight = nightWindow.contains(.now)
    endListening()
  }

  /// Der Player hält gleich an. Für das Schütteln danach muss die App noch kurz wach bleiben.
  func timerExpired(mode: SleepTimerMode) {
    guard shakeExtends, shakeDetector.isAvailable, mode != .off else { return }
    expiredMode = mode
    shakeDetector.start()
    silence.start()
    expiryTask?.cancel()
    expiryTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.shakeWindowSeconds))
      guard !Task.isCancelled else { return }
      self?.endListening()
    }
  }

  private var nightWindow: SleepNightWindow { SleepNightWindow(from: fromMinutes, until: untilMinutes) }

  private func startNightTimerIfNeeded() {
    guard startsAtNight else { return }
    guard nightWindow.contains(.now) else {
      skipsCurrentNight = false
      return
    }
    guard !skipsCurrentNight, model.player.isPlaying, model.player.sleepTimerMode == .off else { return }
    model.applySleepTimer(minutes: durationMinutes)
  }

  private func updateShakeListening() {
    guard shakeExtends, model.player.isPlaying else { return }
    // Läuft wieder: das Fenster nach dem Ablauf ist erledigt.
    if expiredMode != nil { endListening() }
    if let remaining = model.player.sleepTimerDisplaySeconds, remaining > 0,
      remaining <= Self.shakeWindowSeconds
    {
      shakeDetector.start()
    } else {
      shakeDetector.stop()
    }
  }

  private func endListening() {
    expiryTask?.cancel()
    expiryTask = nil
    expiredMode = nil
    shakeDetector.stop()
    silence.stop()
  }

  private func handleShake() {
    guard shakeExtends else { return }
    if let expired = expiredMode {
      endListening()
      guard model.player.activeBook != nil, !model.player.isPlaying else { return }
      apply(expired, chaptersAhead: 1)
      model.player.play()
      return
    }
    guard let remaining = model.player.sleepTimerDisplaySeconds, remaining > 0,
      remaining <= Self.shakeWindowSeconds
    else { return }
    shakeDetector.stop()
    apply(model.player.sleepTimerMode, chaptersAhead: 2)
  }

  /// Zeit-Timer: volle Dauer noch einmal. Kapitel-Timer: ein Kapitel weiter.
  private func apply(_ mode: SleepTimerMode, chaptersAhead: Int) {
    switch mode {
    case .off: break
    case .minutes(let minutes): model.applySleepTimer(minutes: minutes)
    case .chapters: model.applySleepTimer(chapters: chaptersAhead)
    }
  }
}

/// Erkennt kräftiges Schütteln über den Beschleunigungssensor, auch bei gesperrtem Bildschirm.
@MainActor
private final class ShakeDetector {
  private static let updateInterval: TimeInterval = 0.05
  /// In g; Umdrehen im Bett bleibt deutlich darunter.
  private static let threshold = 2.0
  private static let requiredPeaks = 3
  private static let peakWindow: TimeInterval = 1.2
  private static let minimumPeakGap: TimeInterval = 0.1

  var onShake: (() -> Void)?
  private let motion = CMMotionManager()
  private var peaks: [TimeInterval] = []

  var isAvailable: Bool { motion.isAccelerometerAvailable }

  func start() {
    guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
    peaks = []
    motion.accelerometerUpdateInterval = Self.updateInterval
    motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
      guard let data else { return }
      let a = data.acceleration
      let strength = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
      let time = data.timestamp
      MainActor.assumeIsolated { self?.process(strength: strength, at: time) }
    }
  }

  func stop() {
    guard motion.isAccelerometerActive else { return }
    motion.stopAccelerometerUpdates()
    peaks = []
  }

  private func process(strength: Double, at time: TimeInterval) {
    guard strength >= Self.threshold else { return }
    if let last = peaks.last, time - last < Self.minimumPeakGap { return }
    peaks.removeAll { time - $0 > Self.peakWindow }
    peaks.append(time)
    guard peaks.count >= Self.requiredPeaks else { return }
    peaks = []
    onShake?()
  }
}

/// Hält die App nach dem Anhalten höchstens so lange wach, wie Schütteln noch zählt: ohne laufendes
/// Audio legt iOS die App bei gesperrtem Bildschirm nach wenigen Sekunden schlafen.
@MainActor
private final class SilentAudioKeeper {
  private static let sampleRate: UInt32 = 8000
  private var player: AVAudioPlayer?

  func start() {
    guard player == nil, let player = try? AVAudioPlayer(data: Self.silentWAV()) else { return }
    player.numberOfLoops = -1
    player.play()
    self.player = player
  }

  func stop() {
    player?.stop()
    player = nil
  }

  /// Eine Sekunde Stille, 16 Bit mono.
  private static func silentWAV() -> Data {
    let bytesPerSample: UInt32 = 2
    let audioSize = sampleRate * bytesPerSample
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36) + audioSize)
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(sampleRate)
    append(sampleRate * bytesPerSample)
    append(UInt16(bytesPerSample))
    append(UInt16(16))
    data.append(contentsOf: Array("data".utf8))
    append(audioSize)
    data.append(Data(count: Int(audioSize)))
    return data
  }
}
