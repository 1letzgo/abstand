import UIKit

/// Zeigt „Server certificate changed“ über dem gerade sichtbaren Screen. UIKit statt SwiftUI-`.alert`:
/// die Frage kann im Login, in einem Sheet oder über dem Vollbild-Player auftauchen — ein Root-Alert
/// käme dort nicht durch.
@MainActor
final class ServerCertificateAlertPresenter {
  static let shared = ServerCertificateAlertPresenter()

  private var observer: NSObjectProtocol?
  private weak var visibleAlert: UIAlertController?
  /// Nach „Trust new certificate“ (Verbindung erneut prüfen).
  private var onTrusted: (() -> Void)?

  func start(onTrusted: @escaping () -> Void) {
    self.onTrusted = onTrusted
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(
      forName: .abstandServerCertificateChanged, object: nil, queue: .main
    ) { note in
      guard let server = note.userInfo?["server"] as? String,
        let fingerprint = note.userInfo?["fingerprint"] as? String
      else { return }
      MainActor.assumeIsolated {
        ServerCertificateAlertPresenter.shared.present(server: server, fingerprint: fingerprint)
      }
    }
  }

  private func present(server: String, fingerprint: String) {
    guard visibleAlert == nil, let presenter = Self.topViewController() else { return }
    let alert = UIAlertController(
      title: String(localized: "Server certificate changed"),
      message:
        String(localized: "\(server) now identifies itself with a different certificate than before. ")
        + String(localized: "Only trust it if you renewed the certificate yourself."),
      preferredStyle: .alert
    )
    alert.addAction(
      UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
        AbstandCertificateStore.decline(server: server, fingerprint: fingerprint)
      })
    alert.addAction(
      UIAlertAction(title: String(localized: "Trust new certificate"), style: .destructive) { [weak self] _ in
        AbstandCertificateStore.trust(server: server, fingerprint: fingerprint)
        self?.onTrusted?()
      })
    visibleAlert = alert
    presenter.present(alert, animated: true)
  }

  private static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    var top = scene?.keyWindow?.rootViewController
    while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
    return top
  }
}
