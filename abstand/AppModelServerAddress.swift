import Combine
import Foundation
import Network

/// Zweite Serveradresse: Anbindung des `ServerAddressRouter` an Accounts, Netz und Wiedergabe.
extension AppModel {
  /// Adresse, an die gerade Anfragen gehen (`serverURL` bleibt die Identität des Accounts).
  var activeServerURL: URL? {
    ABSAPIClient.normalizeServerURL(serverURL).map(ServerAddressRouter.shared.activeURL(for:))
  }

  /// Zweite Adresse des aktiven Accounts, leer = keine.
  var secondServerAddress: String {
    storedAccounts.first { $0.accountKey == activeAccountKey }?.alternateServerURL ?? ""
  }

  /// `true`, wenn gerade die zweite Adresse benutzt wird.
  var isUsingSecondServerAddress: Bool {
    guard let primary = ABSAPIClient.normalizeServerURL(serverURL) else { return false }
    return ServerAddressRouter.shared.activeURL(for: primary) != primary
  }

  func bindServerAddressRouter() {
    $storedAccounts.combineLatest($activeAccountKey)
      .sink { accounts, activeKey in
        Self.configureServerAddresses(accounts, activeKey: activeKey)
      }
      .store(in: &cancellables)
    NotificationCenter.default.publisher(for: .abstandServerAddressChanged)
      .receive(on: RunLoop.main)
      .sink { [weak self] note in
        guard let self, let changed = note.userInfo?["primary"] as? String,
          ABSAPIClient.normalizeServerURL(self.serverURL)?.absoluteString
            .caseInsensitiveCompare(changed) == .orderedSame
        else { return }
        self.serverAddressDidChange()
      }
      .store(in: &cancellables)
  }

  private static func configureServerAddresses(_ accounts: [ABSStoredAccount], activeKey: String?) {
    // Mehrere Accounts auf demselben Server: die zweite Adresse des aktiven gewinnt.
    let ordered = accounts.sorted { a, b in a.accountKey == activeKey && b.accountKey != activeKey }
    ServerAddressRouter.shared.configure(
      ordered.compactMap { account in
        guard let alternate = account.alternateServerURL.flatMap(ABSAPIClient.normalizeServerURL),
          let primary = ABSAPIClient.normalizeServerURL(account.serverURL)
        else { return nil }
        return (primary, alternate)
      })
  }

  /// Erkennt auch den Wechsel zwischen zwei WLANs, nicht nur WLAN ↔ Mobilfunk.
  nonisolated static func networkSignature(of path: NWPath) -> String {
    let interfaces = path.availableInterfaces.map(\.name).joined(separator: ",")
    let gateways = path.gateways.map { "\($0)" }.joined(separator: ",")
    return "\(path.status)|\(interfaces)|\(gateways)"
  }

  func noteNetworkSignature(_ signature: String) {
    guard signature != lastNetworkSignature else { return }
    let isFirst = lastNetworkSignature == nil
    lastNetworkSignature = signature
    if !isFirst { recheckServerAddress() }
  }

  /// Prüft beide Adressen neu (Netzwechsel, Rückkehr in den Vordergrund).
  func recheckServerAddress() {
    guard !secondServerAddress.isEmpty, let primary = ABSAPIClient.normalizeServerURL(serverURL) else {
      return
    }
    ServerAddressRouter.shared.invalidate()
    guard mayUseServerNetwork else { return }
    Task { await ServerAddressRouter.shared.ensureEvaluated(primary) }
  }

  private func serverAddressDidChange() {
    objectWillChange.send()
    if m4bEncodeJobs.contains(where: \.isActive) { ensureM4BAdminSocket() }
    player.serverAddressDidChange()
    resumeUnfinishedDownloads(ignoringCooldown: true)
    Task { await probeServerConnectionIfNeeded() }
  }

  enum SecondAddressResult {
    case saved, savedUnreachable, removed
    case failed(String)
  }

  /// Zweite Adresse prüfen und speichern. Sie muss zum selben Server gehören (gleicher Nutzer); ist sie
  /// von hier aus nicht erreichbar, wird sie trotzdem gespeichert.
  func saveSecondServerAddress(_ raw: String, headers: [ServerHTTPHeader]) async -> SecondAddressResult {
    guard let idx = storedAccounts.firstIndex(where: { $0.accountKey == activeAccountKey }),
      let primary = ABSAPIClient.normalizeServerURL(serverURL)
    else { return .failed(String(localized: "Please sign in first.")) }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      storedAccounts[idx].alternateServerURL = nil
      persistStoredAccounts()
      serverAddressDidChange()
      return .removed
    }
    guard let url = ABSAPIClient.normalizeServerURL(trimmed), url.host?.isEmpty == false else {
      return .failed(String(localized: "Please enter a valid server URL."))
    }
    guard url.absoluteString.caseInsensitiveCompare(primary.absoluteString) != .orderedSame else {
      return .failed(String(localized: "This is already the main address."))
    }
    let accountKey = storedAccounts[idx].accountKey
    let userId = storedAccounts[idx].userId
    let bearer = await client?.freshBearerToken() ?? token
    AbstandCertificateStore.resetDeclined()
    // Eigene Header gelten je Adresse und werden schon für die Prüfung gebraucht.
    let previousHeaders = AbstandCustomHeadersStore.load(forServer: trimmed)
    AbstandCustomHeadersStore.save(headers, forServer: trimmed)
    let check = await ABSAPIClient.checkAddress(url, token: bearer, userId: userId)
    if check == .otherServer {
      AbstandCustomHeadersStore.save(previousHeaders, forServer: trimmed)
      return .failed(String(localized: "This address belongs to a different server."))
    }
    guard let current = storedAccounts.firstIndex(where: { $0.accountKey == accountKey }) else {
      return .failed(String(localized: "Please sign in first."))
    }
    storedAccounts[current].alternateServerURL = url.absoluteString
    persistStoredAccounts()
    recheckServerAddress()
    return check == .same ? .saved : .savedUnreachable
  }
}

extension ABSAPIClient {
  nonisolated enum AddressCheck: Sendable { case same, otherServer, unreachable }

  /// Gehört `url` zum selben Server? Das Token geht erst hin, wenn dort Audiobookshelf antwortet.
  static func checkAddress(_ url: URL, token: String, userId: String) async -> AddressCheck {
    struct Status: Decodable { let app: String? }
    struct Me: Decodable { let id: String? }
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = false
    config.timeoutIntervalForRequest = 8
    let session = URLSession(
      configuration: config, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    var statusRequest = URLRequest(url: url.appendingPathComponent("status"))
    AbstandCustomHeadersStore.apply(to: &statusRequest)
    guard let (data, _) = try? await session.data(for: statusRequest) else { return .unreachable }
    guard (try? ABSJSON.decoder().decode(Status.self, from: data))?.app?.lowercased() == "audiobookshelf"
    else { return .otherServer }
    var meRequest = URLRequest(url: url.appendingPathComponent("api/me"))
    meRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    AbstandCustomHeadersStore.apply(to: &meRequest)
    guard let (meData, meResponse) = try? await session.data(for: meRequest),
      let http = meResponse as? HTTPURLResponse
    else { return .unreachable }
    if http.statusCode >= 500 { return .unreachable }
    guard let me = try? ABSJSON.decoder().decode(Me.self, from: meData), me.id == userId else {
      return .otherServer
    }
    return .same
  }
}
