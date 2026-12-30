import SwiftUI

/// Tonausgabe wählen: AirPlay und Bluetooth über das System, darunter Chromecast-Geräte im WLAN.
struct AudioOutputSheet: View {
  @ObservedObject var cast: CastOutput
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ServerAdminScrollScreen {
        VStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
          localSection
          castSection
        }
      }
      .navigationTitle("Audio output")
      .navigationBarTitleDisplayMode(.inline)
      .toolbarBackground(model.appearancePalette.background, for: .navigationBar)
      .toolbarColorScheme(model.resolvedInterfaceColorScheme, for: .navigationBar)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .preferredColorScheme(model.resolvedInterfaceColorScheme)
    .tint(model.appearanceAccentColor)
    .onAppear { cast.startScan() }
    .onDisappear { cast.stopScan() }
  }

  private var localSection: some View {
    LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
      AbstandGroupedCard {
        Button {
          cast.disconnect()
          dismiss()
        } label: {
          SettingsCardActionRow(
            icon: "iphone",
            title: String(localized: "This device"),
            trailingIcon: cast.connected == nil ? "checkmark" : nil
          )
        }
        .buttonStyle(.plain)
      }
      if cast.connected == nil {
        AbstandGroupedCard {
          HStack(spacing: AppTheme.Layout.rowSpacing) {
            SettingsCardIcon(systemName: "airplay.audio")
            Text("AirPlay and Bluetooth")
              .font(.body)
              .foregroundStyle(model.appearancePalette.textPrimary)
            Spacer(minLength: 0)
            FullPlayerAirPlayButton()
              .frame(width: AppTheme.Layout.minTapTarget, height: AppTheme.Layout.minTapTarget)
              .accessibilityLabel("AirPlay and Bluetooth")
          }
          .settingsCardRowFrame()
        }
      }
    }
  }

  private var castSection: some View {
    ServerAdminSection(title: "Chromecast") {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
        if shownDevices.isEmpty {
          AbstandGroupedCard {
            SettingsCardInfoRow(
              icon: "wifi",
              title: String(localized: "Looking for devices…"),
              subtitle: String(localized: "The device must be on the same Wi-Fi.")
            )
          }
        }
        ForEach(shownDevices) { device in
          let isConnected = device.id == cast.connected?.id
          AbstandGroupedCard {
            VStack(spacing: 0) {
              Button {
                if !isConnected { cast.connect(device) }
              } label: {
                SettingsCardActionRow(
                  icon: "tv.and.hifispeaker.fill",
                  title: device.name,
                  trailingIcon: isConnected ? "checkmark" : nil,
                  isBusy: device.id == cast.connectingId
                )
              }
              .buttonStyle(.plain)
              if isConnected, let volume = cast.volume {
                CastVolumeRow(cast: cast, level: volume)
              }
            }
          }
        }
        Text(note)
          .font(.footnote)
          .foregroundStyle(model.appearancePalette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// Verbundenes Gerät zeigen, auch wenn die Suche es (noch) nicht meldet.
  private var shownDevices: [CastDevice] {
    guard let connected = cast.connected, !cast.devices.contains(where: { $0.id == connected.id })
    else { return cast.devices }
    return [connected] + cast.devices
  }

  private var note: LocalizedStringKey {
    if cast.connectionFailed {
      return "Couldn’t connect. Check that the device is on and on the same Wi-Fi."
    }
    return
      "A Chromecast plays directly from your server, at up to 2× speed. Equalizer and even volume don’t apply there. Keep abstand open for the sleep timer to stop it."
  }
}

private struct CastVolumeRow: View {
  let cast: CastOutput
  let level: Double
  @EnvironmentObject private var model: AppModel
  @State private var dragged: Double?

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: "speaker.wave.2")
      Slider(
        value: Binding(get: { dragged ?? level }, set: { dragged = $0 }), in: 0...1
      ) {
        Text("Volume")
      } onEditingChanged: { editing in
        guard !editing, let value = dragged else { return }
        cast.setVolume(value)
        dragged = nil
      }
    }
    .settingsCardRowFrame()
  }
}

/// Einstellungen > Playback: Chromecast im Player anbieten.
struct SettingsCastToggleRow: View {
  @ObservedObject var cast: CastOutput

  var body: some View {
    SettingsCardToggleRow(
      icon: "tv.and.hifispeaker.fill",
      title: "Chromecast",
      subtitle: String(localized: "Offers Chromecast devices on your Wi-Fi as audio output in the player."),
      isOn: $cast.isEnabled
    )
  }
}
