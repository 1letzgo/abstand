import SwiftUI

struct LoginView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  /// Sheet-Modus: weiteren Account hinzufügen (Felder leer, nach Erfolg schließen).
  var addAccountMode: Bool = false
  /// Fehler des „Add account“-Sheets lokal — nicht über das globale `errorMessage` (Root-Alert).
  @State private var addAccountError: String?
  @State private var server = ""
  @State private var username = ""
  @State private var password = ""
  @State private var busy = false
  /// Custom-Header für diesen Server (Keychain) — vor dem Login gespeichert, damit schon der
  /// Login-Request sie trägt (SSO / Reverse-Proxy).
  @State private var customHeaders: [ServerHTTPHeader] = []
  /// Anmeldeart wie in audiobooth: Segment-Auswahl zu Beginn (Passwort oder SSO).
  @State private var useSSO = false

  var body: some View {
    ZStack {
      AppThemeScreenBackground(ignoresSafeArea: true)
      ScrollView {
        VStack(alignment: .leading, spacing: AppTheme.Layout.blockSpacing) {
          VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
            Text(addAccountMode ? "Add account" : "Abstand")
              .font(.largeTitle.weight(.semibold))
              .fontDesign(AppTheme.Typography.titleDesign)
              .foregroundStyle(model.appearancePalette.textPrimary)
            if !addAccountMode {
              Text("Audiobookshelf")
                .font(.title3.weight(.semibold))
                .abstandAccentForeground()
            }
            Text(
              addAccountMode
                ? "Sign in with another Audiobookshelf account."
                : "Sign in with your Audiobookshelf account."
            )
            .font(.subheadline)
            .foregroundStyle(model.appearancePalette.textSecondary)
          }

          // Anmeldeart wie in audiobooth: Segment-Auswahl zu Beginn.
          Picker("Authentication method", selection: $useSSO) {
            Text("Password").tag(false)
            Text("SSO").tag(true)
          }
          .pickerStyle(.segmented)

          VStack(spacing: AppTheme.Layout.cardPadding) {
            AbstandLabeledTextField(
              title: "Server URL", text: $server, textContentType: .URL, submitLabel: .next)
            if !useSSO {
              AbstandLabeledTextField(
                title: "Username", text: $username, textContentType: .username, submitLabel: .next)
              AbstandLabeledTextField(
                title: "Password", text: $password, isSecure: true, textContentType: .password,
                submitLabel: .go)
            }
            ServerCustomHeadersDisclosure(headers: $customHeaders)
          }
          .onAppear {
            if addAccountMode {
              server = ""
              username = ""
              password = ""
            } else if server.isEmpty {
              server = model.serverURL
            }
            customHeaders = AbstandCustomHeadersStore.load(forServer: server)
          }

          if let err = addAccountMode ? addAccountError : model.errorMessage, !err.isEmpty {
            Text(err)
              .font(.footnote)
              .foregroundStyle(AppTheme.danger)
          }

          if useSSO {
            // SSO (OpenID Connect) — IdP-Anmeldung im System-Browser-Flow, kein Passwort in der App.
            Button {
              Task {
                busy = true
                defer { busy = false }
                // Header-Werte gehören in den Keychain, nie in die UserDefaults-Konfiguration.
                AbstandCustomHeadersStore.save(customHeaders, forServer: server)
                do {
                  let result = try await OIDCAuthentication(server: server).start()
                  if addAccountMode {
                    addAccountError = nil
                    if let failure = await model.addStoredAccountViaOIDC(
                      server: server, result: result)
                    {
                      addAccountError = failure
                    } else {
                      dismiss()
                    }
                  } else {
                    await model.loginWithOIDC(server: server, result: result)
                  }
                } catch OIDCError.canceled {
                  // Benutzer hat das Browser-Sheet abgebrochen — still zurück zum Formular.
                } catch {
                  if addAccountMode {
                    addAccountError = error.localizedDescription
                  } else {
                    model.errorMessage = error.localizedDescription
                  }
                }
              }
            } label: {
              HStack(spacing: AppTheme.Layout.inlineSpacing) {
                if busy {
                  ProgressView()
                    .tint(model.appearancePalette.background)
                }
                Text("Sign in with SSO")
              }
            }
            .buttonStyle(AbstandPrimaryButtonStyle())
            .disabled(busy || server.isEmpty)
            Text("Add abstand://oauth to the Allowed Mobile Redirect URIs of your Audiobookshelf server.")
              .font(.footnote)
              .foregroundStyle(model.appearancePalette.textSecondary)
              .textSelection(.enabled)
          } else {
            Button {
              Task {
                busy = true
                defer { busy = false }
                // Header-Werte gehören in den Keychain, nie in die UserDefaults-Konfiguration.
                AbstandCustomHeadersStore.save(customHeaders, forServer: server)
                if addAccountMode {
                  addAccountError = nil
                  if let failure = await model.addStoredAccount(
                    server: server, username: username, password: password)
                  {
                    addAccountError = failure
                  } else {
                    dismiss()
                  }
                } else {
                  await model.login(server: server, username: username, password: password)
                }
              }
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
            .disabled(busy || server.isEmpty || username.isEmpty || password.isEmpty)
          }
        }
        .padding(AppTheme.Layout.blockSpacing)
        .frame(maxWidth: AppTheme.Layout.readableFormMaxWidth)
        .frame(maxWidth: .infinity)
      }
      .abstandScrollScreenBackground()
      .refreshable {
        if !addAccountMode {
          await model.bootstrapFromStoredCredentials()
        }
      }
    }
    .abstandThemeRefresh()
  }
}
