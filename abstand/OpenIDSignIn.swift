import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// Wie sich der Nutzer beim Server anmeldet.
enum AbstandSignInMethod {
  case password(username: String, password: String)
  /// Über den Anmeldedienst des Servers (Authentik, Keycloak, …) im Browserfenster.
  case openID

  @MainActor
  func signIn(server: URL) async throws -> ABSLoginResponse {
    switch self {
    case .password(let username, let password):
      return try await ABSAPIClient.login(
        server: server, username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
    case .openID:
      return try await OpenIDSignIn().signIn(server: server)
    }
  }
}

/// Öffentlicher Serverstatus (`GET /status`) — welche Anmeldearten bietet er an?
struct ABSServerStatus: Decodable {
  struct FormData: Decodable {
    let authOpenIDButtonText: String?
  }

  let authMethods: [String]?
  let authFormData: FormData?

  var offersOpenID: Bool { authMethods?.contains("openid") == true }
  /// Ältere Server nennen keine Methoden — dann gilt Benutzername + Passwort.
  var offersPassword: Bool { authMethods.map { $0.isEmpty || $0.contains("local") } ?? true }

  var openIDButtonTitle: String {
    let text = authFormData?.authOpenIDButtonText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return text.isEmpty ? String(localized: "Sign in with OpenID") : text
  }

  static func fetch(server: String) async -> ABSServerStatus? {
    guard let url = ABSAPIClient.normalizeServerURL(server), url.host != nil else { return nil }
    var req = URLRequest(url: url.appendingPathComponent("status"), timeoutInterval: 8)
    AbstandCustomHeadersStore.apply(to: &req)
    let config = URLSessionConfiguration.ephemeral
    let session = URLSession(configuration: config, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    guard let (data, resp) = try? await session.data(for: req),
      (resp as? HTTPURLResponse)?.statusCode == 200
    else { return nil }
    return try? ABSJSON.decoder().decode(ABSServerStatus.self, from: data)
  }
}

enum OpenIDSignInError: LocalizedError {
  case rejected(String?)
  /// Der Server kennt unsere Rückadresse noch nicht (400 „Invalid redirect_uri“).
  case redirectNotAllowed
  case cannotOpen
  case invalidAnswer

  var errorDescription: String? {
    switch self {
    case .rejected(let text):
      if let text, !text.isEmpty { return String(localized: "OpenID sign-in failed: \(text)") }
      return String(localized: "OpenID sign-in failed.")
    case .redirectNotAllowed:
      return String(
        localized:
          "Your server doesn’t allow sign-in from abstand yet. Ask your server admin to add \(OpenIDSignIn.redirectURI) under Settings → Authentication → Allowed Mobile Redirect URIs.")
    case .cannotOpen: return String(localized: "Couldn’t open the sign-in page.")
    case .invalidAnswer: return String(localized: "The sign-in service sent an invalid answer.")
    }
  }
}

/// OpenID-Anmeldung nach dem Mobil-Ablauf von Audiobookshelf (PKCE):
/// 1. `/auth/openid` liefert die Adresse des Anmeldedienstes und eine Server-Session (Cookie).
/// 2. Anmeldung im System-Browserfenster, Rückkehr über `abstand://oauth`.
/// 3. `/auth/openid/callback` mit derselben Session tauscht den Code gegen die Tokens.
///
/// Fremd-Apps müssen eine eigene Rückadresse nutzen, `audiobookshelf://oauth` gehört der offiziellen App. Der
/// Server erlaubt `abstand://oauth` erst, wenn der Admin sie einträgt. Das Browserfenster fängt sie selbst ab — das Schema muss (und darf) die App nicht registrieren.
@MainActor
final class OpenIDSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
  nonisolated static let callbackScheme = "abstand"
  nonisolated static let redirectURI = "abstand://oauth"

  private var webSession: ASWebAuthenticationSession?

  func signIn(server: URL) async throws -> ABSLoginResponse {
    // Eigene kurzlebige Session: Cookies nur für diesen Ablauf, Weiterleitungen nicht folgen.
    let session = URLSession(
      configuration: .ephemeral, delegate: OpenIDRequestDelegate(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    let verifier = Self.randomToken()
    let state = Self.randomToken()
    let start = try Self.url(
      server, path: "auth/openid",
      query: [
        "response_type": "code",
        "client_id": "abstand",
        "redirect_uri": Self.redirectURI,
        "code_challenge": Self.challenge(for: verifier),
        "code_challenge_method": "S256",
        "state": state,
      ])
    let (startData, startResponse) = try await session.data(for: Self.request(start))
    guard let http = startResponse as? HTTPURLResponse else { throw ABSAPIError.emptyBody }
    guard (300 ..< 400).contains(http.statusCode), let location = http.value(forHTTPHeaderField: "Location"),
      let providerURL = URL(string: location, relativeTo: start)?.absoluteURL
    else {
      let text = Self.shortText(startData)
      if http.statusCode == 400, text?.localizedCaseInsensitiveContains("Invalid redirect_uri") == true {
        throw OpenIDSignInError.redirectNotAllowed
      }
      throw OpenIDSignInError.rejected(text)
    }

    let callback = try await authenticate(at: providerURL)
    let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    if let error = value("error") { throw OpenIDSignInError.rejected(value("error_description") ?? error) }
    // `state` muss unverändert zurückkommen, sonst stammt die Antwort nicht aus dieser Anmeldung.
    guard let code = value("code"), !code.isEmpty, value("state") == state else {
      throw OpenIDSignInError.invalidAnswer
    }

    let finish = try Self.url(
      server, path: "auth/openid/callback",
      query: ["state": state, "code": code, "code_verifier": verifier])
    let (data, response) = try await session.data(for: Self.request(finish))
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw OpenIDSignInError.rejected(Self.shortText(data))
    }
    do {
      return try ABSJSON.decoder().decode(ABSLoginResponse.self, from: data)
    } catch {
      throw ABSAPIError.decoding(error)
    }
  }

  private func authenticate(at url: URL) async throws -> URL {
    guard UIApplication.shared.connectedScenes.contains(where: { $0 is UIWindowScene }) else {
      throw OpenIDSignInError.cannotOpen
    }
    return try await withCheckedThrowingContinuation { continuation in
      let session = ASWebAuthenticationSession(url: url, callback: .customScheme(Self.callbackScheme)) {
        callbackURL, error in
        if let callbackURL {
          continuation.resume(returning: callbackURL)
        } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
          continuation.resume(throwing: CancellationError())
        } else {
          continuation.resume(throwing: error ?? OpenIDSignInError.cannotOpen)
        }
      }
      session.presentationContextProvider = self
      webSession = session
      session.start()
    }
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    // `authenticate` hat vorher geprüft, dass es eine Szene gibt.
    return scene.map { $0.keyWindow ?? ASPresentationAnchor(windowScene: $0) }!
  }

  // MARK: - Hilfen

  private static func request(_ url: URL) -> URLRequest {
    var req = URLRequest(url: url, timeoutInterval: 20)
    AbstandCustomHeadersStore.apply(to: &req)
    return req
  }

  private static func url(_ server: URL, path: String, query: [String: String]) throws -> URL {
    guard var comp = URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false)
    else { throw ABSAPIError.invalidURL }
    // Selbst kodieren: `queryItems` lässt `+` stehen, das der Server als Leerzeichen liest.
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    comp.percentEncodedQueryItems = query.map {
      URLQueryItem(name: $0.key, value: $0.value.addingPercentEncoding(withAllowedCharacters: allowed))
    }
    guard let url = comp.url else { throw ABSAPIError.invalidURL }
    return url
  }

  /// Kurze Klartext-Antwort des Servers; HTML-Fehlerseiten nicht anzeigen.
  private static func shortText(_ data: Data) -> String? {
    guard let text = String(data: data.prefix(300), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("{")
    else { return nil }
    return text
  }

  nonisolated static func randomToken() -> String {
    var generator = SystemRandomNumberGenerator()
    let bytes = (0 ..< 32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    return base64URL(Data(bytes))
  }

  nonisolated static func challenge(for verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  nonisolated private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

/// TLS wie überall; Weiterleitungen werden nicht verfolgt, sondern als Antwort gelesen.
private nonisolated final class OpenIDRequestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    AbstandTrustDelegate.handle(challenge, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
