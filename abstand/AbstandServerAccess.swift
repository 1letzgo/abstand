import CryptoKit
import Foundation
import Security

// Server-Zugang wie in stashy: selbstsignierte Zertifikate nur für lokale/private Hosts,
// frei definierbare HTTP-Header je Server (z. B. SSO- oder Reverse-Proxy-Token) im Keychain.

// MARK: - Custom HTTP headers

/// Ein frei definierbarer Header, der mit jedem Request an den eigenen Server geht.
nonisolated struct ServerHTTPHeader: Codable, Equatable, Hashable, Identifiable, Sendable {
  var id: UUID = UUID()
  var name: String
  var value: String

  init(id: UUID = UUID(), name: String, value: String) {
    self.id = id
    self.name = name
    self.value = value
  }

  /// Header, die URLSession / der Player selbst verwalten; sie zu setzen bricht Requests.
  /// `authorization` zusätzlich: der Bearer-Token der App darf nicht überschrieben werden.
  nonisolated static let reservedNames: Set<String> = [
    "host", "content-length", "content-type", "connection", "transfer-encoding",
    "upgrade", "range", "accept-encoding", "te", "trailer", "keep-alive", "proxy-connection",
    "authorization",
  ]

  nonisolated var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  nonisolated var trimmedValue: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Nur RFC-7230-Token-Zeichen, nicht reserviert, Wert vorhanden.
  nonisolated var isUsable: Bool {
    let n = trimmedName
    guard !n.isEmpty, !trimmedValue.isEmpty else { return false }
    guard !Self.reservedNames.contains(n.lowercased()) else { return false }
    let token = CharacterSet(
      charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    return n.unicodeScalars.allSatisfy { token.contains($0) }
      && !trimmedValue.contains("\n") && !trimmedValue.contains("\r")
  }

  /// Leere Zeilen werden stillschweigend verworfen; ungültige Namen meldet das Formular.
  nonisolated static func sanitized(_ headers: [ServerHTTPHeader]) -> [ServerHTTPHeader] {
    headers
      .filter { $0.isUsable }
      .map { ServerHTTPHeader(id: $0.id, name: $0.trimmedName, value: $0.trimmedValue) }
  }
}

/// Custom-Header je Server im Keychain (Werte sind oft SSO-Bypass-Tokens) — Schlüssel ist der
/// Origin des Servers (Schema + Host + Port), damit auch Login und weitere Accounts desselben
/// Servers sie nutzen. Gecacht: jeder Cover-Request liest sie.
nonisolated enum AbstandCustomHeadersStore {
  private static let service = "de.letzgo.abstand.customHeaders"
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: [ServerHTTPHeader]] = [:]

  /// `https://host:port` — `nil` für ungültige oder Datei-URLs.
  static func originKey(for url: URL) -> String? {
    guard !url.isFileURL, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
      !host.isEmpty
    else { return nil }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    return "\(scheme)://\(host):\(port)"
  }

  static func originKey(forServer raw: String) -> String? {
    ABSAPIClient.normalizeServerURL(raw).flatMap(originKey(for:))
  }

  static func load(forServer raw: String) -> [ServerHTTPHeader] {
    guard let key = originKey(forServer: raw) else { return [] }
    return load(originKey: key)
  }

  @discardableResult
  static func save(_ headers: [ServerHTTPHeader], forServer raw: String) -> Bool {
    guard let key = originKey(forServer: raw) else { return false }
    let clean = ServerHTTPHeader.sanitized(headers)
    // Erst Keychain schreiben, dann Cache setzen — würde der Cache vorher geleert, könnte ein
    // paralleles `load` noch die alten Header aus dem Keychain lesen und wieder cachen.
    guard !clean.isEmpty else {
      let ok = delete(originKey: key)
      lock.lock(); cache[key] = ok ? [] : nil; lock.unlock()
      return ok
    }
    guard let data = try? ABSJSON.encoder().encode(clean) else { return false }
    let attributes: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let updateStatus = SecItemUpdate(baseQuery(account: key) as CFDictionary, attributes as CFDictionary)
    var ok = updateStatus == errSecSuccess
    if updateStatus == errSecItemNotFound {
      var addQuery = baseQuery(account: key)
      attributes.forEach { addQuery[$0.key] = $0.value }
      ok = SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }
    // Bei Fehlschlag Cache verwerfen, damit der nächste Zugriff den tatsächlichen Keychain-Stand liest.
    lock.lock(); cache[key] = ok ? clean : nil; lock.unlock()
    return ok
  }

  /// Header für einen Request an `url` — nur, wenn er an einen Server mit gespeicherten Headern
  /// geht. Fremde Hosts (Apple-Podcast-Verzeichnis, Feed-Cover) bekommen sie nie.
  static func headers(for url: URL) -> [String: String] {
    guard let key = originKey(for: url) else { return [:] }
    return load(originKey: key).reduce(into: [:]) { $0[$1.name] = $1.value }
  }

  /// Setzt die Header in `request` (vorhandene App-Header wie `Authorization` bleiben unangetastet).
  static func apply(to request: inout URLRequest) {
    guard let url = request.url else { return }
    for (name, value) in headers(for: url) where request.value(forHTTPHeaderField: name) == nil {
      request.setValue(value, forHTTPHeaderField: name)
    }
  }

  /// Weiterleitung auf ein anderes Ziel: Custom-Header und Refresh-Token des ursprünglichen Servers
  /// entfernen (URLSession nimmt nur `Authorization` selbst heraus). Hat das neue Ziel eigene
  /// gespeicherte Header, bekommt es diese.
  /// - Parameter authorization: Bearer der ursprünglichen Anfrage; bleibt nur zwischen den zwei Adressen
  ///   des eigenen Servers erhalten, nie beim Wechsel von https auf http.
  static func sanitizeRedirect(
    _ request: URLRequest, from source: URL?, authorization: String? = nil
  ) -> URLRequest {
    guard let source, let target = request.url, !isSameServer(source, target) else { return request }
    var clean = request
    for name in headers(for: source).keys { clean.setValue(nil, forHTTPHeaderField: name) }
    clean.setValue(nil, forHTTPHeaderField: "x-refresh-token")
    clean.setValue(nil, forHTTPHeaderField: "Authorization")
    let downgrades = source.scheme?.lowercased() == "https" && target.scheme?.lowercased() != "https"
    if let authorization, !downgrades, ServerAddressRouter.shared.isPaired(source, target) {
      clean.setValue(authorization, forHTTPHeaderField: "Authorization")
    }
    apply(to: &clean)
    return clean
  }

  /// Gleicher Origin — oder derselbe Host, der nur von http auf https umleitet (Standard-Ports).
  static func isSameServer(_ source: URL, _ target: URL) -> Bool {
    guard let a = originKey(for: source), let b = originKey(for: target) else { return false }
    if a == b { return true }
    guard let host = source.host?.lowercased(), host == target.host?.lowercased() else { return false }
    return a == "http://\(host):80" && b == "https://\(host):443"
  }

  private static func load(originKey key: String) -> [ServerHTTPHeader] {
    lock.lock()
    if let cached = cache[key] {
      lock.unlock()
      return cached
    }
    lock.unlock()
    var query = baseQuery(account: key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    var loaded: [ServerHTTPHeader] = []
    if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
      // `ABSJSON.decoder()` ändert nur die Datumsstrategie — `ServerHTTPHeader` hat keine Daten,
      // bereits gespeicherte Einträge (früher mit `JSONEncoder()` geschrieben) lesen sich unverändert.
      let decoded = try? ABSJSON.decoder().decode([ServerHTTPHeader].self, from: data)
    {
      loaded = decoded
    }
    // Nur cachen, wenn nicht inzwischen ein `save` den neuen Stand eingetragen hat.
    lock.lock()
    defer { lock.unlock() }
    if let newer = cache[key] { return newer }
    cache[key] = loaded
    return loaded
  }

  @discardableResult
  private static func delete(originKey key: String) -> Bool {
    let status = SecItemDelete(baseQuery(account: key) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }

  private static func baseQuery(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }
}

// MARK: - Self-signed certificates

extension Notification.Name {
  /// Ein lokaler Server zeigt ein anderes selbstsigniertes Zertifikat als beim ersten Kontakt.
  /// `userInfo`: `server` (host:port) und `fingerprint` (neues Zertifikat).
  static let abstandServerCertificateChanged = Notification.Name("abstand_server_certificate_changed")
}

/// Merkt sich je Server (host:port) das erste selbstsignierte Zertifikat. Nur der SHA-256-Fingerabdruck,
/// kein Geheimnis — darum UserDefaults.
nonisolated enum AbstandCertificateStore {
  enum Verdict: Equatable, Sendable { case trusted, changed }

  private static let defaultsKey = "abstand_trusted_certificates_v1"
  private static let lock = NSLock()
  /// Vom Nutzer abgelehnte neue Zertifikate — bis zum nächsten Login/App-Start nicht erneut fragen.
  nonisolated(unsafe) private static var declined: Set<String> = []

  static func serverKey(host: String, port: Int) -> String { "\(host.lowercased()):\(port)" }

  static func fingerprint(of trust: SecTrust) -> String? {
    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first
    else { return nil }
    let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Erster Kontakt: merken und vertrauen. Danach nur noch dasselbe Zertifikat.
  static func check(server: String, fingerprint: String) -> Verdict {
    lock.lock()
    defer { lock.unlock() }
    var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    guard let known = map[server] else {
      map[server] = fingerprint
      UserDefaults.standard.set(map, forKey: defaultsKey)
      return .trusted
    }
    return known == fingerprint ? .trusted : .changed
  }

  /// Gemerkter Fingerabdruck — nur lesen, nichts merken.
  static func known(server: String) -> String? {
    (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String])?[server]
  }

  /// Server, für den ein selbstsigniertes Zertifikat gemerkt ist.
  static func usesSelfSigned(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https", let host = url.host else { return false }
    let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    return map[serverKey(host: host, port: url.port ?? 443)] != nil
  }

  static func trust(server: String, fingerprint: String) {
    lock.lock()
    defer { lock.unlock() }
    var map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    map[server] = fingerprint
    UserDefaults.standard.set(map, forKey: defaultsKey)
  }

  static func decline(server: String, fingerprint: String) {
    lock.lock()
    declined.insert(server + "|" + fingerprint)
    lock.unlock()
  }

  static func isDeclined(server: String, fingerprint: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return declined.contains(server + "|" + fingerprint)
  }

  /// Vor einer ausdrücklichen Anmeldung: Frage darf wieder erscheinen.
  static func resetDeclined() {
    lock.lock()
    declined.removeAll()
    lock.unlock()
  }
}

/// Akzeptiert selbstsignierte Zertifikate nur für lokale / private Server — und dort nur das beim ersten
/// Kontakt gemerkte (`AbstandCertificateStore`). Jeder öffentliche Host — Domain oder IP — fällt auf die
/// normale TLS-Prüfung zurück, damit nichts aus dem Internet ein gefälschtes Zertifikat vorlegen kann.
/// Entfernt außerdem Server-Geheimnisse aus Weiterleitungen auf fremde Hosts.
nonisolated final class AbstandTrustDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate,
  @unchecked Sendable
{
  static let shared = AbstandTrustDelegate()

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    Self.handle(challenge, completionHandler: completionHandler)
  }

  /// Manche Sessions (WebSocket, Downloads) liefern die Challenge pro Task statt pro Session.
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    Self.handle(challenge, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(
      AbstandCustomHeadersStore.sanitizeRedirect(
        request, from: task.originalRequest?.url ?? response.url,
        authorization: task.originalRequest?.value(forHTTPHeaderField: "Authorization")))
  }

  static func handle(
    _ challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      acceptsSelfSigned(host: challenge.protectionSpace.host)
    else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    // Gültiges Zertifikat (öffentliche CA oder auf dem Gerät installierte eigene CA): nichts merken,
    // eine normale Erneuerung darf keine Warnung auslösen.
    if SecTrustEvaluateWithError(trust, nil) {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    guard let fingerprint = AbstandCertificateStore.fingerprint(of: trust) else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    let server = AbstandCertificateStore.serverKey(
      host: challenge.protectionSpace.host, port: challenge.protectionSpace.port)
    switch AbstandCertificateStore.check(server: server, fingerprint: fingerprint) {
    case .trusted:
      completionHandler(.useCredential, URLCredential(trust: trust))
    case .changed:
      if !AbstandCertificateStore.isDeclined(server: server, fingerprint: fingerprint) {
        NotificationCenter.default.post(
          name: .abstandServerCertificateChanged, object: nil,
          userInfo: ["server": server, "fingerprint": fingerprint])
      }
      completionHandler(.cancelAuthenticationChallenge, nil)
    }
  }

  /// `true` für Hosts, die nur aus dem lokalen Netz erreichbar sind: Loopback, mDNS (`.local`),
  /// die privaten IPv4-Bereiche, der CGNAT-Bereich von Tailscale und private / link-local IPv6.
  static func acceptsSelfSigned(host: String) -> Bool {
    var normalizedHost = host.lowercased()
    // URL-Hosts können IPv6-Klammern und eine Zone-ID tragen („[fe80::1%en0]“).
    normalizedHost = normalizedHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if let zone = normalizedHost.firstIndex(of: "%") {
      normalizedHost = String(normalizedHost[..<zone])
    }

    if normalizedHost == "localhost" || normalizedHost.hasSuffix(".local") { return true }
    if normalizedHost.contains(":") { return isLocalIPv6(normalizedHost) }

    // Genau vier rein numerische Labels — `10.0.0.1.example.com` oder `192.168.1.5.nip.io` sind
    // öffentliche Namen und dürfen nicht als private IP durchgehen.
    let labels = normalizedHost.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count == 4,
      labels.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } })
    else { return false }
    let octets = labels.compactMap { Int($0) }
    guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
    switch (octets[0], octets[1]) {
    case (127, _), (10, _): return true
    case (192, 168): return true
    case (172, 16...31): return true
    // 100.64.0.0/10 — Carrier-Grade-NAT, der Bereich, den Tailscale vergibt.
    case (100, 64...127): return true
    default: return false
    }
  }

  /// `::1`, Unique-Local `fc00::/7` (fc…, fd…) und Link-Local `fe80::/10` (fe8…–feb…).
  private static func isLocalIPv6(_ host: String) -> Bool {
    if host == "::1" { return true }
    let firstGroup =
      host.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
    guard !firstGroup.isEmpty, let value = UInt16(firstGroup, radix: 16) else { return false }
    if value & 0xFE00 == 0xFC00 { return true }
    if value & 0xFFC0 == 0xFE80 { return true }
    return false
  }
}
