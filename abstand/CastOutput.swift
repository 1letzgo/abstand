import Combine
import Foundation
import Network
import os

struct CastDevice: Identifiable, Hashable {
  let id: String
  let name: String
  let endpoint: NWEndpoint
}

/// Eine Audiodatei, wie der Empfänger sie lädt.
struct CastTrack {
  let url: URL
  let contentType: String
  let title: String
  let artist: String
  let artworkURL: URL?
  let duration: Double
}

enum CastRules {
  /// Cast-Nachrichten sind auf 64 KB begrenzt: lange Bücher gehen in Abschnitten ans Gerät.
  static let window = 40
  static let speedRange: ClosedRange<Float> = 0.5...2

  static func speed(_ rate: Float) -> Float {
    min(max(rate, speedRange.lowerBound), speedRange.upperBound)
  }
}

/// Chromecast über den Standard-Empfänger von Google (ohne SDK und ohne Registrierung): Geräte suchen,
/// verbinden, Titel laden, steuern. Was gespielt wird, entscheidet weiter der `PlaybackController`.
@MainActor
final class CastOutput: ObservableObject {
  enum Phase: Equatable { case none, loading, buffering, playing, paused, finished, failed, stopped }

  private static let enabledKey = "abstand_chromecast_enabled_v1"
  private static let receiverAppId = "CC1AD845"
  private static let pingInterval: Duration = .seconds(5)
  /// Ohne jede Nachricht gilt die Leitung als tot (Geräte pingen selbst alle 5 s).
  private static let silenceLimit: TimeInterval = 12
  private static let connectTimeout: Duration = .seconds(12)
  private static let loadTimeout: Duration = .seconds(20)
  private static let maxReconnects = 5
  private static let log = Logger(subsystem: "de.letzgo.abstand", category: "cast")

  /// In den Einstellungen eingeschaltet: Der Player bietet Cast-Geräte an. Aus heißt auch: keine Suche im WLAN.
  @Published var isEnabled = UserDefaults.standard.bool(forKey: CastOutput.enabledKey) {
    didSet {
      UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
      if !isEnabled { disconnect() }
    }
  }
  @Published private(set) var devices: [CastDevice] = []
  @Published private(set) var connected: CastDevice?
  @Published private(set) var connectingId: String?
  @Published private(set) var connectionFailed = false
  /// Gerätelautstärke 0…1; `nil`, wenn das Gerät keine regelbare meldet.
  @Published private(set) var volume: Double?

  var onConnected: (() -> Void)?
  var onDisconnected: (() -> Void)?
  /// Neuer Stand vom Gerät (`phase`, `url`, `position`).
  var onStatus: (() -> Void)?

  private(set) var phase: Phase = .none
  /// Spur, die das Gerät gerade meldet.
  private(set) var url: String?
  /// Nach einem Verbindungsabriss noch kein frischer Stand.
  private(set) var isResuming = false

  private var browser: NWBrowser?
  private var channel: CastChannel?
  private var target: CastDevice?
  private var transportId: String?
  private var sessionId: String?
  private var mediaSessionId: Int?
  private var requestId = 0
  private var replies: [Int: (Bool) -> Void] = [:]
  private var pendingCommands = 0
  private var statusTime: Double = 0
  private var statusRate: Double = 1
  private var statusAt = Date.distantPast
  private var statusDuration: Double?
  private var loadRequest: Int?
  private var heartbeat: Task<Void, Never>?
  private var timeout: Task<Void, Never>?
  private var loadTimeoutTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var reconnects = 0

  // MARK: - Geräte suchen (nur solange die Auswahl offen ist)

  func startScan() {
    connectionFailed = false
    guard browser == nil else { return }
    let browser = NWBrowser(
      for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: NWParameters())
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      MainActor.assumeIsolated { self?.adopt(results) }
    }
    browser.start(queue: .main)
    self.browser = browser
  }

  func stopScan() {
    browser?.cancel()
    browser = nil
  }

  private func adopt(_ results: Set<NWBrowser.Result>) {
    var found: [String: CastDevice] = [:]
    for result in results {
      guard case .service(let service, _, _, _) = result.endpoint else { continue }
      var id = service
      var name = service
      if case .bonjour(let txt) = result.metadata {
        if let value = txt["id"], !value.isEmpty { id = value }
        if let value = txt["fn"], !value.isEmpty { name = value }
      }
      found[id] = CastDevice(id: id, name: name, endpoint: result.endpoint)
    }
    devices = found.values.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  // MARK: - Verbinden

  func connect(_ device: CastDevice) {
    guard device.id != connected?.id else { return }
    if connected != nil { disconnect() }
    closeChannel()
    connectionFailed = false
    connectingId = device.id
    target = device
    sessionId = nil
    open(device)
  }

  func disconnect() {
    let wasConnected = connected != nil
    if let sessionId {
      command(["type": "STOP", "sessionId": sessionId], CastChannel.Namespace.receiver, CastChannel.platform)
    }
    // Kurz stehen lassen, damit der Stopp noch hinausgeht.
    let closing = channel
    channel = nil
    closing?.onMessage = nil
    closing?.onClosed = nil
    if let closing {
      Task {
        try? await Task.sleep(for: .milliseconds(300))
        closing.close()
      }
    }
    reset()
    if wasConnected { onDisconnected?() }
  }

  /// Zurück im Vordergrund: iOS hat die Leitung währenddessen meist gekappt.
  func handleForeground() {
    guard connected != nil else { return }
    if channel == nil || isSilent { reconnect() } else { requestMediaStatus() }
  }

  private var isSilent: Bool {
    guard let channel else { return true }
    return Date().timeIntervalSince(channel.lastMessageAt) > Self.silenceLimit
  }

  /// Position und Zustand stammen aus einer lebenden Verbindung.
  var isFresh: Bool { !isResuming && !isSilent && phase != .none }

  private func open(_ device: CastDevice) {
    let channel = CastChannel(endpoint: device.endpoint)
    self.channel = channel
    channel.onReady = { [weak self] in self?.handshake() }
    channel.onMessage = { [weak self] in self?.receive($0, $1) }
    channel.onClosed = { [weak self] in self?.lost() }
    channel.start()
    timeout?.cancel()
    timeout = Task { [weak self] in
      try? await Task.sleep(for: Self.connectTimeout)
      guard !Task.isCancelled else { return }
      self?.lost()
    }
  }

  private func handshake() {
    send(["type": "CONNECT"], CastChannel.Namespace.connection, CastChannel.platform)
    heartbeat?.cancel()
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.pingInterval)
        guard !Task.isCancelled, let self else { return }
        if self.isSilent { return self.lost() }
        self.channel?.ping()
      }
    }
    if sessionId == nil {
      command(
        ["type": "LAUNCH", "appId": Self.receiverAppId], CastChannel.Namespace.receiver,
        CastChannel.platform)
    } else {
      command(["type": "GET_STATUS"], CastChannel.Namespace.receiver, CastChannel.platform)
    }
  }

  private func reconnect() {
    guard let device = target, connected != nil else { return }
    closeChannel()
    isResuming = true
    transportId = nil
    open(device)
  }

  private func lost() {
    closeChannel()
    guard connected != nil, reconnects < Self.maxReconnects else {
      Self.log.warning("cast connection lost")
      let wasConnected = connected != nil
      reset()
      connectionFailed = true
      if wasConnected { onDisconnected?() }
      return
    }
    isResuming = true
    let wait = Duration.seconds(1 << reconnects)
    reconnects += 1
    reconnectTask?.cancel()
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(for: wait)
      guard !Task.isCancelled else { return }
      self?.reconnect()
    }
  }

  private func closeChannel() {
    timeout?.cancel()
    heartbeat?.cancel()
    reconnectTask?.cancel()
    loadTimeoutTask?.cancel()
    channel?.close()
    channel = nil
    loadRequest = nil
    failReplies()
  }

  private func reset() {
    closeChannel()
    connected = nil
    connectingId = nil
    target = nil
    transportId = nil
    sessionId = nil
    volume = nil
    isResuming = false
    reconnects = 0
    clearMedia()
  }

  private func clearMedia() {
    mediaSessionId = nil
    phase = .none
    url = nil
    statusTime = 0
    statusDuration = nil
    statusAt = .distantPast
  }

  private func failReplies() {
    let open = replies.values
    replies = [:]
    pendingCommands = 0
    for reply in open { reply(false) }
  }

  // MARK: - Steuern

  /// Laden läuft oder das Gerät hat einen unserer Titel.
  var hasMedia: Bool { loadRequest != nil || mediaSessionId != nil }

  /// Sekunden in der gemeldeten Spur; zwischen zwei Meldungen hochgerechnet, aber nie über eine
  /// stumme Leitung hinaus.
  var position: Double? {
    // Beim Wiederverbinden schweigt die neue Leitung noch: letzte bekannte Stelle stehen lassen.
    guard mediaSessionId != nil, loadRequest == nil, phase != .none, !isResuming, let channel else {
      return nil
    }
    var time = statusTime
    if phase == .playing {
      let until = min(Date(), channel.lastMessageAt.addingTimeInterval(Self.silenceLimit))
      time += max(0, until.timeIntervalSince(statusAt)) * statusRate
    }
    if let statusDuration, statusDuration > 0 { time = min(time, statusDuration) }
    return max(0, time)
  }

  func load(_ tracks: [CastTrack], at start: Double, play: Bool, rate: Float, done: @escaping (Bool) -> Void) {
    guard let transportId, let sessionId, let first = tracks.first else { return done(false) }
    clearMedia()
    phase = .loading
    let items: [[String: Any]] = tracks.map {
      ["media": Self.mediaInfo($0), "autoplay": true, "preloadTime": 20]
    }
    let id = nextRequestId()
    loadRequest = id
    replies[id] = done
    send(
      [
        "type": "LOAD", "requestId": id, "sessionId": sessionId, "media": Self.mediaInfo(first),
        "autoplay": play, "currentTime": start, "playbackRate": Double(CastRules.speed(rate)),
        "queueData": [
          "items": items, "startIndex": 0, "startTime": start, "repeatMode": "REPEAT_OFF",
        ] as [String: Any],
      ], CastChannel.Namespace.media, transportId)
    loadTimeoutTask?.cancel()
    loadTimeoutTask = Task { [weak self] in
      try? await Task.sleep(for: Self.loadTimeout)
      guard !Task.isCancelled, let self, self.loadRequest == id else { return }
      self.loadRequest = nil
      self.finish(id, ok: false)
    }
  }

  func play() { mediaCommand(["type": "PLAY"]) }
  func pause() { mediaCommand(["type": "PAUSE"]) }

  func seek(_ seconds: Double, done: @escaping (Bool) -> Void) {
    mediaCommand(["type": "SEEK", "currentTime": seconds], done: done)
  }

  func setRate(_ rate: Float) {
    mediaCommand(["type": "SET_PLAYBACK_RATE", "playbackRate": Double(CastRules.speed(rate))])
  }

  func stopMedia() {
    if mediaSessionId != nil { mediaCommand(["type": "STOP"]) }
    if let loadRequest { replies[loadRequest] = nil }
    loadRequest = nil
    loadTimeoutTask?.cancel()
    clearMedia()
  }

  func setVolume(_ level: Double) {
    guard connected != nil else { return }
    volume = level
    command(
      ["type": "SET_VOLUME", "volume": ["level": level]], CastChannel.Namespace.receiver,
      CastChannel.platform)
  }

  private static func mediaInfo(_ track: CastTrack) -> [String: Any] {
    var metadata: [String: Any] = ["metadataType": 3, "title": track.title, "artist": track.artist]
    if let artwork = track.artworkURL { metadata["images"] = [["url": artwork.absoluteString]] }
    var info: [String: Any] = [
      "contentId": track.url.absoluteString, "contentType": track.contentType,
      "streamType": "BUFFERED", "metadata": metadata,
    ]
    if track.duration > 0 { info["duration"] = track.duration }
    return info
  }

  private func mediaCommand(_ body: [String: Any], done: ((Bool) -> Void)? = nil) {
    guard let transportId, let mediaSessionId, channel != nil else {
      done?(false)
      return
    }
    var body = body
    body["mediaSessionId"] = mediaSessionId
    pendingCommands += 1
    command(body, CastChannel.Namespace.media, transportId) { [weak self] ok in
      guard let self else { return }
      self.pendingCommands = max(0, self.pendingCommands - 1)
      done?(ok)
    }
  }

  private func requestMediaStatus() {
    guard let transportId else { return }
    command(["type": "GET_STATUS"], CastChannel.Namespace.media, transportId)
  }

  private func nextRequestId() -> Int {
    requestId += 1
    return requestId
  }

  private func command(
    _ body: [String: Any], _ namespace: String, _ destination: String, done: ((Bool) -> Void)? = nil
  ) {
    var body = body
    let id = nextRequestId()
    body["requestId"] = id
    if let done { replies[id] = done }
    send(body, namespace, destination)
  }

  private func send(_ body: [String: Any], _ namespace: String, _ destination: String) {
    channel?.send(body, namespace: namespace, to: destination)
  }

  private func finish(_ id: Int, ok: Bool) {
    replies.removeValue(forKey: id)?(ok)
  }

  // MARK: - Empfangen

  private func receive(_ message: CastMessage, _ body: [String: Any]) {
    let type = body["type"] as? String ?? ""
    let id = (body["requestId"] as? NSNumber)?.intValue ?? 0
    switch message.namespace {
    case CastChannel.Namespace.connection:
      // Der Empfänger wurde beendet oder von einer anderen App übernommen.
      if type == "CLOSE", message.source == transportId { endedByDevice() }
    case CastChannel.Namespace.receiver:
      if type == "RECEIVER_STATUS" {
        adoptReceiver(body["status"] as? [String: Any] ?? [:])
      } else if type == "LAUNCH_ERROR" {
        lost()
      }
      finish(id, ok: type == "RECEIVER_STATUS")
    case CastChannel.Namespace.media where message.source == transportId:
      receiveMedia(type: type, id: id, body: body)
    default:
      break
    }
  }

  private func endedByDevice() {
    guard connected != nil else { return }
    reset()
    onDisconnected?()
  }

  private func adoptReceiver(_ status: [String: Any]) {
    if let level = status["volume"] as? [String: Any], connected != nil || sessionId != nil || connectingId != nil {
      let fixed = level["controlType"] as? String == "fixed"
      volume = fixed ? nil : (level["level"] as? NSNumber)?.doubleValue
    }
    let apps = status["applications"] as? [[String: Any]] ?? []
    let app = apps.first { $0["appId"] as? String == Self.receiverAppId }
    guard let app, let transport = app["transportId"] as? String, let session = app["sessionId"] as? String
    else {
      // Während des Starts meldet das Gerät noch die alte App; danach heißt es: unsere ist weg.
      if connected != nil, sessionId != nil { endedByDevice() }
      return
    }
    if let sessionId, sessionId != session { return endedByDevice() }
    guard transport != transportId else { return }
    transportId = transport
    sessionId = session
    send(["type": "CONNECT"], CastChannel.Namespace.connection, transport)
    timeout?.cancel()
    if connected == nil {
      connected = target
      connectingId = nil
      onConnected?()
    } else {
      requestMediaStatus()
    }
  }

  private func receiveMedia(type: String, id: Int, body: [String: Any]) {
    switch type {
    case "MEDIA_STATUS":
      let list = body["status"] as? [[String: Any]] ?? []
      if let loadRequest {
        // Bis zur Antwort auf `LOAD` spricht das Gerät noch vom alten Titel.
        guard id == loadRequest else { return }
        self.loadRequest = nil
        loadTimeoutTask?.cancel()
      }
      reconnects = 0
      let resumed = isResuming
      isResuming = false
      if let status = list.first {
        adoptMedia(status)
      } else if resumed, mediaSessionId != nil {
        mediaSessionId = nil
        phase = .stopped
      }
      finish(id, ok: true)
      onStatus?()
    case "LOAD_FAILED", "LOAD_CANCELLED":
      Self.log.warning("cast \(type, privacy: .public)")
      if id == loadRequest {
        loadRequest = nil
        loadTimeoutTask?.cancel()
        finish(id, ok: false)
      }
    case "INVALID_PLAYER_STATE", "INVALID_REQUEST", "ERROR":
      finish(id, ok: false)
    default:
      break
    }
  }

  private func adoptMedia(_ status: [String: Any]) {
    if let id = (status["mediaSessionId"] as? NSNumber)?.intValue {
      if let mediaSessionId, id < mediaSessionId { return }
      mediaSessionId = id
    } else if mediaSessionId == nil {
      return
    }
    if let media = status["media"] as? [String: Any] {
      if let content = media["contentId"] as? String { url = content }
      statusDuration = (media["duration"] as? NSNumber)?.doubleValue
    }
    if let time = (status["currentTime"] as? NSNumber)?.doubleValue { statusTime = time }
    if let rate = (status["playbackRate"] as? NSNumber)?.doubleValue, rate > 0 { statusRate = rate }
    statusAt = Date()
    switch status["playerState"] as? String {
    case "PLAYING": phase = .playing
    case "PAUSED": phase = .paused
    case "BUFFERING": phase = .buffering
    case "LOADING": phase = .loading
    case "IDLE":
      // Zwischen zwei Spuren: Das Gerät lädt schon die nächste.
      if (status["loadingItemId"] as? NSNumber)?.intValue ?? 0 != 0 {
        phase = .loading
      } else {
        switch status["idleReason"] as? String {
        case "FINISHED": phase = .finished
        case "ERROR": phase = .failed
        default: phase = .stopped
        }
        mediaSessionId = nil
      }
    default: break
    }
  }

  /// Offene Play/Pause-Befehle: Bis zur Antwort meldet das Gerät noch den alten Zustand.
  var hasPendingCommands: Bool { pendingCommands > 0 }
}
