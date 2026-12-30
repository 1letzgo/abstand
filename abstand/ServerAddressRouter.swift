import Foundation

extension Notification.Name {
  /// Die benutzte Adresse eines Servers hat gewechselt. `userInfo`: `primary` (Hauptadresse).
  static let abstandServerAddressChanged = Notification.Name("abstand_server_address_changed")
}

/// Zweite Adresse je Server (z. B. zu Hause / unterwegs). Die Hauptadresse bleibt überall die Identität
/// (Accounts, Datenbank, Downloads); hier wird nur entschieden, wohin Anfragen tatsächlich gehen.
///
/// Geprüft wird bei Netzwechsel, Rückkehr in den Vordergrund und Verbindungsfehlern: `GET /status` an
/// beide Adressen, ohne Anmeldedaten. Die private Adresse hat Vorrang.
nonisolated final class ServerAddressRouter: @unchecked Sendable {
  static let shared = ServerAddressRouter()

  private struct Entry {
    let primary: URL
    let alternate: URL
    var active: URL
    /// Netz-Generation der letzten Prüfung; kleiner als `generation` = Prüfung fällig.
    var checkedGeneration = 0
    var running: Task<URL, Never>?
  }

  private static let probeTimeout: TimeInterval = 2.5
  /// So lange wartet die bevorzugte Adresse noch, wenn die andere schon geantwortet hat.
  private static let preferredHeadStart: Duration = .milliseconds(800)

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private var generation = 1

  private static func key(_ url: URL) -> String {
    var s = url.absoluteString.lowercased()
    while s.hasSuffix("/") { s.removeLast() }
    return s
  }

  // MARK: - Konfiguration

  /// Adresspaare setzen; laufende Auswahl bleibt erhalten, solange sich das Paar nicht ändert.
  func configure(_ pairs: [(primary: URL, alternate: URL)]) {
    lock.lock()
    defer { lock.unlock() }
    var next: [String: Entry] = [:]
    for pair in pairs {
      let key = Self.key(pair.primary)
      guard next[key] == nil, Self.key(pair.alternate) != key else { continue }
      if let old = entries[key], Self.key(old.alternate) == Self.key(pair.alternate) {
        next[key] = old
      } else {
        next[key] = Entry(primary: pair.primary, alternate: pair.alternate, active: pair.primary)
      }
    }
    entries = next
  }

  // MARK: - Lesen

  /// Adresse, an die Anfragen gerade gehen — ohne zweite Adresse immer die Hauptadresse.
  func activeURL(for primary: URL) -> URL {
    lock.lock()
    defer { lock.unlock() }
    return entries[Self.key(primary)]?.active ?? primary
  }

  /// Adresse zum Weitergeben (Teilen-Link): die öffentlich erreichbare.
  func publicURL(for primary: URL) -> URL {
    lock.lock()
    let entry = entries[Self.key(primary)]
    lock.unlock()
    guard let entry else { return primary }
    return Self.isPrivate(entry.primary) && !Self.isPrivate(entry.alternate)
      ? entry.alternate : entry.primary
  }

  /// `true`, wenn beide URLs zu den zwei Adressen desselben Servers gehören.
  func isPaired(_ a: URL, _ b: URL) -> Bool {
    guard let x = AbstandCustomHeadersStore.originKey(for: a),
      let y = AbstandCustomHeadersStore.originKey(for: b), x != y
    else { return false }
    lock.lock()
    defer { lock.unlock() }
    return entries.values.contains { entry in
      let own = [entry.primary, entry.alternate].compactMap(AbstandCustomHeadersStore.originKey(for:))
      return own.contains(x) && own.contains(y)
    }
  }

  /// Anfrage auf die aktive Adresse umschreiben, falls sie noch auf die andere zeigt. Eigene Header
  /// gelten je Adresse und werden dabei ausgetauscht.
  func rebase(_ request: URLRequest, primary: URL) -> URLRequest {
    lock.lock()
    let entry = entries[Self.key(primary)]
    lock.unlock()
    guard let entry, let url = request.url else { return request }
    let inactive = Self.key(entry.active) == Self.key(entry.primary) ? entry.alternate : entry.primary
    guard let moved = Self.move(url, from: inactive, to: entry.active) else { return request }
    var next = request
    for name in AbstandCustomHeadersStore.headers(for: url).keys {
      next.setValue(nil, forHTTPHeaderField: name)
    }
    next.url = moved
    AbstandCustomHeadersStore.apply(to: &next)
    return next
  }

  private static func move(_ url: URL, from old: URL, to new: URL) -> URL? {
    let oldBase = key(old)
    let text = url.absoluteString
    guard text.lowercased().hasPrefix(oldBase) else { return nil }
    let rest = text.dropFirst(oldBase.count)
    guard rest.isEmpty || rest.hasPrefix("/") || rest.hasPrefix("?") else { return nil }
    var base = new.absoluteString
    while base.hasSuffix("/") { base.removeLast() }
    return URL(string: base + rest)
  }

  // MARK: - Prüfen

  /// Netz hat gewechselt: beim nächsten Zugriff neu prüfen.
  func invalidate() {
    lock.lock()
    generation += 1
    lock.unlock()
  }

  /// Aktive Adresse; prüft vorher, falls sich das Netz seit der letzten Prüfung geändert hat.
  @discardableResult
  func ensureEvaluated(_ primary: URL) async -> URL {
    await evaluate(primary, force: false)
  }

  /// Nach einem Verbindungsfehler auf jeden Fall neu prüfen.
  func reevaluate(_ primary: URL) async -> URL {
    await evaluate(primary, force: true)
  }

  private func evaluate(_ primary: URL, force: Bool) async -> URL {
    let key = Self.key(primary)
    guard let step = nextStep(key: key, force: force) else { return primary }
    switch step {
    case .done(let url): return url
    case .wait(let task): return await task.value
    }
  }

  private enum Step { case done(URL), wait(Task<URL, Never>) }

  private func nextStep(key: String, force: Bool) -> Step? {
    lock.lock()
    defer { lock.unlock() }
    guard var entry = entries[key] else { return nil }
    if let running = entry.running { return .wait(running) }
    if !force, entry.checkedGeneration == generation { return .done(entry.active) }
    let snapshot = entry
    let checking = generation
    let task = Task<URL, Never> { [self] in
      let winner = await Self.pick(snapshot)
      return finish(key: key, winner: winner, alternate: snapshot.alternate, generation: checking)
    }
    entry.running = task
    entries[key] = entry
    return .wait(task)
  }

  private func finish(key: String, winner: URL?, alternate: URL, generation checked: Int) -> URL {
    lock.lock()
    guard var entry = entries[key], Self.key(entry.alternate) == Self.key(alternate) else {
      let fallback = entries[key]?.active ?? entries[key]?.primary
      lock.unlock()
      return fallback ?? winner ?? alternate
    }
    let previous = entry.active
    entry.running = nil
    entry.checkedGeneration = checked
    // Keine Adresse erreichbar: bei der bisherigen bleiben.
    if let winner { entry.active = winner }
    entries[key] = entry
    lock.unlock()
    if entry.active != previous {
      let primary = entry.primary.absoluteString
      DispatchQueue.main.async {
        NotificationCenter.default.post(
          name: .abstandServerAddressChanged, object: nil, userInfo: ["primary": primary])
      }
    }
    return entry.active
  }

  private enum ProbeEvent { case preferred(Bool), other(Bool), headStartOver }

  private static func pick(_ entry: Entry) async -> URL? {
    let alternateFirst = isPrivate(entry.alternate) && !isPrivate(entry.primary)
    let preferred = alternateFirst ? entry.alternate : entry.primary
    let other = alternateFirst ? entry.primary : entry.alternate
    return await withTaskGroup(of: ProbeEvent.self) { group in
      group.addTask { .preferred(await isAudiobookshelf(at: preferred)) }
      group.addTask { .other(await isAudiobookshelf(at: other)) }
      defer { group.cancelAll() }
      var preferredFailed = false
      var otherWorks: Bool?
      for await event in group {
        switch event {
        case .preferred(true): return preferred
        case .preferred(false):
          preferredFailed = true
          if let otherWorks { return otherWorks ? other : nil }
        case .other(let works):
          otherWorks = works
          if preferredFailed { return works ? other : nil }
          if works {
            group.addTask {
              try? await Task.sleep(for: preferredHeadStart)
              return .headStartOver
            }
          }
        case .headStartOver:
          return other
        }
      }
      return nil
    }
  }

  static func isPrivate(_ url: URL) -> Bool {
    AbstandTrustDelegate.acceptsSelfSigned(host: url.host ?? "")
  }

  private struct Status: Decodable { let app: String? }

  private static let probeSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = false
    config.timeoutIntervalForRequest = probeTimeout
    config.timeoutIntervalForResource = probeTimeout
    config.urlCache = nil
    return URLSession(configuration: config, delegate: QuietTrustDelegate(), delegateQueue: nil)
  }()

  /// Antwortet dort ein Audiobookshelf-Server? Nur die eigenen Header dieser Adresse, nie das Token.
  static func isAudiobookshelf(at base: URL) async -> Bool {
    var req = URLRequest(url: base.appendingPathComponent("status"), timeoutInterval: probeTimeout)
    req.cachePolicy = .reloadIgnoringLocalCacheData
    AbstandCustomHeadersStore.apply(to: &req)
    guard let (data, resp) = try? await probeSession.data(for: req),
      (resp as? HTTPURLResponse)?.statusCode == 200,
      let status = try? ABSJSON.decoder().decode(Status.self, from: data)
    else { return false }
    return status.app?.lowercased() == "audiobookshelf"
  }

  /// Wie `AbstandTrustDelegate`, aber still: merkt sich kein Zertifikat und fragt nicht nach.
  private final class QuietTrustDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
      _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      let space = challenge.protectionSpace
      guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
        let trust = space.serverTrust, AbstandTrustDelegate.acceptsSelfSigned(host: space.host),
        !SecTrustEvaluateWithError(trust, nil)
      else {
        completionHandler(.performDefaultHandling, nil)
        return
      }
      let server = AbstandCertificateStore.serverKey(host: space.host, port: space.port)
      guard let fingerprint = AbstandCertificateStore.fingerprint(of: trust),
        AbstandCertificateStore.known(server: server).map({ $0 == fingerprint }) ?? true
      else {
        completionHandler(.cancelAuthenticationChallenge, nil)
        return
      }
      completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(
        AbstandCustomHeadersStore.sanitizeRedirect(
          request, from: task.originalRequest?.url ?? response.url))
    }
  }
}
