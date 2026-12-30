import SwiftUI

struct LoginView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  /// Sheet-Modus: weiteren Account hinzufügen (Felder leer, nach Erfolg schließen).
  var addAccountMode: Bool = false
  /// Sheet-Modus: aktiven Account erneut anmelden (Server fest, Daten bleiben erhalten).
  var reauthMode: Bool = false
  /// Fehler der Sheet-Modi lokal — nicht über das globale `errorMessage` (Root-Alert).
  @State private var addAccountError: String?
  @State private var server = ""
  @State private var username = ""
  @State private var password = ""
  @State private var busy = false
  /// Custom-Header für diesen Server (Keychain) — vor dem Login gespeichert, damit schon der
  /// Login-Request sie trägt (SSO / Reverse-Proxy).
  @State private var customHeaders: [ServerHTTPHeader] = []
  /// Anmeldearten des eingetragenen Servers; `nil`, solange er nicht geantwortet hat.
  @State private var serverStatus: ABSServerStatus?
  /// Server, dessen gespeicherte Header im Formular stehen.
  @State private var headersOrigin: String?

  private var isSheetMode: Bool { addAccountMode || reauthMode }

  private var showsPasswordLogin: Bool { serverStatus?.offersPassword ?? true }

  /// Server (Text + Header) → neue Statusabfrage.
  private var statusLookupKey: String {
    server.trimmingCharacters(in: .whitespacesAndNewlines) + "|" + customHeaders.map { $0.name + $0.value }.joined()
  }

  /// Bekannter Server neu eingetippt: dessen gespeicherte Header übernehmen — das leere Formular
  /// würde sie beim Anmelden sonst löschen, auch für den schon vorhandenen Account.
  private func adoptStoredHeadersIfServerChanged() {
    let origin = AbstandCustomHeadersStore.originKey(forServer: server)
    guard origin != headersOrigin else { return }
    headersOrigin = origin
    if ServerHTTPHeader.sanitized(customHeaders).isEmpty {
      customHeaders = AbstandCustomHeadersStore.load(forServer: server)
    }
  }

  private func signIn(_ method: AbstandSignInMethod) {
    adoptStoredHeadersIfServerChanged()
    Task {
      busy = true
      defer { busy = false }
      // Header-Werte gehören in den Keychain, nie in die UserDefaults-Konfiguration.
      AbstandCustomHeadersStore.save(customHeaders, forServer: server)
      guard isSheetMode else {
        await model.login(server: server, method: method)
        return
      }
      addAccountError = nil
      let failure =
        reauthMode
        ? await model.reauthenticate(method: method)
        : await model.addStoredAccount(server: server, method: method)
      if let failure {
        addAccountError = failure
      } else {
        dismiss()
      }
    }
  }

  private var headline: String {
    if reauthMode { return String(localized: "Sign in again") }
    return addAccountMode ? String(localized: "Add account") : "Abstand"
  }

  private var subheadline: String {
    if reauthMode {
      let host = ABSAPIClient.normalizeServerURL(model.serverURL)?.host ?? model.serverURL
      let reason = model.isSessionExpired ? String(localized: "Your session on \(host) has expired.") : String(localized: "Renew your session on \(host).")
      return reason + String(localized: " Downloads and progress stay on this device.")
    }
    return addAccountMode
      ? String(localized: "Sign in with another Audiobookshelf account.")
      : String(localized: "Sign in with your Audiobookshelf account.")
  }

  var body: some View {
    ZStack {
      AppThemeScreenBackground(ignoresSafeArea: true)
      ScrollView {
        VStack(alignment: .leading, spacing: AppTheme.Layout.blockSpacing) {
          VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
            Text(headline)
              .font(.largeTitle.weight(.semibold))
              .fontDesign(AppTheme.Typography.titleDesign)
              .foregroundStyle(model.appearancePalette.textPrimary)
            if !isSheetMode {
              Text("Audiobookshelf")
                .font(.title3.weight(.semibold))
                .abstandAccentForeground()
            }
            Text(subheadline)
            .font(.subheadline)
            .foregroundStyle(model.appearancePalette.textSecondary)
          }

          VStack(spacing: AppTheme.Layout.cardPadding) {
            if !reauthMode {
              VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
                AbstandLabeledTextField(
                  title: String(localized: "Server URL"), text: $server, textContentType: .URL, submitLabel: .next)
                ServerAddressHint(server: server)
              }
            }
            if showsPasswordLogin {
              AbstandLabeledTextField(
                title: String(localized: "Username"), text: $username, textContentType: .username, submitLabel: .next)
              AbstandLabeledTextField(
                title: String(localized: "Password"), text: $password, isSecure: true, textContentType: .password,
                submitLabel: .go)
                .onSubmit {
                  guard !busy, !server.isEmpty, !password.isEmpty, !username.isEmpty else { return }
                  signIn(.password(username: username, password: password))
                }
            }
            ServerCustomHeadersDisclosure(headers: $customHeaders)
          }
          .onAppear {
            if reauthMode {
              server = model.serverURL
              if username.isEmpty { username = model.reauthUsername }
            } else if addAccountMode {
              server = ""
              username = ""
              password = ""
            } else if server.isEmpty {
              server = model.serverURL
            }
            customHeaders = AbstandCustomHeadersStore.load(forServer: server)
            headersOrigin = AbstandCustomHeadersStore.originKey(forServer: server)
          }

          if let err = isSheetMode ? addAccountError : model.errorMessage, !err.isEmpty {
            Text(err)
              .font(.footnote)
              .foregroundStyle(AppTheme.danger)
          }

          VStack(spacing: AppTheme.Layout.cardPadding) {
            if showsPasswordLogin {
              Button {
                signIn(.password(username: username, password: password))
              } label: {
                HStack(spacing: AppTheme.Layout.inlineSpacing) {
                  if busy {
                    ProgressView()
                      .tint(model.appearancePalette.background)
                  }
                  Text(addAccountMode ? "Add account" : "Sign in")
                }
              }
              .buttonStyle(AbstandPrimaryButtonStyle())
              .disabled(
                busy || server.isEmpty || password.isEmpty
                  || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let serverStatus, serverStatus.offersOpenID {
              Button(serverStatus.openIDButtonTitle) { signIn(.openID) }
                .buttonStyle(AbstandPrimaryButtonStyle())
                .disabled(busy)
            }
          }
        }
        .task(id: statusLookupKey) {
          serverStatus = nil
          // Beim Tippen nicht jeden Buchstaben abfragen.
          try? await Task.sleep(for: .milliseconds(700))
          guard !Task.isCancelled, !server.isEmpty else { return }
          adoptStoredHeadersIfServerChanged()
          if !ServerHTTPHeader.sanitized(customHeaders).isEmpty {
            AbstandCustomHeadersStore.save(customHeaders, forServer: server)
          }
          let status = await ABSServerStatus.fetch(server: server)
          if !Task.isCancelled { serverStatus = status }
        }
        .padding(AppTheme.Layout.blockSpacing)
        .frame(maxWidth: AppTheme.Layout.readableFormMaxWidth)
        .frame(maxWidth: .infinity)
      }
      .abstandScrollScreenBackground()
      // Die Tastatur verdeckt sonst die Knöpfe unter dem Formular.
      .scrollDismissesKeyboard(.immediately)
      .refreshable {
        if !isSheetMode {
          await model.bootstrapFromStoredCredentials()
        }
      }
    }
    .abstandThemeRefresh()
  }
}

/// „Sign in again“-Sheet für den aktiven Account (Root bei abgelaufener Session, Settings → Account).
struct SessionReauthSheet: View {
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      LoginView(reauthMode: true)
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Not now") { dismiss() }
          }
        }
    }
    .presentationDetents([.large])
  }
}
