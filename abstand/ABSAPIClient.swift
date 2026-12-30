import Foundation

/// 401 vom Server — Token abgelaufen/invalid. Wird zentral in `ABSAPIClient` erkannt und
/// von `AppModel` per Observer gemeldet (statt stiller Auth-Fails in einzelnen Call-Sites).
extension Notification.Name {
  static let abstandSessionUnauthorized = Notification.Name("abstand_session_unauthorized")
  /// Access-/Refresh-Token wurden erneuert (`/auth/refresh`). `userInfo`: `serverURL`, `accessToken`, `refreshToken`.
  static let abstandSessionTokensRefreshed = Notification.Name("abstand_session_tokens_refreshed")
}

enum ABSAPIError: LocalizedError {
  case invalidURL
  case httpStatus(Int, String?)
  case unauthorized(String?)
  case decoding(Error)
  case emptyBody

  var errorDescription: String? {
    switch self {
    case .invalidURL: return String(localized: "Invalid server URL")
    case .httpStatus(let code, let body):
      if let body, !body.isEmpty { return String(localized: "Server error \(code): \(body)") }
      return String(localized: "Server error \(code)")
    case .unauthorized(let body):
      if let body, !body.isEmpty { return String(localized: "Session expired (401): \(body)") }
      return String(localized: "Session expired (401) — please sign in again.")
    case .decoding(let e): return String(localized: "Could not read response: \(e.localizedDescription)")
    case .emptyBody: return String(localized: "Empty server response")
    }
  }
}

/// Bricht eine Anfrage ab, die zu lange auf eine Verbindung wartet (pro Anfrage eine Instanz).
private final class ConnectivityWaitLimiter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private static let limit: TimeInterval = 8
  private let lock = NSLock()
  private var didGiveUp = false

  var gaveUp: Bool { lock.withLock { didGiveUp } }

  func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.limit) { [weak self, weak task] in
      guard let self, let task, task.state == .running, task.response == nil else { return }
      self.lock.withLock { self.didGiveUp = true }
      task.cancel()
    }
  }
}

actor ABSAPIClient {
  /// Hauptadresse = Identität des Servers. Anfragen gehen an `activeBaseURL`.
  private let baseURL: URL
  private var activeBaseURL: URL { ServerAddressRouter.shared.activeURL(for: baseURL) }
  private var token: String
  /// Rotierendes Refresh-Token (neues JWT-Auth ab Server v2.26); `nil` auf alten Servern / Legacy-Sessions.
  private var refreshToken: String?
  /// Single-Flight: parallele 401er teilen sich einen Refresh (das Token rotiert pro Aufruf).
  private var refreshTask: Task<Bool, Never>?
  /// Letzter fehlgeschlagener Refresh — Backoff, damit offline nicht jeder Request auf `/auth/refresh` wartet.
  private var lastRefreshFailureAt: Date?
  private static let refreshFailureBackoff: TimeInterval = 60
  private let decoder = ABSJSON.decoder()
  private let encoder = ABSJSON.encoder()
  private let urlSession: URLSession
  /// Für Wiedergabe und Hörposition: sofort scheitern statt auf eine Verbindung zu warten. `urlSession` hält
  /// Anfragen bei ausgeschaltetem Server bis zu einer Stunde fest, die Hörzeit darin wäre so lange nur im Speicher.
  private let listeningSession: URLSession
  /// Eigene Session für eBook-/PDF-Downloads (Hörbücher: `AudioFileDownloader`), damit große Dateien
  /// API-Aufrufe nicht blockieren.
  private lazy var ebookDownloadURLSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.waitsForConnectivity = true
    cfg.timeoutIntervalForRequest = 60
    cfg.timeoutIntervalForResource = 3_600
    return URLSession(configuration: cfg, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
  }()

  init(baseURL: URL, token: String, refreshToken: String? = nil) {
    self.baseURL = baseURL
    self.token = token
    let trimmedRefresh = refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.refreshToken = trimmedRefresh.isEmpty ? nil : trimmedRefresh
    let cfg = URLSessionConfiguration.default
    // Bootstrap-Polling durch URLSession übernehmen — Requests warten im Queue, bis ein Interface up ist
    // (vgl. ios-networking-Skill: `waitsForConnectivity = true`). Gewinnt Dead-Time beim Kaltstart.
    cfg.waitsForConnectivity = true
    // Deutlich kürzer als 120 s, damit Offline-Fallback bei Bootstrap schneller greift; große Downloads
    // setzen eigene `URLRequest.timeoutInterval`-Overrides.
    cfg.timeoutIntervalForRequest = 12
    cfg.timeoutIntervalForResource = 3_600
    // Selbstsignierte Zertifikate nur für lokale/private Server (wie stashy).
    self.urlSession = URLSession(configuration: cfg, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForResource = 60
    self.listeningSession = URLSession(configuration: cfg, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
  }


  func setToken(_ newToken: String) {
    token = newToken
  }

  func currentToken() -> String {
    token
  }

  func setRefreshToken(_ newToken: String?) {
    let trimmed = newToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    refreshToken = trimmed.isEmpty ? nil : trimmed
  }

  /// Rotierte Tokens eines anderen Clients derselben Session übernehmen — Compare-and-Swap: nur wenn
  /// dieser Client noch das Refresh-Token hält, das rotiert wurde. Sonst (schon neuer, anderer Account,
  /// verspätete Notification) bleibt der Stand unangetastet, damit nichts zurückrollt.
  /// - Returns: `true`, wenn übernommen wurde.
  @discardableResult
  func adoptRotatedTokens(accessToken: String, refreshToken newRefresh: String, previousRefreshToken: String) -> Bool {
    let access = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
    let previous = previousRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !access.isEmpty, !previous.isEmpty, refreshToken == previous else { return false }
    token = access
    let rotated = newRefresh.trimmingCharacters(in: .whitespacesAndNewlines)
    if !rotated.isEmpty { refreshToken = rotated }
    return true
  }

  /// Nach erneuter Anmeldung desselben Users: Tokens dieser Instanz ersetzen, damit Player und Downloads,
  /// die den Client halten, ohne Neuaufbau weiterlaufen.
  /// - Parameter onlyReplacing: nur ersetzen, wenn der Client noch dieses Access-Token hält.
  func replaceSession(accessToken: String, refreshToken newRefresh: String, onlyReplacing expected: String? = nil) {
    if let expected, token != expected { return }
    token = accessToken
    setRefreshToken(newRefresh)
    lastRefreshFailureAt = nil
  }

  nonisolated enum SessionProbe: Sendable { case valid, rejected, unknown }

  /// Prüft nach einem 401, ob die Session wirklich tot ist. `rejected` nur, wenn der Server das Token
  /// ablehnt und kein (gültiges) Refresh-Token mehr da ist — ein Netzfehler beim Erneuern ist kein Ablauf.
  /// Meldet selbst kein `abstandSessionUnauthorized` (sonst Endlosschleife).
  func probeSession() async -> SessionProbe {
    guard let req = try? authorizedRequest(path: "api/me"),
      let (_, resp) = try? await authedData(for: req),
      let http = resp as? HTTPURLResponse
    else { return .unknown }
    if (200 ..< 300).contains(http.statusCode) { return .valid }
    return http.statusCode == 401 && refreshToken == nil ? .rejected : .unknown
  }

  /// Bearer, der garantiert nicht kurz vor dem Ablauf steht (z. B. für die Socket-Auth).
  /// - Parameter rejected: vom Server abgelehnter Bearer — ist er noch der aktuelle, wird ohne
  ///   Backoff erneuert; wurde inzwischen erneuert, kommt direkt der neue zurück.
  func freshBearerToken(rejecting rejected: String? = nil) async -> String {
    if let rejected, !rejected.isEmpty, rejected == token {
      _ = await refreshTokens(respectingBackoff: false)
    } else {
      await refreshIfExpiringSoon()
    }
    return token
  }

  // MARK: - JWT-Refresh

  /// Vorlauf vor Ablauf, ab dem proaktiv erneuert wird (vermeidet 401 mitten in Download/Sync).
  private static let accessTokenRefreshLeeway: TimeInterval = 120

  /// `exp`-Claim eines JWT; `nil` bei Legacy-Token ohne Ablauf oder unlesbarem Payload.
  nonisolated static func jwtExpiry(of jwt: String) -> Date? {
    let parts = jwt.split(separator: ".")
    guard parts.count == 3 else { return nil }
    var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64.append("=") }
    guard let data = Data(base64Encoded: b64),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let exp = (obj["exp"] as? NSNumber)?.doubleValue
    else { return nil }
    return Date(timeIntervalSince1970: exp)
  }

  /// Erneuert das Access-Token, wenn es bald abläuft. No-op ohne Refresh-Token oder ohne `exp`.
  private func refreshIfExpiringSoon() async {
    guard refreshToken != nil, let exp = Self.jwtExpiry(of: token) else { return }
    if exp.timeIntervalSinceNow < Self.accessTokenRefreshLeeway {
      // Proaktiv mit Backoff: offline soll nicht jeder Request erst auf `/auth/refresh` warten.
      _ = await refreshTokens(respectingBackoff: true)
    }
  }

  /// `POST /auth/refresh` mit `x-refresh-token`. Liefert `true`, wenn ein neues Access-Token gesetzt wurde.
  /// Ohne Backoff — nach einem echten 401 muss immer erneuert werden dürfen.
  @discardableResult
  func refreshTokens() async -> Bool {
    await refreshTokens(respectingBackoff: false)
  }

  /// - Parameter respectingBackoff: nur der proaktive Pfad wartet den Backoff nach einem
  ///   fehlgeschlagenen Refresh ab; ein 401 versucht es immer (sonst wird ein gültiges
  ///   Refresh-Token nach einem Netzfehler eine Minute lang zum Re-Login).
  private func refreshTokens(respectingBackoff: Bool) async -> Bool {
    if let running = refreshTask { return await running.value }
    guard let current = refreshToken else { return false }
    if respectingBackoff, let failed = lastRefreshFailureAt,
      Date().timeIntervalSince(failed) < Self.refreshFailureBackoff
    {
      return false
    }
    let base = baseURL
    let task = Task<Bool, Never> { [weak self] in
      guard let self else { return false }
      return await self.performRefresh(refreshToken: current, base: base)
    }
    refreshTask = task
    let ok = await task.value
    // Nur den eigenen Task austragen — nach dem Resume kann schon ein neuer laufen.
    if refreshTask == task { refreshTask = nil }
    lastRefreshFailureAt = ok ? nil : Date()
    return ok
  }

  private func performRefresh(refreshToken current: String, base: URL) async -> Bool {
    var req = URLRequest(url: base.appendingPathComponent("auth/refresh"), timeoutInterval: 20)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue(current, forHTTPHeaderField: "x-refresh-token")
    let active = await ServerAddressRouter.shared.ensureEvaluated(base)
    req.url = active.appendingPathComponent("auth/refresh")
    AbstandCustomHeadersStore.apply(to: &req)
    guard let (data, resp) = try? await Self.loginSession.data(for: req),
      let http = resp as? HTTPURLResponse
    else { return false }
    guard (200 ..< 300).contains(http.statusCode) else {
      // 401 = Refresh-Token ungültig/abgelaufen → verwerfen, damit der nächste 401 sauber zum Re-Login führt.
      // Andere Fehler (Netz, 5xx, Rate-Limit) lassen das Token stehen.
      // Nur verwerfen, wenn es noch das gesendete ist — inzwischen übernommene neuere Tokens bleiben.
      if http.statusCode == 401, refreshToken == current { refreshToken = nil }
      return false
    }
    guard let res = try? decoder.decode(ABSLoginResponse.self, from: data),
      let access = res.user.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), !access.isEmpty
    else { return false }
    token = access
    if let rotated = res.user.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines), !rotated.isEmpty {
      refreshToken = rotated
    }
    NotificationCenter.default.post(
      name: .abstandSessionTokensRefreshed,
      object: nil,
      userInfo: [
        "serverURL": base.absoluteString,
        "accessToken": access,
        "refreshToken": refreshToken ?? "",
        // Identifiziert die Session, die erneuert wurde — AppModel übernimmt nur, wenn es seine eigene ist.
        "previousRefreshToken": current,
      ]
    )
    return true
  }

  /// Zentraler Daten-Request: proaktiver Refresh, bei 401 einmal erneuern und mit neuem Bearer wiederholen.
  /// Bleibt es bei 401, meldet `throwForStatus` wie bisher `abstandSessionUnauthorized`.
  private func authedData(for request: URLRequest) async throws -> (Data, URLResponse) {
    await ServerAddressRouter.shared.ensureEvaluated(baseURL)
    await refreshIfExpiringSoon()
    var req = ServerAddressRouter.shared.rebase(request, primary: baseURL)
    let session = Self.isListeningRequest(request) ? listeningSession : urlSession
    let sentBearer = token
    if req.value(forHTTPHeaderField: "Authorization") != nil {
      req.setValue("Bearer \(sentBearer)", forHTTPHeaderField: "Authorization")
    }
    let (data, resp): (Data, URLResponse)
    do {
      (data, resp) = try await Self.data(for: req, in: session)
    } catch {
      // Adresse nicht (mehr) erreichbar: neu prüfen und einmal über die andere wiederholen.
      guard Self.mayRetryOnOtherAddress(error, method: req.httpMethod ?? "GET") else { throw error }
      let failed = req.url
      _ = await ServerAddressRouter.shared.reevaluate(baseURL)
      req = ServerAddressRouter.shared.rebase(req, primary: baseURL)
      guard req.url != failed, !Task.isCancelled else { throw error }
      (data, resp) = try await Self.data(for: req, in: session)
    }
    guard let http = resp as? HTTPURLResponse, http.statusCode == 401,
      req.value(forHTTPHeaderField: "Authorization") != nil,
      await renewBearerAfter401(sentBearer: sentBearer)
    else { return (data, resp) }
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return try await Self.data(for: req, in: session)
  }

  /// `waitsForConnectivity` überbrückt kurze Funklöcher. Ist der Server ganz weg, würde die Anfrage bis zu
  /// einer Stunde hängen und mit ihr App-Start und Offline-Erkennung: nach kurzer Wartezeit als Timeout melden.
  private static func data(for request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
    let limiter = ConnectivityWaitLimiter()
    do {
      return try await session.data(for: request, delegate: limiter)
    } catch {
      throw limiter.gaveUp && !Task.isCancelled ? URLError(.timedOut) : error
    }
  }

  private static func isListeningRequest(_ request: URLRequest) -> Bool {
    guard let path = request.url?.path else { return false }
    return path.contains("/api/session/") || path.contains("/api/me/progress/")
      || (path.contains("/api/items/") && path.contains("/play") && request.httpMethod == "POST")
  }

  /// Wiederholen nur, wenn die Anfrage den Server sicher nicht erreicht hat; lesende und setzende
  /// Anfragen auch nach Abbruch/Timeout. Sonst könnte Hörzeit doppelt gezählt werden.
  private static func mayRetryOnOtherAddress(_ error: Error, method: String) -> Bool {
    guard let code = (error as? URLError)?.code else { return false }
    switch code {
    case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
      .serverCertificateUntrusted, .serverCertificateHasBadDate, .appTransportSecurityRequiresSecureConnection:
      return true
    case .timedOut, .networkConnectionLost, .notConnectedToInternet:
      return method == "GET" || method == "PATCH"
    default: return false
    }
  }

  /// Nach 401: `true`, wenn mit neuem Bearer wiederholt werden soll. Wurde das Token seit dem Senden
  /// schon erneuert (paralleler Request), direkt wiederholen statt ein zweites Mal zu refreshen.
  private func renewBearerAfter401(sentBearer: String) async -> Bool {
    if token != sentBearer { return true }
    return await refreshTokens(respectingBackoff: false)
  }

  /// Für Download-Schleifen: `true`, wenn nach 401 erneuert wurde und der Versuch wiederholt werden soll.
  private func shouldRetryDownloadAfterRefresh(_ http: HTTPURLResponse, temp: URL, sentBearer: String) async -> Bool {
    guard http.statusCode == 401, await renewBearerAfter401(sentBearer: sentBearer) else { return false }
    try? FileManager.default.removeItem(at: temp)
    return true
  }

  func publicStreamURL(sessionId: String, trackIndex: Int) throws -> URL {
    try buildURL(path: "public/session/\(sessionId)/track/\(trackIndex)", query: [:])
  }

  /// Direkter Dateidownload (wie AudioBooth/ABS-Web); zuverlässiger als Session-Stream für lokale Kopien.
  func itemFileDownloadURL(itemId: String, ino: String) throws -> URL {
    try buildURL(path: "api/items/\(itemId)/file/\(ino)/download", query: [:])
  }

  /// Kleine Begleitdatei eines Titels (Untertitel) direkt in den Speicher.
  func itemFileData(itemId: String, ino: String) async throws -> Data {
    let req = try authorizedRequest(path: "api/items/\(itemId)/file/\(ino)/download", query: [:])
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  /// E-Book- oder PDF-Datei eines Hörbuchs herunterladen.
  func downloadEbookFile(
    itemId: String,
    ino: String,
    format: ABSEbookFormat,
    to suggestedDestination: URL
  ) async throws -> URL {
    let dir = suggestedDestination.deletingLastPathComponent()
    let stem = suggestedDestination.deletingPathExtension().lastPathComponent
    let dest = dir.appendingPathComponent("\(stem).\(format.fileExtension)")
    var lastError: Error?
    // Ein Retry nach Token-Refresh zählt nicht als Versuch (sonst scheitert ein 401 im letzten
    // Versuch trotz erfolgreichem Refresh mit „Empty server response“).
    var attemptLimit = 3
    var refreshRetryUsed = false
    var attempt = -1
    while attempt + 1 < attemptLimit {
      attempt += 1
      do {
        if attempt > 0 {
          _ = await ServerAddressRouter.shared.reevaluate(baseURL)
        } else {
          await ServerAddressRouter.shared.ensureEvaluated(baseURL)
        }
        await refreshIfExpiringSoon()
        let streamURL = try itemFileDownloadURL(itemId: itemId, ino: ino)
        var req = URLRequest(url: streamURL, timeoutInterval: 600)
        let sentBearer = token
        req.setValue("Bearer \(sentBearer)", forHTTPHeaderField: "Authorization")
        AbstandCustomHeadersStore.apply(to: &req)
        let (temp, resp) = try await ebookDownloadURLSession.download(for: req)
        guard let http = resp as? HTTPURLResponse else {
          try? FileManager.default.removeItem(at: temp)
          throw ABSAPIError.emptyBody
        }
        if !refreshRetryUsed, await shouldRetryDownloadAfterRefresh(http, temp: temp, sentBearer: sentBearer) {
          refreshRetryUsed = true
          attemptLimit += 1
          continue
        }
        try Self.cleanupAndThrowForDownloadStatus(http, temp: temp)
        if FileManager.default.fileExists(atPath: dest.path) {
          try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
      } catch {
        lastError = error
        if error is CancellationError { throw error }
        if attempt < 2 {
          try await Task.sleep(nanoseconds: UInt64(0.6 * Double(attempt + 1) * 1_000_000_000))
        }
      }
    }
    throw lastError ?? ABSAPIError.emptyBody
  }

  // MARK: - Static helpers

  static func normalizeServerURL(_ raw: String) -> URL? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return nil }
    if !s.lowercased().hasPrefix("http://"), !s.lowercased().hasPrefix("https://") {
      s = "https://" + s
    }
    while s.hasSuffix("/") { s.removeLast() }
    return URL(string: s)
  }

  /// Kurze `waitsForConnectivity`-Toleranz wie beim Bootstrap-Client, aber mit begrenztem
  /// Resource-Timeout — Login soll bei echtem Offline-Zustand zeitnah fehlschlagen, nicht
  /// per `URLSession.shared`-Default sofort ohne jede Toleranz für kurze Netz-Hänger.
  private static let loginSession: URLSession = {
    let cfg = URLSessionConfiguration.default
    cfg.waitsForConnectivity = true
    cfg.timeoutIntervalForRequest = 12
    cfg.timeoutIntervalForResource = 20
    return URLSession(configuration: cfg, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
  }()

  static func login(server: URL, username: String, password: String) async throws -> ABSLoginResponse {
    let url = server.appendingPathComponent("login")
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // Neues JWT-Auth: Refresh-Token im Body statt nur als Cookie (alte Server ignorieren den Header).
    req.setValue("true", forHTTPHeaderField: "x-return-tokens")
    req.httpBody = try ABSJSON.encoder().encode(ABSLoginRequest(username: username, password: password))
    AbstandCustomHeadersStore.apply(to: &req)
    let (data, resp) = try await loginSession.data(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    // Bewusst NICHT `throwForStatus`: 401 beim Login heißt falsche Zugangsdaten, nicht abgelaufener
    // Token — keine Session-Unauthorized-Notification, Klartext-Serverfehler für die Login-UI.
    guard (200 ..< 300).contains(http.statusCode) else {
      throw ABSAPIError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
    }
    do {
      return try ABSJSON.decoder().decode(ABSLoginResponse.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// `POST /logout` mit `x-refresh-token` — invalidiert die Server-Session. Fehler werden ignoriert
  /// (offline abmelden muss funktionieren).
  static func logout(server: URL, refreshToken: String) async {
    let server = await ServerAddressRouter.shared.ensureEvaluated(server)
    var req = URLRequest(url: server.appendingPathComponent("logout"), timeoutInterval: 10)
    req.httpMethod = "POST"
    req.setValue(refreshToken, forHTTPHeaderField: "x-refresh-token")
    AbstandCustomHeadersStore.apply(to: &req)
    _ = try? await loginSession.data(for: req)
  }

  // MARK: - Instance requests

  /// Statuscode prüfen; 401 zentral als `.unauthorized` werfen und melden (Notification für AppModel).
  /// Statisch/nonisolated, damit auch `login()` und Decoding-Helper sie nutzen können.
  private nonisolated static func throwForStatus(_ http: HTTPURLResponse, data: Data) throws {
    guard (200 ..< 300).contains(http.statusCode) else {
      if http.statusCode == 401 {
        NotificationCenter.default.post(name: .abstandSessionUnauthorized, object: nil)
        throw ABSAPIError.unauthorized(String(data: data, encoding: .utf8))
      }
      throw ABSAPIError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
    }
  }

  /// Statusprüfung für Download-Pfade (kein Decodierbarer Response-Body): 401 zentral melden,
  /// Temp-Datei bei jedem Fehler entfernen.
  private nonisolated static func cleanupAndThrowForDownloadStatus(_ http: HTTPURLResponse, temp: URL) throws {
    guard (200 ..< 300).contains(http.statusCode) else {
      try? FileManager.default.removeItem(at: temp)
      if http.statusCode == 401 {
        NotificationCenter.default.post(name: .abstandSessionUnauthorized, object: nil)
        throw ABSAPIError.unauthorized(nil)
      }
      throw ABSAPIError.httpStatus(http.statusCode, nil)
    }
  }

  private func buildURL(path: String, query: [String: String]) throws -> URL {
    let baseStr = activeBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let pathClean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard var comp = URLComponents(string: baseStr + "/" + pathClean) else { throw ABSAPIError.invalidURL }
    if !query.isEmpty {
      // Selbst kodieren: `queryItems` lässt `+` stehen, der Server liest es als Leerzeichen
      // (kaputte base64-`filter=`-Werte, Suche nach „C++“).
      comp.percentEncodedQueryItems = query.map {
        URLQueryItem(
          name: Self.percentEncodeQueryComponent($0.key, allowed: Self.queryNameAllowed),
          value: Self.percentEncodeQueryComponent($0.value, allowed: Self.queryValueAllowed)
        )
      }
    }
    guard let url = comp.url else { throw ABSAPIError.invalidURL }
    return url
  }

  /// `urlQueryAllowed` ohne `&` und `+` (in Namen zusätzlich ohne `=`).
  private static let queryValueAllowed: CharacterSet = {
    var set = CharacterSet.urlQueryAllowed
    set.remove(charactersIn: "&+")
    return set
  }()

  private static let queryNameAllowed: CharacterSet = {
    var set = queryValueAllowed
    set.remove(charactersIn: "=")
    return set
  }()

  private static func percentEncodeQueryComponent(_ s: String, allowed: CharacterSet) -> String {
    s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
  }

  private func authorizedRequest(
    path: String,
    method: String = "GET",
    query: [String: String] = [:],
    body: Data? = nil,
    timeout: TimeInterval = 30
  ) throws -> URLRequest {
    let url = try buildURL(path: path, query: query)
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    AbstandCustomHeadersStore.apply(to: &req)
    req.httpBody = body
    return req
  }

  private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
    let (data, resp) = try await authedData(for: request)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try decoder.decode(T.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Hör-Sitzungen: striktes Decoding, bei Fehler Zeilenweise per `decodeLenient` (kaputte Einträge fallen weg statt die ganze Seite).
  private func sendListeningSessionsPayload(_ request: URLRequest) async throws -> ABSListeningSessionsPayload {
    let (data, resp) = try await authedData(for: request)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try ABSListeningSessionsPayload.decodeLenient(data: data, jsonDecoder: decoder)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  private func sendData(_ request: URLRequest) async throws {
    let (data, resp) = try await authedData(for: request)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    _ = data
  }

  func authorize() async throws -> ABSLoginResponse {
    let req = try authorizedRequest(path: "api/authorize", method: "POST")
    return try await send(req)
  }

  /// Eigenes Passwort ändern (`PATCH /api/me/password`).
  func changePassword(current: String, new: String) async throws {
    let body = try encoder.encode(ABSChangePasswordRequest(password: current, newPassword: new))
    let req = try authorizedRequest(path: "api/me/password", method: "PATCH", body: body)
    try await sendData(req)
  }

  // MARK: - Server admin (root)

  func serverUsers() async throws -> [ABSAdminUserSummary] {
    let req = try authorizedRequest(path: "api/users")
    let res: ABSUsersListResponse = try await send(req)
    return res.users
  }

  func serverOnlineUserIds() async throws -> Set<String> {
    let req = try authorizedRequest(path: "api/users/online")
    let res: ABSUsersOnlineResponse = try await send(req)
    return Set((res.usersOnline ?? []).map(\.id))
  }

  func serverUserDetailData(userId: String) async throws -> Data {
    let req = try authorizedRequest(path: "api/users/\(userId)")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  func serverUserListeningSessions(
    userId: String,
    itemsPerPage: Int = 50,
    page: Int = 0
  ) async throws -> ABSListeningSessionsPayload {
    let req = try authorizedRequest(
      path: "api/users/\(userId)/listening-sessions",
      query: [
        "itemsPerPage": "\(max(1, min(itemsPerPage, 100)))",
        "page": "\(max(0, page))",
      ]
    )
    return try await sendListeningSessionsPayload(req)
  }

  func serverLibraryStats(libraryId: String) async throws -> ABSLibraryStatsResponse {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/stats")
    return try await send(req)
  }

  func scanServerLibrary(libraryId: String) async throws {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/scan", method: "POST", timeout: 300)
    try await sendData(req)
  }

  /// Titelordner neu einlesen (`POST /api/items/:id/scan`). Admin/Root.
  func scanLibraryItem(id: String) async throws {
    let req = try authorizedRequest(path: "api/items/\(id)/scan", method: "POST", timeout: 120)
    try await sendData(req)
  }

  /// Liegt `path` (relativ zum Bibliotheksordner) schon auf der Platte? Der Server meldet `exists` auch, wenn nur
  /// der Titel darüber existiert — dann steht dessen Name dabei.
  func fileExists(folderPath: String, path: String) async throws -> Bool {
    struct Reply: Decodable {
      let exists: Bool
      let libraryItemTitle: String?
    }
    let body = try JSONSerialization.data(withJSONObject: ["folderPath": folderPath, "directory": path])
    let reply: Reply = try await send(try authorizedRequest(path: "api/filesystem/pathexists", method: "POST", body: body))
    return reply.exists && reply.libraryItemTitle == nil
  }

  /// Untertitel-Datei in den Ordner eines vorhandenen Titels legen (`POST /api/upload`), ohne zu überschreiben.
  func uploadSubtitle(_ data: Data, name: String, to target: SubtitleUploadTarget) async throws {
    let boundary = "abstand-\(UUID().uuidString)"
    var body = Data()
    var fields = [("library", target.libraryId), ("folder", target.folderId), ("title", target.title)]
    if let author = target.author { fields.append(("author", author)) }
    if let series = target.series { fields.append(("series", series)) }
    for (key, value) in fields {
      body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
    }
    // `name` enthält weder Anführungszeichen noch Zeilenumbrüche (`SubtitleUploadTarget.survivesSanitizing`).
    body.append(
      Data(
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"0\"; filename=\"\(name)\"\r\nContent-Type: text/vtt\r\n\r\n"
          .utf8))
    body.append(data)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))
    var req = try authorizedRequest(path: "api/upload", method: "POST", body: body, timeout: 120)
    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    try await sendData(req)
  }

  /// M4B-Merge starten (`POST /api/tools/item/:id/encode-m4b`). Admin/Root.
  func encodeLibraryItemM4B(
    libraryItemId: String,
    bitrate: String = "64k",
    codec: String = "aac",
    channels: Int = 2
  ) async throws {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { throw ABSAPIError.invalidURL }
    let req = try authorizedRequest(
      path: "api/tools/item/\(id)/encode-m4b",
      method: "POST",
      query: [
        "bitrate": bitrate,
        "codec": codec,
        "channels": "\(channels)",
      ],
      timeout: 60
    )
    try await sendData(req)
  }

  /// Laufende M4B-Konvertierung abbrechen (`DELETE /api/tools/item/:id/encode-m4b`).
  func cancelLibraryItemM4BEncode(libraryItemId: String) async throws {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { throw ABSAPIError.invalidURL }
    let req = try authorizedRequest(path: "api/tools/item/\(id)/encode-m4b", method: "DELETE")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    if http.statusCode == 404 { return }
    try Self.throwForStatus(http, data: data)
  }

  /// Items-Media-Cache leeren (`POST /api/cache/items/purge`) — Originale nach M4B-Merge liegen hier.
  func purgeItemsMediaCache() async throws {
    let req = try authorizedRequest(path: "api/cache/items/purge", method: "POST", timeout: 120)
    try await sendData(req)
  }

  /// Gesamten Server-Cache leeren (`POST /api/cache/purge`).
  func purgeAllServerCache() async throws {
    let req = try authorizedRequest(path: "api/cache/purge", method: "POST", timeout: 120)
    try await sendData(req)
  }

  func libraries() async throws -> [ABSLibrary] {
    let req = try authorizedRequest(path: "api/libraries")
    let res: ABSLibrariesResponse = try await send(req)
    return res.libraries
  }

  func libraryFilterData(libraryId: String) async throws -> ABSLibraryFilterData {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/filterdata")
    return try await send(req)
  }

  func libraryItems(
    libraryId: String,
    page: Int = 0,
    limit: Int = 50,
    sort: String = "media.metadata.title",
    ascending: Bool = true,
    minified: Bool = true,
    filter: String? = nil
  ) async throws -> (ABSPage<ABSBook>, Data) {
    var q: [String: String] = [
      "minified": minified ? "1" : "0",
      "limit": "\(limit)",
      "page": "\(page)",
      "sort": sort,
    ]
    if !ascending { q["desc"] = "1" }
    if let filter, !filter.isEmpty {
      q["filter"] = filter
    }
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/items", query: q)
    var reqNoCache = req
    reqNoCache.cachePolicy = .reloadIgnoringLocalCacheData
    let (data, resp) = try await authedData(for: reqNoCache)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let page = try decoder.decode(ABSPage<ABSBook>.self, from: data)
      return (page, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Neueste unbearbeitete Podcast-Folgen (wie Web „Latest episodes“).
  func recentPodcastEpisodes(libraryId: String, page: Int = 0, limit: Int = 40) async throws
    -> (response: ABSRecentEpisodesResponse, raw: Data)
  {
    let req = try authorizedRequest(
      path: "api/libraries/\(libraryId)/recent-episodes",
      query: [
        "limit": "\(limit)",
        "page": "\(page)",
      ]
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let r = try decoder.decode(ABSRecentEpisodesResponse.self, from: data)
      return (r, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  private struct ABSPodcastRssFeedRequestBody: Encodable {
    let rssFeed: String
  }

  /// RSS parsen ohne Library zu ändern (`POST /api/podcasts/feed`).
  func fetchPodcastRssFeed(rssFeedUrl: String) async throws -> Data {
    let body = try encoder.encode(ABSPodcastRssFeedRequestBody(rssFeed: rssFeedUrl))
    let req = try authorizedRequest(
      path: "api/podcasts/feed",
      method: "POST",
      body: body,
      timeout: 180
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  /// Ausgewählte Feed-Folgen auf den Server laden (`POST /api/podcasts/:id/download-episodes`, Body = JSON-Array von Folgenobjekten).
  func downloadPodcastEpisodesToLibrary(podcastLibraryItemId: String, episodesJsonArray: Data) async throws {
    let req = try authorizedRequest(
      path: "api/podcasts/\(podcastLibraryItemId)/download-episodes",
      method: "POST",
      body: episodesJsonArray,
      timeout: 300
    )
    try await sendData(req)
  }

  /// RSS prüfen und neue Folgen auf dem Server laden (`GET /api/podcasts/:id/checknew`).
  @discardableResult
  func checkNewPodcastEpisodes(podcastLibraryItemId: String, limit: Int?) async throws -> ABSPodcastCheckNewResponse {
    var query: [String: String] = [:]
    if let limit {
      query["limit"] = "\(limit)"
    }
    let req = try authorizedRequest(
      path: "api/podcasts/\(podcastLibraryItemId)/checknew",
      query: query,
      timeout: 180
    )
    return try await send(req)
  }

  func item(id: String, expanded: Bool = true) async throws -> ABSBook {
    let data = try await itemResponseData(id: id, expanded: expanded)
    return try decoder.decode(ABSBook.self, from: data)
  }

  func itemResponseData(id: String, expanded: Bool = true) async throws -> Data {
    let q = ["expanded": expanded ? "1" : "0"]
    let req = try authorizedRequest(path: "api/items/\(id)", query: q)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  /// Podcast: Auto-Download und Cron-Zeitplan (`PATCH /api/items/:id/media`).
  func patchPodcastMediaAutoDownload(
    itemId: String,
    autoDownloadEpisodes: Bool,
    autoDownloadSchedule: String,
    maxEpisodesToKeep: Int,
    maxNewEpisodesToDownload: Int
  ) async throws {
    let body = try encoder.encode(
      ABSPodcastMediaAutoDownloadPatch(
        autoDownloadEpisodes: autoDownloadEpisodes,
        autoDownloadSchedule: autoDownloadSchedule,
        maxEpisodesToKeep: maxEpisodesToKeep,
        maxNewEpisodesToDownload: maxNewEpisodesToDownload
      ))
    let req = try authorizedRequest(path: "api/items/\(itemId)/media", method: "PATCH", body: body)
    try await sendData(req)
  }

  /// Verfügbare Metadaten-Provider (`GET /api/search/providers`).
  func metadataProviders() async throws -> ABSMetadataProvidersResponse {
    let req = try authorizedRequest(path: "api/search/providers")
    return try await send(req)
  }

  /// Online-Metadaten-Suche für Match (`GET /api/search/books`).
  func searchBooks(title: String, author: String?, provider: String = "audible", region: String? = nil) async throws -> [ABSMetadataMatch] {
    var query: [String: String] = ["title": title, "provider": provider]
    if let author, !author.isEmpty { query["author"] = author }
    if let region, !region.isEmpty { query["region"] = region }
    let req = try authorizedRequest(path: "api/search/books", query: query)
    // Antwort ist flaches JSON-Array; einzelne Treffer defensively dekodiert.
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    // Leere Antwort = keine Treffer.
    guard !data.isEmpty else { return [] }
    do {
      let raw = try JSONSerialization.jsonObject(with: data) as? [Any] ?? []
      // Manche Provider lieern `{ book: {...} }`-Wrapper pro Treffer.
      return raw.compactMap { item in
        guard let dict = item as? [String: Any] else { return nil }
        // Wenn ein `book`-Sub-Objekt existiert, dessen Felder nach oben heben (für einheitliche Dekodierung).
        if let nested = dict["book"] as? [String: Any] {
          var merged = nested
          for (k, v) in dict where k != "book" { merged[k] = merged[k] ?? v }
          if let d = try? JSONSerialization.data(withJSONObject: merged) {
            return try? decoder.decode(ABSMetadataMatch.self, from: d)
          }
        }
        if let d = try? JSONSerialization.data(withJSONObject: dict) {
          return try? decoder.decode(ABSMetadataMatch.self, from: d)
        }
        return nil
      }
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Wendet ausgewählte Match-Felder an (`PATCH /api/items/:id/media` + optional `POST /api/items/:id/cover`).
  func updateItemMedia(itemId: String, patch: ABSItemMediaMetadataPatch, coverURL: String?) async throws {
    let body = try encoder.encode(patch)
    let req = try authorizedRequest(path: "api/items/\(itemId)/media", method: "PATCH", body: body)
    try await sendData(req)
    // Cover separater Endpunkt, falls gewünscht.
    if let coverURL, !coverURL.isEmpty {
      try await postCoverURL(itemId: itemId, url: coverURL)
    }
  }

  /// Setzt ein Cover per Remote-URL (`POST /api/items/:id/cover` mit `{ url }`-JSON).
  func applyCoverURL(itemId: String, url: String) async throws {
    try await postCoverURL(itemId: itemId, url: url)
  }

  /// Gemeinsamer Cover-Apply-Pfad — von `updateItemMedia` und `applyCoverURL` genutzt.
  private func postCoverURL(itemId: String, url: String) async throws {
    guard let payload = try? encoder.encode(["url": url]) else { return }
    let req = try authorizedRequest(path: "api/items/\(itemId)/cover", method: "POST", body: payload)
    try await sendData(req)
  }

  /// Online-Cover-Suche (`GET /api/search/covers?title=&author=&provider=`).
  /// Liefert normalisierte URL-Strings — unabhängig von der variablen Server-Antwortform.
  func searchCovers(title: String, author: String?, provider: String = "google") async throws -> [String] {
    var query: [String: String] = ["title": title, "provider": provider]
    if let author, !author.isEmpty { query["author"] = author }
    let req = try authorizedRequest(path: "api/search/covers", query: query, timeout: 25)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    guard !data.isEmpty else { return [] }
    do {
      let parsed = try decoder.decode(ABSCoverSearchResponse.self, from: data)
      // Deduplizieren, Reihenfolge erhalten.
      var seen = Set<String>()
      return parsed.urls.filter { seen.insert($0).inserted }
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Audible-Kapitel-Lookup via Audnexus (`GET /api/search/chapters?asin=&region=`).
  /// Liefert die Roh-Antwort inkl. `chapters`, `runtimeLengthSec` und Branding-Dauern — oder `{ error }`.
  func searchChapters(asin: String, region: String = "us") async throws -> ABSAudibleChaptersResponse {
    let req = try authorizedRequest(
      path: "api/search/chapters",
      query: ["asin": asin, "region": region],
      timeout: 20
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try decoder.decode(ABSAudibleChaptersResponse.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Speichert Kapitel (`POST /api/items/:id/chapters`). Body: `{ "chapters": [{ id, start, end, title }] }`.
  func updateItemChapters(itemId: String, chapters: [ABSItemChaptersPayload.Chapter]) async throws {
    let body = try encoder.encode(ABSItemChaptersPayload(chapters: chapters))
    let req = try authorizedRequest(path: "api/items/\(itemId)/chapters", method: "POST", body: body)
    try await sendData(req)
  }

  func search(libraryId: String, query: String, limit: Int = 48) async throws -> ABSSearchResponse {
    let req = try authorizedRequest(
      path: "api/libraries/\(libraryId)/search",
      query: [
        "q": query,
        "limit": "\(limit)",
      ]
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      var result = try decoder.decode(ABSSearchResponse.self, from: data)
      result.podcastEpisodeMatches = Self.decodePodcastSearchEpisodes(
        from: data, libraryId: libraryId)
      return result
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Personalisierte Regale wie in der Web-App (`GET /api/libraries/:id/personalized`).
  func personalizedShelves(libraryId: String, limit: Int = 14) async throws -> Data {
    let req = try authorizedRequest(
      path: "api/libraries/\(libraryId)/personalized",
      query: ["limit": "\(limit)"]
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  /// Dekodiert Regale mit Typ `book`, `series` (Bücher aus Serienobjekten) und `authors`.
  nonisolated static func parsePersonalizedStartShelves(data: Data) -> [ABSStartShelfSection] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      return []
    }
    let dec = ABSJSON.decoder()
    var out: [ABSStartShelfSection] = []
    out.reserveCapacity(root.count)
    for shelf in root {
      guard let sid = shelf["id"] as? String,
        let label = shelf["label"] as? String,
        let type = shelf["type"] as? String
      else { continue }
      let category = ABSStartShelfLocalization.normalizedSettingsCategory(
        shelfId: sid,
        apiCategory: shelf["category"] as? String
      )
      let entities = shelf["entities"] as? [[String: Any]] ?? []

      if type == "book" {
        var books: [ABSBook] = []
        for e in entities {
          if let mt = e["mediaType"] as? String, mt != "book" { continue }
          guard let sub = try? JSONSerialization.data(withJSONObject: e),
            let book = try? dec.decode(ABSBook.self, from: sub)
          else { continue }
          let include: Bool
          if category == "continueSeries" {
            include = book.isPlayableAudiobook || book.isPureEbookLibraryItem
          } else {
            include = book.isPlayableAudiobook
          }
          guard include else { continue }
          books.append(book)
        }
        guard !books.isEmpty else { continue }
        let title = ABSStartShelfLocalization.displayTitle(category: category, serverLabel: label)
        out.append(
          ABSStartShelfSection(
            id: sid, category: category, displayTitle: title, books: books, podcastEpisodes: [],
            authors: []))
      } else if type == "series" {
        let isContinueSeries = category == "continueSeries"
        var series: [ABSLibrarySeriesListItem] = []
        for ser in entities {
          guard let sub = try? JSONSerialization.data(withJSONObject: ser),
            let item = try? dec.decode(ABSLibrarySeriesListItem.self, from: sub)
          else { continue }
          if isContinueSeries {
            let books = item.books ?? []
            let hasContent = books.contains(where: { $0.isPlayableAudiobook || $0.isPureEbookLibraryItem })
            if hasContent || !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              series.append(item)
            }
            continue
          }
          let playable = (item.books ?? []).contains(where: \.isPlayableAudiobook)
          let hasEbook = (item.books ?? []).contains(where: \.isUsableEbookListRow)
          if playable || hasEbook || !(item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            series.append(item)
          }
        }
        guard !series.isEmpty else { continue }
        let title = ABSStartShelfLocalization.displayTitle(category: category, serverLabel: label)
        out.append(
          ABSStartShelfSection(
            id: sid, category: category, displayTitle: title, books: [], series: series))
      } else if type == "authors" {
        var authors: [ABSAuthorShelfEntity] = []
        for e in entities {
          guard let sub = try? JSONSerialization.data(withJSONObject: e),
            let a = try? dec.decode(ABSAuthorShelfEntity.self, from: sub)
          else { continue }
          authors.append(a)
        }
        guard !authors.isEmpty else { continue }
        let title = ABSStartShelfLocalization.displayTitle(category: category, serverLabel: label)
        out.append(
          ABSStartShelfSection(
            id: sid, category: category, displayTitle: title, books: [], podcastEpisodes: [],
            authors: authors))
      }
    }
    return out
  }

  /// Laufende Titel (Bücher + Podcast-Folgen mit Fortschritt), vgl. `GET /api/me/items-in-progress`.
  func itemsInProgress(limit: Int = 50) async throws -> ABSItemsInProgressPayload {
    try await itemsInProgressWithRawData(limit: limit).payload
  }

  /// Wie `itemsInProgress`, zusätzlich Roh-JSON für den Disk-Cache (Continue listening).
  func itemsInProgressWithRawData(limit: Int = 50) async throws -> (
    payload: ABSItemsInProgressPayload, rawData: Data
  ) {
    let req = try authorizedRequest(path: "api/me/items-in-progress", query: ["limit": "\(limit)"])
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return (Self.decodeInProgressPayload(from: data), data)
  }

  nonisolated static func decodeInProgressPayload(from data: Data) -> ABSItemsInProgressPayload {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let items = root["libraryItems"] as? [[String: Any]]
    else {
      return ABSItemsInProgressPayload(books: [], podcastEpisodes: [])
    }
    let dec = ABSJSON.decoder()
    var books: [ABSBook] = []
    var podcastEpisodes: [ABSPodcastEpisodeListItem] = []
    books.reserveCapacity(items.count)
    podcastEpisodes.reserveCapacity(min(32, items.count))
    for obj in items {
      let mt = (obj["mediaType"] as? String)?.lowercased() ?? ""
      if mt == "book" {
        guard let sub = try? JSONSerialization.data(withJSONObject: obj) else { continue }
        if let book = try? dec.decode(ABSBook.self, from: sub), book.isPlayableAudiobook {
          books.append(book)
        }
      } else if mt == "podcast" {
        guard var recent = obj["recentEpisode"] as? [String: Any] else { continue }
        let liId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !liId.isEmpty else { continue }
        let existing = (recent["libraryItemId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existing.isEmpty {
          recent["libraryItemId"] = liId
        }
        guard let subEp = try? JSONSerialization.data(withJSONObject: recent) else { continue }
        guard let dto = try? dec.decode(ABSRecentPodcastEpisodeDTO.self, from: subEp) else { continue }
        let libId = obj["libraryId"] as? String
        var show: ABSBook?
        if let subLi = try? JSONSerialization.data(withJSONObject: obj) {
          show = try? dec.decode(ABSBook.self, from: subLi)
        }
        if let row = ABSPodcastEpisodeListItem.fromDTO(dto, fallbackShow: show, libraryId: libId) {
          podcastEpisodes.append(row)
        }
      }
    }
    return ABSItemsInProgressPayload(books: books, podcastEpisodes: podcastEpisodes)
  }

  /// Search-API: `episodes` sind Library-Items mit `recentEpisode` (wie Home/In-Progress).
  nonisolated static func decodePodcastSearchEpisodes(
    from data: Data,
    libraryId: String?
  ) -> [ABSPodcastEpisodeListItem] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let items = root["episodes"] as? [[String: Any]]
    else {
      return []
    }
    let dec = ABSJSON.decoder()
    let libIdRaw = libraryId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let libId: String? = libIdRaw.isEmpty ? nil : libIdRaw
    var podcastEpisodes: [ABSPodcastEpisodeListItem] = []
    podcastEpisodes.reserveCapacity(items.count)
    for obj in items {
      if let row = decodePodcastSearchEpisodeRow(obj, libraryId: libId, decoder: dec) {
        podcastEpisodes.append(row)
      }
    }
    return ABSPodcastEpisodeListItem.dedupeRows(podcastEpisodes)
  }

  /// Ein Search-Treffer: Show-Library-Item mit `recentEpisode` oder direktes Episoden-Objekt.
  nonisolated private static func decodePodcastSearchEpisodeRow(
    _ obj: [String: Any],
    libraryId: String?,
    decoder: JSONDecoder
  ) -> ABSPodcastEpisodeListItem? {
    let showId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let itemLibId = (obj["libraryId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedLibId = (itemLibId?.isEmpty == false) ? itemLibId : libraryId
    var show: ABSBook?
    if !showId.isEmpty, let subLi = try? JSONSerialization.data(withJSONObject: obj) {
      show = try? decoder.decode(ABSBook.self, from: subLi)
    }

    if var recent = obj["recentEpisode"] as? [String: Any] {
      if !showId.isEmpty {
        let existing = (recent["libraryItemId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existing.isEmpty { recent["libraryItemId"] = showId }
      } else {
        showIdFallback(from: obj, into: &recent)
      }
      guard let subEp = try? JSONSerialization.data(withJSONObject: recent),
        let dto = try? decoder.decode(ABSRecentPodcastEpisodeDTO.self, from: subEp)
      else { return nil }
      let forceLi = showId.isEmpty ? nil : showId
      return ABSPodcastEpisodeListItem.fromDTO(
        dto, fallbackShow: show, libraryId: resolvedLibId, forceLibraryItemId: forceLi)
    }

    return nil
  }

  nonisolated private static func showIdFallback(from obj: [String: Any], into recent: inout [String: Any]) {
    let existing = (recent["libraryItemId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard existing.isEmpty else { return }
    let showId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !showId.isEmpty { recent["libraryItemId"] = showId }
  }

  /// Paginierte Hör-Sitzungen des eingeloggten Nutzers (`libraryItemId` + ggf. `episodeId` pro Eintrag).
  func listeningSessionsMe(itemsPerPage: Int = 50, page: Int = 0) async throws -> ABSListeningSessionsPayload {
    let req = try authorizedRequest(
      path: "api/me/listening-sessions",
      query: [
        "itemsPerPage": "\(max(1, min(itemsPerPage, 100)))",
        "page": "\(max(0, page))",
      ]
    )
    return try await sendListeningSessionsPayload(req)
  }

  /// Hör-Sitzungen zu **einem** Medium (ab Server ~2.8; für Bücher ohne `episodeId`).
  func listeningSessionsForLibraryItem(
    libraryItemId: String,
    episodeId: String? = nil,
    itemsPerPage: Int = 100,
    page: Int = 0
  ) async throws -> ABSListeningSessionsPayload {
    let id = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    var path = "api/me/item/listening-sessions/\(id)"
    if let e = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
      path += "/\(e)"
    }
    let req = try authorizedRequest(
      path: path,
      query: [
        "itemsPerPage": "\(max(1, min(itemsPerPage, 100)))",
        "page": "\(max(0, page))",
      ]
    )
    return try await sendListeningSessionsPayload(req)
  }

  func createBookmark(libraryItemId: String, time: Int, title: String) async throws -> ABSAudioBookmark {
    let body = try encoder.encode(ABSCreateBookmarkRequest(time: time, title: title))
    let req = try authorizedRequest(
      path: "api/me/item/\(libraryItemId)/bookmark",
      method: "POST",
      body: body
    )
    return try await send(req)
  }

  func deleteBookmark(libraryItemId: String, time: Int) async throws {
    let req = try authorizedRequest(
      path: "api/me/item/\(libraryItemId)/bookmark/\(time)",
      method: "DELETE"
    )
    try await sendData(req)
  }

  /// Aggregierte Statistik (Hördauer pro Tag, meist gehört, letzte Sitzungen).
  /// Liefert die Rohantwort für den lokalen SwiftData-Cache (`LocalListeningStatsSnapshot`).
  func listeningStats() async throws -> (stats: ABSListeningStatsResponse, rawData: Data) {
    let req = try authorizedRequest(path: "api/me/listening-stats")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let stats = try ABSListeningStatsResponse.decodeAPIPayload(data)
      return (stats, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  func startPlaySession(
    itemId: String,
    episodeId: String? = nil,
    deviceId: String,
    appVersion: String?
  ) async throws -> ABSPlaySession {
    let body = try encoder.encode(ABSPlaySessionRequest(deviceId: deviceId, clientVersion: appVersion))
    let path: String
    if let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty {
      path = "api/items/\(itemId)/play/\(eid)"
    } else {
      path = "api/items/\(itemId)/play"
    }
    let req = try authorizedRequest(
      path: path,
      method: "POST",
      body: body,
      timeout: 60
    )
    return try await send(req)
  }

  func syncPlaySession(sessionId: String, timeListened: Int, currentTime: Double) async throws {
    let body = try encoder.encode(ABSSessionSyncBody(timeListened: timeListened, currentTime: currentTime))
    let req = try authorizedRequest(path: "api/session/\(sessionId)/sync", method: "POST", body: body, timeout: 15)
    try await sendData(req)
  }

  func closePlaySession(sessionId: String) async throws {
    let req = try authorizedRequest(path: "api/session/\(sessionId)/close", method: "POST")
    try await sendData(req)
  }

  /// Hörzeit ohne Server-Sitzung nachreichen (`POST /api/session/local-all`): mit Tag und Zeitpunkt der
  /// Wiedergabe. Gleiche `id` aktualisiert denselben Eintrag, die Position übernimmt der Server nur, wenn sie neuer ist.
  func syncLocalSessions(
    _ entries: [OfflineListeningEntry], deviceId: String, appVersion: String?
  ) async throws -> [ABSLocalSessionSyncResult] {
    let body = try encoder.encode(
      ABSLocalSessionSyncBody(
        sessions: entries.map(ABSLocalSession.init),
        deviceInfo: .init(clientName: "Abstand", clientVersion: appVersion, deviceId: deviceId)))
    let req = try authorizedRequest(path: "api/session/local-all", method: "POST", body: body)
    let response: ABSLocalSessionSyncResponse = try await send(req)
    return response.results
  }

  func patchProgress(
    libraryItemId: String,
    episodeId: String? = nil,
    patch: ABSProgressPatch
  ) async throws {
    let body = try encoder.encode(patch)
    let path: String
    if let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty {
      path = "api/me/progress/\(libraryItemId)/\(eid)"
    } else {
      path = "api/me/progress/\(libraryItemId)"
    }
    let req = try authorizedRequest(path: path, method: "PATCH", body: body, timeout: 15)
    try await sendData(req)
  }

  /// Liest einen Progress-Eintrag (`GET /api/me/progress/:libraryItemId[/:episodeId]`).
  /// `404` → `nil` (kein Eintrag).
  func fetchMediaProgress(libraryItemId: String, episodeId: String? = nil) async throws -> ABSUserMediaProgress? {
    let lid = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { throw ABSAPIError.invalidURL }
    let path: String
    if let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty {
      path = "api/me/progress/\(lid)/\(eid)"
    } else {
      path = "api/me/progress/\(lid)"
    }
    let req = try authorizedRequest(path: path)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    if http.statusCode == 404 { return nil }
    try Self.throwForStatus(http, data: data)
    return try decoder.decode(ABSUserMediaProgress.self, from: data)
  }

  /// Entfernt den Media-Progress-Eintrag (`DELETE /api/me/progress/:id` mit `MediaProgress.id` / UUID).
  /// `404` wird als Fehler geworfen — Aufrufer können Fallback-IDs versuchen.
  func deleteMediaProgress(progressRowId: String) async throws {
    let id = progressRowId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { throw ABSAPIError.invalidURL }
    let path = "api/me/progress/\(id)"
    let req = try authorizedRequest(path: path, method: "DELETE")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
  }

  /// Löscht Progress robust: frische UUID per GET, dann Kandidaten-IDs; Erfolg wenn Eintrag weg ist.
  /// Modernes ABS erwartet die DB-UUID (`MediaProgress.id`), nicht `libraryItemId`.
  func deleteMediaProgressForLibraryItem(
    libraryItemId: String,
    episodeId: String? = nil,
    preferredRowIds: [String] = []
  ) async throws {
    let lid = libraryItemId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !lid.isEmpty else { throw ABSAPIError.invalidURL }
    let eid = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let episodePart = (eid?.isEmpty == false) ? eid : nil

    var candidates: [String] = []
    func appendCandidate(_ raw: String?) {
      guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return }
      if !candidates.contains(t) { candidates.append(t) }
    }
    for id in preferredRowIds { appendCandidate(id) }
    if let fresh = try? await fetchMediaProgress(libraryItemId: lid, episodeId: episodePart) {
      appendCandidate(fresh.mediaProgressServerId)
      appendCandidate(fresh.idForMediaProgressDeleteRequest)
    }
    appendCandidate(lid)
    if let episodePart {
      appendCandidate("\(lid)-\(episodePart)")
    }

    var lastError: Error?
    for id in candidates {
      do {
        try await deleteMediaProgress(progressRowId: id)
        return
      } catch let ABSAPIError.httpStatus(code, _) where code == 404 {
        lastError = ABSAPIError.httpStatus(404, "Media progress id not found: \(id)")
        continue
      } catch {
        // Nur 404 heißt „falsche ID“ — 401/403, Server- und Netzfehler gelten für alle Kandidaten
        // gleich; weitere Versuche bringen nichts (und 401 meldet `throwForStatus` schon zentral).
        throw error
      }
    }

    // Alle Deletes 404 / fehlgeschlagen — wenn GET leer ist, war der Eintrag schon weg.
    if try await fetchMediaProgress(libraryItemId: lid, episodeId: episodePart) == nil {
      return
    }
    throw lastError
      ?? ABSAPIError.httpStatus(404, "Media progress still present after delete attempts")
  }

  /// Löscht eine Hör-Sitzung (`DELETE /api/sessions/:id` — Session-Owner oder Admin, wie ABS-Web).
  func deleteListeningSession(sessionId: String) async throws {
    let id = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !id.isEmpty else { throw ABSAPIError.invalidURL }
    let req = try authorizedRequest(path: "api/sessions/\(id)", method: "DELETE")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    if http.statusCode == 404 { return }
    try Self.throwForStatus(http, data: data)
  }

  func markFinished(libraryItemId: String, episodeId: String? = nil) async throws {
    try await patchProgress(
      libraryItemId: libraryItemId,
      episodeId: episodeId,
      patch: ABSProgressPatch(currentTime: nil, duration: nil, progress: nil, isFinished: true)
    )
  }

  /// `hardDelete`: Dateien auf dem Server-Dateisystem mitlöschen (`?hard=1`, wie ABS-Web-UI).
  func deleteLibraryItem(id: String, hardDelete: Bool = false) async throws {
    var query: [String: String] = [:]
    if hardDelete { query["hard"] = "1" }
    let req = try authorizedRequest(path: "api/items/\(id)", method: "DELETE", query: query)
    try await sendData(req)
  }

  /// Podcast-Folge von der Bibliothek entfernen (`DELETE /api/podcasts/:id/episode/:episodeId`).
  func deletePodcastEpisode(podcastLibraryItemId: String, episodeId: String) async throws {
    let req = try authorizedRequest(
      path: "api/podcasts/\(podcastLibraryItemId)/episode/\(episodeId)",
      method: "DELETE"
    )
    try await sendData(req)
  }

  func coverURL(itemId: String, tier: CoverImageTier = .thumbnail) -> URL {
    Self.itemCoverURL(baseURL: activeBaseURL, itemId: itemId, tier: tier)
  }

  nonisolated static func itemCoverURL(baseURL: URL, itemId: String, tier: CoverImageTier) -> URL {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("api/items/\(itemId)/cover"),
      resolvingAgainstBaseURL: false
    )!
    switch tier {
    case .thumbnail:
      components.queryItems = [
        URLQueryItem(name: "width", value: "400"),
        URLQueryItem(name: "format", value: "jpeg"),
      ]
    case .hero:
      components.queryItems = [
        URLQueryItem(name: "width", value: "1200"),
        URLQueryItem(name: "format", value: "jpeg"),
      ]
    }
    return components.url ?? baseURL.appendingPathComponent("api/items/\(itemId)/cover")
  }

  func authenticatedData(from url: URL) async throws -> Data {
    let req = AbstandHTTPSession.authorizedRequest(url: url, token: token, timeout: 60)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return data
  }

  /// Fertiger Request für den Hintergrund-Download (`AudioFileDownloader`): Bearer frisch genug, Custom
  /// Headers gesetzt. `bearer` braucht der Aufrufer, um nach einem 401 gezielt zu erneuern.
  func audioDownloadRequest(for url: URL, wifiOnly: Bool) async -> (request: URLRequest, bearer: String) {
    await refreshIfExpiringSoon()
    var req = URLRequest(url: url)
    let bearer = token
    req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
    req.allowsCellularAccess = !wifiOnly
    AbstandCustomHeadersStore.apply(to: &req)
    return (req, bearer)
  }

  /// Nach 401 eines Downloads: `true`, wenn mit neuem Bearer wiederholt werden soll. Sonst ist die
  /// Session am Ende — das wird zentral gemeldet (Anmeldung wird angeboten).
  func renewAfterDownloadUnauthorized(sentBearer: String) async -> Bool {
    if await renewBearerAfter401(sentBearer: sentBearer) { return true }
    NotificationCenter.default.post(name: .abstandSessionUnauthorized, object: nil)
    return false
  }

  /// Dateiendung ohne Punkt, Kleinbuchstaben.
  nonisolated static func pickAudioFileExtension(mimeType: String?, fileURL: URL) -> String {
    let m = mimeType?.lowercased() ?? ""
    if m.contains("mpeg") || m.contains("mp3") { return "mp3" }
    if m.contains("aac"), !m.contains("mp4") { return "aac" }
    if m.contains("flac") { return "flac" }
    if m.contains("ogg") || m.contains("opus") || m.contains("vorbis") { return "ogg" }
    if m.contains("mp4") || m.contains("m4a") || m.contains("m4b") { return "m4a" }
    if m.contains("wav") { return "wav" }
    if m.contains("octet-stream") || m.isEmpty {
      if let s = try? sniffAudioContainer(fileURL: fileURL) { return s }
    }
    if let s = try? sniffAudioContainer(fileURL: fileURL) { return s }
    return "m4a"
  }

  private nonisolated static func sniffAudioContainer(fileURL: URL) throws -> String {
    let h = try FileHandle(forReadingFrom: fileURL)
    defer { try? h.close() }
    let data = try h.read(upToCount: 16) ?? Data()
    guard data.count >= 4 else { return "m4a" }
    if data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 { return "mp3" }
    if data.count >= 2, data[0] == 0xFF, (data[1] & 0xE0) == 0xE0 { return "mp3" }
    if data.count >= 8 {
      let ftyp = data.subdata(in: 4 ..< 8)
      if ftyp == Data([0x66, 0x74, 0x79, 0x70]) { return "m4a" }  // "ftyp"
    }
    return "m4a"
  }

  /// Apple-Podcasts-Suche (`GET /api/search/podcast`).
  func searchPodcastsDirectory(term: String, country: String) async throws -> [ABSPodcastDirectorySearchHit] {
    let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return [] }
    let req = try authorizedRequest(
      path: "api/search/podcast",
      query: [
        "term": t,
        "country": country,
      ]
    )
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return try decoder.decode([ABSPodcastDirectorySearchHit].self, from: data)
  }

  /// Autoren der Bibliothek (`GET /api/libraries/:id/authors`), mit Pagination und `sort`/`desc`.
  func libraryAuthorsPage(
    libraryId: String,
    page: Int,
    limit: Int = 50,
    sort: String,
    descending: Bool
  ) async throws -> (results: [ABSLibraryAuthorListItem], total: Int, raw: Data) {
    var q: [String: String] = [
      "limit": "\(limit)",
      "page": "\(page)",
      "sort": sort,
    ]
    if descending { q["desc"] = "1" }
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/authors", query: q)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let env = try decoder.decode(ABSLibraryAuthorsAPIEnvelope.self, from: data)
      let pair = env.itemsAndTotal()
      return (pair.0, pair.1, data)
    } catch {
      if page != 0 { throw ABSAPIError.decoding(error) }
      let plain = try authorizedRequest(path: "api/libraries/\(libraryId)/authors")
      let (data2, resp2) = try await authedData(for: plain)
      guard let http2 = resp2 as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
      try Self.throwForStatus(http2, data: data2)
      do {
        let legacy = try decoder.decode(ABSLibraryAuthorsEnvelope.self, from: data2)
        let list = legacy.authors
        return (list, list.count, data2)
      } catch {
        throw ABSAPIError.decoding(error)
      }
    }
  }

  /// Autor inkl. optionaler Bücher/Serien (`GET /api/authors/:id`).
  func authorDetail(
    authorId: String,
    libraryId: String?,
    includeItems: Bool,
    includeSeries: Bool
  ) async throws -> ABSAuthorDetail {
    var q: [String: String] = [:]
    var include: [String] = []
    if includeItems { include.append("items") }
    if includeSeries, includeItems { include.append("series") }
    if !include.isEmpty { q["include"] = include.joined(separator: ",") }
    if let libraryId, !libraryId.isEmpty { q["library"] = libraryId }
    let req = try authorizedRequest(path: "api/authors/\(authorId)", query: q)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try decoder.decode(ABSAuthorDetail.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Sammlung inkl. Beschreibung (`GET /api/collections/:id`).
  func collectionDetail(collectionId: String) async throws -> ABSLibraryCollectionListItem {
    let req = try authorizedRequest(path: "api/collections/\(collectionId)")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try decoder.decode(ABSLibraryCollectionListItem.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Serie (`GET /api/series/:id`) — ohne nutzerbeschreibbares Description-Feld in der UI.
  func seriesDetail(seriesId: String) async throws -> ABSSeriesDetail {
    let req = try authorizedRequest(path: "api/series/\(seriesId)")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return try decoder.decode(ABSSeriesDetail.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Alle Sprecher:innen (`GET /api/libraries/:id/narrators`).
  func libraryNarrators(libraryId: String) async throws -> (results: [ABSLibraryNarratorListItem], raw: Data) {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/narrators")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let env = try decoder.decode(ABSLibraryNarratorsEnvelope.self, from: data)
      return (env.narrators, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Serien mit Paginierung (`GET /api/libraries/:id/series`).
  func librarySeriesPage(
    libraryId: String,
    page: Int,
    limit: Int = 40,
    sort: String,
    descending: Bool
  ) async throws -> (results: [ABSLibrarySeriesListItem], total: Int, raw: Data) {
    var q: [String: String] = [
      "limit": "\(limit)",
      "page": "\(page)",
      "sort": sort,
      "minified": "1",
    ]
    if descending { q["desc"] = "1" }
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/series", query: q)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let env = try decoder.decode(ABSLibraryResultsPageEnvelope<ABSLibrarySeriesListItem>.self, from: data)
      return (env.results, env.total, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  /// Alle Sammlungen (`GET /api/libraries/:id/collections`, `limit=0` = vollständig — Sortierung im Client).
  func libraryCollectionsAll(libraryId: String, minified: Bool = true) async throws -> (
    results: [ABSLibraryCollectionListItem], total: Int, raw: Data
  ) {
    let q: [String: String] = [
      "limit": "0",
      "page": "0",
      "minified": minified ? "1" : "0",
    ]
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/collections", query: q)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      let env = try decoder.decode(ABSLibraryResultsPageEnvelope<ABSLibraryCollectionListItem>.self, from: data)
      return (env.results, env.total, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  // MARK: - Playlists und Sammlungen ändern

  /// Playlists des Users in einer Bibliothek (`GET /api/libraries/:id/playlists`).
  func libraryPlaylists(libraryId: String) async throws -> (results: [ABSPlaylist], raw: Data) {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/playlists", query: ["limit": "0", "page": "0"])
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    do {
      return (try decoder.decode(ABSLibraryResultsPageEnvelope<ABSPlaylist>.self, from: data).results, data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  private struct PlaylistItemBody: Encodable {
    let libraryItemId: String
    let episodeId: String?
  }

  func createPlaylist(name: String, target: TitleListTarget) async throws {
    struct Body: Encodable {
      let name: String
      let libraryId: String
      let items: [PlaylistItemBody]
    }
    let body = Body(
      name: name, libraryId: target.libraryId,
      items: [PlaylistItemBody(libraryItemId: target.libraryItemId, episodeId: target.episodeId)])
    try await sendData(authorizedRequest(path: "api/playlists", method: "POST", body: encoder.encode(body)))
  }

  /// Name und Reihenfolge. `rows` muss genau die vorhandenen Titel enthalten.
  func updatePlaylist(playlistId: String, name: String, rows: [TitleListEditTarget.Row]) async throws {
    struct Body: Encodable {
      let name: String
      let items: [PlaylistItemBody]
    }
    let body = Body(
      name: name, items: rows.map { PlaylistItemBody(libraryItemId: $0.libraryItemId, episodeId: $0.episodeId) })
    try await sendData(
      authorizedRequest(path: "api/playlists/\(playlistId)", method: "PATCH", body: encoder.encode(body)))
  }

  func deletePlaylist(playlistId: String) async throws {
    try await sendData(authorizedRequest(path: "api/playlists/\(playlistId)", method: "DELETE"))
  }

  func addPlaylistItem(playlistId: String, target: TitleListTarget) async throws {
    let body = PlaylistItemBody(libraryItemId: target.libraryItemId, episodeId: target.episodeId)
    try await sendData(
      authorizedRequest(path: "api/playlists/\(playlistId)/item", method: "POST", body: encoder.encode(body)))
  }

  func removePlaylistItem(playlistId: String, libraryItemId: String, episodeId: String?) async throws {
    let suffix = episodeId.map { "/\($0)" } ?? ""
    try await sendData(
      authorizedRequest(path: "api/playlists/\(playlistId)/item/\(libraryItemId)\(suffix)", method: "DELETE"))
  }

  /// Der Server verlangt mindestens ein Buch.
  func createCollection(name: String, libraryId: String, libraryItemIds: [String]) async throws {
    struct Body: Encodable {
      let name: String
      let libraryId: String
      let books: [String]
    }
    let body = Body(name: name, libraryId: libraryId, books: libraryItemIds)
    try await sendData(authorizedRequest(path: "api/collections", method: "POST", body: encoder.encode(body)))
  }

  /// Name und Reihenfolge — `books` fügt nichts hinzu und entfernt nichts.
  func updateCollection(collectionId: String, name: String, libraryItemIds: [String]) async throws {
    struct Body: Encodable {
      let name: String
      let books: [String]
    }
    let body = Body(name: name, books: libraryItemIds)
    try await sendData(
      authorizedRequest(path: "api/collections/\(collectionId)", method: "PATCH", body: encoder.encode(body)))
  }

  func deleteCollection(collectionId: String) async throws {
    try await sendData(authorizedRequest(path: "api/collections/\(collectionId)", method: "DELETE"))
  }

  func addCollectionBook(collectionId: String, libraryItemId: String) async throws {
    struct Body: Encodable { let id: String }
    try await sendData(
      authorizedRequest(
        path: "api/collections/\(collectionId)/book", method: "POST",
        body: encoder.encode(Body(id: libraryItemId))))
  }

  func removeCollectionBook(collectionId: String, libraryItemId: String) async throws {
    try await sendData(
      authorizedRequest(path: "api/collections/\(collectionId)/book/\(libraryItemId)", method: "DELETE"))
  }

  /// Ordner der Bibliothek (`GET /api/libraries/:id`, Feld `folders`).
  func libraryFolders(libraryId: String) async throws -> [ABSLibraryFolderRow] {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    let parsed = try decoder.decode(ABSLibraryDetailFoldersPayload.self, from: data)
    return parsed.folders ?? []
  }

  /// Bibliotheks-Detail inkl. Issues/Folders (`GET /api/libraries/:id?include=filterdata`).
  func libraryDetail(id: String, includeFilterData: Bool = true) async throws -> ABSLibraryDetailEnvelope {
    let query = includeFilterData ? ["include": "filterdata"] : [:]
    let req = try authorizedRequest(path: "api/libraries/\(id)", query: query)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    if includeFilterData {
      return try decoder.decode(ABSLibraryDetailEnvelope.self, from: data)
    }
    let lib = try decoder.decode(ABSLibraryAdminDetail.self, from: data)
    return ABSLibraryDetailEnvelope(library: lib, issues: nil, numUserPlaylists: nil)
  }

  /// Podcast-Episode-Downloads einer Bibliothek (`GET /api/libraries/:id/episode-downloads`).
  func libraryEpisodeDownloads(libraryId: String) async throws -> ABSLibraryEpisodeDownloadsPayload {
    let req = try authorizedRequest(path: "api/libraries/\(libraryId)/episode-downloads")
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    return try decoder.decode(ABSLibraryEpisodeDownloadsPayload.self, from: data)
  }

  /// Neuen Podcast anlegen (`POST /api/podcasts`).
  func createPodcastInLibrary(jsonBody: Data) async throws -> String {
    let req = try authorizedRequest(path: "api/podcasts", method: "POST", body: jsonBody, timeout: 180)
    let (data, resp) = try await authedData(for: req)
    guard let http = resp as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    try Self.throwForStatus(http, data: data)
    struct IdRow: Decodable {
      let id: String?
    }
    let row = try decoder.decode(IdRow.self, from: data)
    guard let id = row.id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
      throw ABSAPIError.decoding(
        DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing podcast id in response")))
    }
    return id
  }
}
