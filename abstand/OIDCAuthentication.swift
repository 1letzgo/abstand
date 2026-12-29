import AuthenticationServices
import CryptoKit
import Foundation
import Security

// SSO-Login (OpenID Connect) wie in audiobooth: Audiobookshelf selbst ist die OAuth-Relying-Party,
// die App redet nie direkt mit dem IdP. Ablauf:
//   1. `GET {server}/auth/openid?...` mit unterbundenen Redirects → 302 auf die IdP-Authorize-URL
//      plus die ABS-Session-Cookies des Flows.
//   2. IdP-URL in ASWebAuthenticationSession öffnen; Callback-Scheme `abstand://oauth` liefern
//      `code`/`state` zurück.
//   3. `GET {server}/auth/openid/callback` mit Code + PKCE-Verifier + Cookies → dasselbe
//      ABSLoginResponse wie `POST /login` (Session-Etablierung in AppModelSessionAuth).
// Serverseitig nötig: OIDC-Client `abstand` registriert und `abstand://oauth` unter den erlaubten
// Mobile-Redirect-URIs.
enum OIDCError: LocalizedError {
  case invalidServerURL
  case failedToConstructURL
  case noRedirect
  case invalidRedirectURI
  case badRequest(String)
  case noAuthorizationCode
  case authenticationFailed(String)
  case canceled

  var errorDescription: String? {
    switch self {
    case .invalidServerURL:
      return "Please enter a valid server URL."
    case .failedToConstructURL:
      return "Could not build the SSO login URL."
    case .noRedirect:
      return "The server did not start the SSO login. Is OpenID Connect enabled on the server?"
    case .invalidRedirectURI:
      return
        "Add abstand://oauth to the Allowed Mobile Redirect URIs of your Audiobookshelf server."
    case .badRequest(let message):
      return message
    case .noAuthorizationCode:
      return "The SSO login returned no authorization code."
    case .authenticationFailed(let error):
      return "SSO login failed: \(error)"
    case .canceled:
      return "SSO login canceled."
    }
  }
}

/// iOS: `OIDCPKCE` — 32 Zufallsbytes, Verifier/Challenge base64url ohne Padding (S256).
struct OIDCPKCE {
  let verifier: String
  let challenge: String

  init() {
    var buffer = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
    verifier = OIDCPKCE.base64URL(Data(buffer))
    challenge = OIDCPKCE.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

/// Ergebnis der Browser-Runde — Session-Etablierung übernimmt `AppModel.loginWithOIDC`.
struct OIDCLoginResult {
  let code: String
  let state: String?
  let verifier: String
  let cookies: [HTTPCookie]
}

final class OIDCAuthentication {
  /// Audiobookshelf-Redirect für die App (muss serverseitig freigegeben sein, siehe oben).
  static let callbackScheme = "abstand"
  static let callbackURL = "abstand://oauth"
  /// Client-Name, der in den ABS-Einstellungen als OIDC-Client registriert ist.
  static let clientID = "abstand"

  private let serverURL: String
  private let pkce = OIDCPKCE()
  private var webSession: ASWebAuthenticationSession?

  init(server: String) {
    self.serverURL = server
  }

  /// Führt die komplette Browser-Runde aus und liefert Code/State/Verifier/Cookies.
  func start() async throws -> OIDCLoginResult {
    guard let baseURL = ABSAPIClient.normalizeServerURL(serverURL) else {
      throw OIDCError.invalidServerURL
    }
    let (redirectURL, cookies) = try await fetchIDPRedirect(baseURL: baseURL)
    let callbackURL = try await authenticate(using: redirectURL)
    return try OIDCAuthentication.parseCallback(callbackURL, verifier: pkce.verifier, cookies: cookies)
  }

  /// `{server}/auth/openid` mit Query-Parametern des ABS-OIDC-Flows.
  static func authorizeURL(baseURL: URL, challenge: String) -> URL? {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("auth/openid"),
      resolvingAgainstBaseURL: false
    )
    components?.queryItems = [
      URLQueryItem(name: "client_id", value: clientID),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: "openid"),
      URLQueryItem(name: "redirect_uri", value: callbackURL),
      URLQueryItem(name: "callback", value: callbackURL),
      URLQueryItem(name: "code_challenge", value: challenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
    ]
    return components?.url
  }

  /// Schritt 1: Authorize-Request ohne Redirect-Follow — 302 `Location` + ABS-Cookies einsammeln.
  private func fetchIDPRedirect(baseURL: URL) async throws -> (URL, [HTTPCookie]) {
    guard let authURL = Self.authorizeURL(baseURL: baseURL, challenge: pkce.challenge) else {
      throw OIDCError.failedToConstructURL
    }
    var req = URLRequest(url: authURL)
    AbstandCustomHeadersStore.apply(to: &req)
    let (data, response) = try await Self.noRedirectSession.data(for: req)
    guard let http = response as? HTTPURLResponse else {
      throw OIDCError.noRedirect
    }
    if http.statusCode == 302, let location = http.value(forHTTPHeaderField: "Location"),
      let redirectURL = URL(string: location)
    {
      let headerFields = (http.allHeaderFields as? [String: String]) ?? [:]
      let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: authURL)
      return (redirectURL, cookies)
    }
    if http.statusCode == 400, let body = String(data: data, encoding: .utf8) {
      if body.contains("Invalid redirect_uri") {
        throw OIDCError.invalidRedirectURI
      }
      throw OIDCError.badRequest(body)
    }
    if http.statusCode == 404 {
      throw OIDCError.noRedirect
    }
    throw ABSAPIError.httpStatus(http.statusCode, String(data: data, encoding: .utf8))
  }

  /// Ephemere Session mit unterbundenen Redirects; lokalen selbstsignierten Hosts vertraut wie sonst.
  private static let noRedirectSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 12
    cfg.timeoutIntervalForResource = 20
    return URLSession(configuration: cfg, delegate: OIDCNoRedirectDelegate.shared, delegateQueue: nil)
  }()

  /// Schritt 2: IdP-Authorize-URL im System-Browser-Flow öffnen und den `abstand://oauth`-Callback abfangen.
  private func authenticate(using url: URL) async throws -> URL {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
      let session = ASWebAuthenticationSession(
        url: url,
        callbackURLScheme: Self.callbackScheme
      ) { callbackURL, error in
        if let callbackURL {
          cont.resume(returning: callbackURL)
        } else if let error = error as? ASWebAuthenticationSessionError,
          error.code == .canceledLogin
        {
          cont.resume(throwing: OIDCError.canceled)
        } else {
          cont.resume(
            throwing: error ?? OIDCError.authenticationFailed("No callback received."))
        }
      }
      session.presentationContextProvider = presentationContext
      // Nicht-ephemeral: IdP-Session-Cookies bleiben bestehen, erneute SSO-Logins gehen ohne neue
      // IdP-Anmeldung durch.
      session.prefersEphemeralWebBrowserSession = false
      webSession = session
      DispatchQueue.main.async {
        session.start()
      }
    }
  }

  /// Präsentationsanker für das Browser-Sheet: aktives Key-Window der App.
  private final class PresentationContext: NSObject,
    ASWebAuthenticationPresentationContextProviding
  {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      return scenes.first(where: { $0.activationState == .foregroundActive })?.windows
        .first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? UIWindow()
    }
  }

  private let presentationContext = PresentationContext()

  /// Schritt 3 vorbereiten: `code`/`state` aus dem Callback lesen.
  static func parseCallback(
    _ callbackURL: URL, verifier: String, cookies: [HTTPCookie]
  ) throws -> OIDCLoginResult {
    guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
      let queryItems = components.queryItems
    else {
      throw OIDCError.noAuthorizationCode
    }
    if let error = queryItems.first(where: { $0.name == "error" })?.value {
      throw OIDCError.authenticationFailed(error)
    }
    guard let code = queryItems.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
      throw OIDCError.noAuthorizationCode
    }
    let state = queryItems.first(where: { $0.name == "state" })?.value
    return OIDCLoginResult(code: code, state: state, verifier: verifier, cookies: cookies)
  }
}

/// Unterbindet Redirect-Following und delegiert Server-Trust an `AbstandTrustDelegate`.
nonisolated final class OIDCNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  static let shared = OIDCNoRedirectDelegate()

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    AbstandTrustDelegate.shared.urlSession(
      session, task: task, didReceive: challenge, completionHandler: completionHandler)
  }
}
