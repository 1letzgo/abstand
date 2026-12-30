import Foundation
import Observation
import UIKit
import WatchConnectivity

/// Verbindung zum iPhone: letzter Stand, Anfragen, Cover. Server und Anmeldung kennt nur das iPhone.
@MainActor
@Observable
final class PhoneLink: NSObject {
  private static let helloSeconds = 20.0
  private static let retrySeconds = 4.0
  private static let pendingContentSeconds = 12.0

  private(set) var state: PhoneState?
  /// Empfangszeit von `state`, unabhängig von der Uhrzeit.
  private(set) var receivedAt: ContinuousClock.Instant = .now
  /// `nil`, solange noch keine Antwort und kein Fehler da ist.
  private(set) var isReachable: Bool?
  private(set) var covers: [String: UIImage] = [:]

  @ObservationIgnored var onUpdate: (PhoneUpdate) -> Void = { _ in }
  @ObservationIgnored var onFile: (WatchFileInfo, URL) -> Void = { _, _ in }
  @ObservationIgnored var onReachable: () -> Void = {}

  @ObservationIgnored private let session = WCSession.default
  @ObservationIgnored private let root: URL
  @ObservationIgnored private var requestedCovers: Set<String> = []

  private var stateFile: URL { root.appending(path: "state.json") }

  init(root: URL) {
    self.root = root
    super.init()
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    state = (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(PhoneState.self, from: $0) }
  }

  func start() {
    session.delegate = self
    session.activate()
  }

  /// Läuft, solange die App sichtbar ist: das iPhone meldet Änderungen nur zuschauenden Uhren.
  func stayInTouch() async {
    while !Task.isCancelled {
      let answered = await send(.hello)
      try? await Task.sleep(for: .seconds(answered ? Self.helloSeconds : Self.retrySeconds))
    }
  }

  func control(_ control: WatchControl) {
    Task { await send(.control(control)) }
  }

  /// `false`, wenn das iPhone nicht antwortet.
  @discardableResult
  func send(_ request: WatchRequest) async -> Bool {
    guard session.activationState == .activated, let data = WatchCodec.encode(request) else { return false }
    let session = session
    let answer: Data? = await withCheckedContinuation { continuation in
      session.sendMessageData(
        data, replyHandler: { continuation.resume(returning: $0) },
        errorHandler: { _ in continuation.resume(returning: nil) })
    }
    setReachable(answer != nil)
    guard let answer else { return false }
    if let update = WatchCodec.decode(PhoneUpdate.self, from: answer) { receive(update) }
    return true
  }

  /// Ohne iPhone in der Nähe stellt das System die Meldungen später zu; dann wächst keine mehr nach.
  func sendReports(_ reports: [WatchReport], notSent: @escaping () -> Void) {
    Task {
      if await send(.reports(reports)) { return }
      guard session.activationState == .activated, let data = WatchCodec.encode(WatchRequest.reports(reports)) else {
        return notSent()
      }
      // Jede Sendung enthält alles Offene, ältere wartende sind damit überholt.
      let info = [WatchCodec.payloadKey: data]
      let isQueued = session.outstandingUserInfoTransfers.contains {
        $0.isTransferring || $0.userInfo[WatchCodec.payloadKey] as? Data == data
      }
      if isQueued { return }
      session.outstandingUserInfoTransfers.forEach { $0.cancel() }
      session.transferUserInfo(info)
    }
  }

  // MARK: - Cover

  /// Fragt das iPhone erst, wenn das Cover wirklich zu sehen ist.
  func loadCover(_ itemId: String) async {
    guard covers[itemId] == nil else { return }
    if let image = UIImage(contentsOfFile: coverFile(itemId).path) {
      covers[itemId] = image
      return
    }
    guard isReachable == true, requestedCovers.insert(itemId).inserted else { return }
    if await !send(.cover(itemId: itemId)) { requestedCovers.remove(itemId) }
  }

  private func coverFile(_ itemId: String) -> URL {
    root.appending(path: "cover-\(WatchLibrary.safeName(itemId)).jpg")
  }

  // MARK: - Empfang

  private func receive(_ update: PhoneUpdate) {
    switch update {
    case .state(let next):
      state = next
      receivedAt = .now
      // Lag die Nachricht herum, ist ihre Position schon weitergewandert.
      if var now = next.nowPlaying, now.isPlaying {
        now.title.position = now.position(after: max(0, Date().timeIntervalSince1970 - next.sentAt))
        state?.nowPlaying = now
      }
      if let data = try? JSONEncoder().encode(next) { try? data.write(to: stateFile, options: .atomic) }
    case .cover(let itemId, let data):
      if let image = UIImage(data: data) {
        covers[itemId] = image
        try? data.write(to: coverFile(itemId), options: .atomic)
      }
    default: break
    }
    onUpdate(update)
  }

  private func setReachable(_ reachable: Bool) {
    let returned = reachable && isReachable != true
    isReachable = reachable
    if returned { onReachable() }
  }

  func waitForPendingContent() async {
    let deadline = ContinuousClock.now + .seconds(Self.pendingContentSeconds)
    while session.activationState != .activated || session.hasContentPending, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(250))
    }
  }
}

// MARK: - WCSessionDelegate

extension PhoneLink: WCSessionDelegate {
  nonisolated func session(
    _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?
  ) {
    let context = session.receivedApplicationContext[WatchCodec.payloadKey] as? Data
    Task { @MainActor in
      // Nur neuer als der gespeicherte Stand: der Kontext kann älter sein als die letzte Nachricht.
      if let context, case .state(let next) = WatchCodec.decode(PhoneUpdate.self, from: context),
        next.sentAt > self.state?.sentAt ?? 0
      {
        self.receive(.state(next))
      }
      await self.send(.hello)
    }
  }

  nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
    let reachable = session.isReachable
    Task { @MainActor in
      if reachable { await self.send(.hello) } else { self.setReachable(false) }
    }
  }

  nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
    deliver(messageData)
  }

  nonisolated func session(
    _ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void
  ) {
    deliver(messageData)
    replyHandler(Data())
  }

  nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
    deliver(applicationContext[WatchCodec.payloadKey] as? Data)
  }

  nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
    deliver(userInfo[WatchCodec.payloadKey] as? Data)
  }

  /// Das System löscht die Datei nach dem Rücksprung: sofort wegbewegen.
  nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
    guard let info = WatchFileInfo(metadata: file.metadata) else { return }
    let staged = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    do { try FileManager.default.moveItem(at: file.fileURL, to: staged) } catch { return }
    Task { @MainActor in self.onFile(info, staged) }
  }

  private nonisolated func deliver(_ data: Data?) {
    guard let data, let update = WatchCodec.decode(PhoneUpdate.self, from: data) else { return }
    Task { @MainActor in self.receive(update) }
  }
}
