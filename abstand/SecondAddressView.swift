import SwiftUI

/// Settings › Account › Second address.
struct SettingsSecondAddressView: View {
  @EnvironmentObject private var model: AppModel
  @State private var address = ""
  @State private var headers: [ServerHTTPHeader] = []
  @State private var headersOrigin: String?
  @State private var busy = false
  @State private var statusMessage: String?
  @State private var statusIsError = false

  var body: some View {
    let palette = model.appearancePalette
    ServerAdminScrollScreen {
      ServerAdminSection(title: String(localized: "Second address")) {
        VStack(alignment: .leading, spacing: AppTheme.Layout.cardPadding) {
          Text(
            "abstand uses your home address at home and the other one when you're out. Both have to lead to the same server."
          )
          .font(.subheadline)
          .foregroundStyle(palette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)

          VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
            Text("Main address")
              .font(.caption.weight(.medium))
              .foregroundStyle(palette.textSecondary)
            addressLine(model.serverURL, inUse: !model.isUsingSecondServerAddress)
          }

          VStack(alignment: .leading, spacing: AppTheme.Layout.compactSpacing) {
            AbstandLabeledTextField(
              title: String(localized: "Second address"), text: $address, textContentType: .URL, submitLabel: .done)
              .keyboardType(.URL)
            ServerAddressHint(server: address)
            if model.isUsingSecondServerAddress {
              inUseLabel
            }
          }

          ServerCustomHeadersDisclosure(headers: $headers)

          Button {
            Task { await save(address) }
          } label: {
            HStack(spacing: AppTheme.Layout.inlineSpacing) {
              if busy {
                ProgressView().controlSize(.small).tint(palette.background)
              }
              Text("Save")
            }
          }
          .buttonStyle(AbstandPrimaryButtonStyle())
          .disabled(busy || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

          if !model.secondServerAddress.isEmpty {
            Button("Remove second address", role: .destructive) {
              Task { await save("") }
            }
            .buttonStyle(.plain)
            .font(.subheadline)
            .foregroundStyle(AppTheme.danger)
            .frame(maxWidth: .infinity, minHeight: AppTheme.Layout.minTapTarget)
            .disabled(busy)
          }

          if let statusMessage {
            Text(statusMessage)
              .font(.footnote)
              .foregroundStyle(statusIsError ? AppTheme.danger : palette.textSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
    .navigationTitle("Second address")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .onAppear {
      guard address.isEmpty else { return }
      address = model.secondServerAddress
      loadHeaders()
    }
    .onChange(of: address) { loadHeaders() }
  }

  private func addressLine(_ text: String, inUse: Bool) -> some View {
    HStack(spacing: AppTheme.Layout.inlineSpacing) {
      Text(text)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 0)
      if inUse, !model.secondServerAddress.isEmpty { inUseLabel }
    }
  }

  private var inUseLabel: some View {
    Label("In use", systemImage: "checkmark.circle.fill")
      .font(.caption.weight(.medium))
      .foregroundStyle(model.appearanceAccentColor)
  }

  /// Gespeicherte Header gehören zur Adresse — beim Tippen einer anderen neu laden.
  private func loadHeaders() {
    let origin = AbstandCustomHeadersStore.originKey(forServer: address)
    guard origin != headersOrigin else { return }
    headersOrigin = origin
    let stored = AbstandCustomHeadersStore.load(forServer: address)
    if !stored.isEmpty || headers.isEmpty { headers = stored }
  }

  private func save(_ value: String) async {
    busy = true
    defer { busy = false }
    statusMessage = nil
    let result = await model.saveSecondServerAddress(value, headers: headers)
    statusIsError = false
    switch result {
    case .saved: statusMessage = String(localized: "Saved. This address works.")
    case .savedUnreachable:
      statusMessage = String(localized: "Saved. This address can't be reached from here right now.")
    case .removed:
      address = ""
      statusMessage = String(localized: "Removed.")
    case .failed(let text):
      statusIsError = true
      statusMessage = text
    }
  }
}
