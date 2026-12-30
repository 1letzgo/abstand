import SwiftUI

/// Hinweise unter der Serveradresse: nur im Heimnetz erreichbar bzw. unverschlüsselt über das Internet.
struct ServerAddressHint: View {
  @EnvironmentObject private var model: AppModel
  let server: String

  var body: some View {
    if Self.isHomeNetworkOnly(server) {
      hint("This address only works in your home network.", icon: "house")
        .foregroundStyle(model.appearancePalette.textSecondary)
    } else if Self.isUnencryptedPublic(server) {
      hint(
        "This address is not encrypted. Others could read your password. Use https:// if your server supports it.",
        icon: "lock.open")
        .foregroundStyle(AppTheme.danger)
    }
  }

  private func hint(_ text: LocalizedStringKey, icon: String) -> some View {
    Label(text, systemImage: icon)
      .font(.footnote)
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// Private Adressen — ohne localhost und ohne VPN-Adressen (Tailscale: 100.64.0.0/10, fd7a:115c:a1e0::/48), die gehen überall.
  nonisolated static func isHomeNetworkOnly(_ server: String) -> Bool {
    guard let host = ABSAPIClient.normalizeServerURL(server)?.host,
      AbstandTrustDelegate.acceptsSelfSigned(host: host)
    else { return false }
    let plain = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if plain.hasPrefix("fd7a:115c:a1e0") || plain == "localhost" || plain == "::1" { return false }
    let labels = plain.split(separator: ".")
    return !(labels.count == 4 && (labels[0] == "100" || labels[0] == "127"))
  }

  /// `http://` zu einer Adresse, die nicht erkennbar im eigenen Netz liegt: Das Passwort ginge offen durchs Internet.
  nonisolated static func isUnencryptedPublic(_ server: String) -> Bool {
    guard let url = ABSAPIClient.normalizeServerURL(server), url.scheme?.lowercased() == "http",
      let host = url.host?.lowercased(), !AbstandTrustDelegate.acceptsSelfSigned(host: host)
    else { return false }
    // Namen ohne Punkt und die üblichen Router-Endungen gibt es nur im lokalen Netz.
    let localSuffixes = [".lan", ".home", ".home.arpa", ".internal", ".fritz.box"]
    return host.contains(".") && !localSuffixes.contains { host.hasSuffix($0) }
  }
}
