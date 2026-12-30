import Combine
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

private enum ServerAdminLayoutMetrics {
  /// Max. Breite von Text-/Secure-Eingabefeldern in Settings-Kartenzeilen.
  static let inputFieldMaxWidth: CGFloat = 180
  /// Online-/Offline-Statuspunkt vor Benutzernamen.
  static let userStatusDotSize: CGFloat = 8
  /// Label-Spalte in kompakten Meta-Zeilen (Admin-Detailkarten).
  static let compactMetaLabelColumnWidth: CGFloat = 72
}

// MARK: - Shared layout

/// `internal`, nicht `private`: von `StatsDetailScrollScreen` (StatsTabView.swift) als
/// gemeinsames Grundgerüst wiederverwendet — identisches Screen-Gerüst für Settings-Unterseiten.
struct ServerAdminScrollScreen<Content: View>: View {
  @EnvironmentObject private var model: AppModel
  @ViewBuilder let content: () -> Content

  var body: some View {
    ScrollView {
      content()
        .padding(.horizontal, AppTheme.Layout.tabPaddingH)
        .padding(.top, AppTheme.Layout.withinSectionSpacing)
        .padding(
          .bottom,
          AppTheme.Layout.scrollBottomInsetBase + model.nowPlayingAccessoryScrollBottomInset
        )
    }
    .abstandScrollScreenBackground(ignoreSafeArea: true)
  }
}

/// Wie `Form`-Section in App Settings: enger Abstand Überschrift → Inhalt, `sectionSpacing` nur zwischen Blöcken.
struct ServerAdminSection<Content: View>: View {
  let title: String
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
      TabContentSectionTitle(title: title)
      content()
    }
  }
}

extension View {
  /// Interaktive Zeile (Toggle, Picker, Secure Field).
  func settingsCardRowFrame(alignment: Alignment = .leading) -> some View {
    abstandCardListRowFrame(alignment: alignment)
  }

  /// Kompakte Nur-Lese- oder Nav-Zeile.
  func settingsCardCompactRowFrame(alignment: Alignment = .center) -> some View {
    abstandCardListRowFrame(alignment: alignment)
  }
}

struct ServerAdminNavRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  @Environment(\.appearanceThemeRevision) private var themeRevision
  let icon: String
  let title: String
  let subtitle: String?

  var body: some View {
    let _ = themeRevision
    let palette = model.appearancePalette
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      Image(systemName: icon)
        .font(.body.weight(.semibold))
        .foregroundStyle(themeAccent)
        .frame(width: AppTheme.Layout.settingsIconColumnWidth, alignment: .center)
      VStack(alignment: .leading, spacing: subtitle == nil ? 0 : AppTheme.Layout.tightSpacing) {
        Text(title)
          .font(.body.weight(.medium))
          .foregroundStyle(palette.textPrimary)
        if let subtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
        }
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(palette.textSecondary)
    }
    .settingsCardCompactRowFrame(alignment: .leading)
  }
}

// MARK: - Settings card rows

struct SettingsCardIcon: View {
  @Environment(\.themeAccent) private var themeAccent
  @Environment(\.appearanceThemeRevision) private var themeRevision
  let systemName: String
  var tint: Color?

  var body: some View {
    let _ = themeRevision
    Image(systemName: systemName)
      .font(.body.weight(.semibold))
      .foregroundStyle(tint ?? themeAccent)
      .frame(width: AppTheme.Layout.settingsIconColumnWidth, alignment: .center)
  }
}

struct SettingsCardToggleRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  let icon: String
  let title: String
  /// Erklärzeile unter dem Titel (statt loser `Text`-Blöcke neben der Zeile).
  var subtitle: String? = nil
  @Binding var isOn: Bool

  var body: some View {
    let palette = model.appearancePalette
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Toggle(isOn: $isOn) {
        VStack(alignment: .leading, spacing: subtitle == nil ? 0 : AppTheme.Layout.tightSpacing) {
          Text(title)
            .font(.body)
            .foregroundStyle(palette.textPrimary)
          if let subtitle {
            Text(subtitle)
              .font(.caption)
              .foregroundStyle(palette.textSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .tint(themeAccent)
    }
    .settingsCardRowFrame()
  }
}

struct SettingsCardAppearanceModeRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  @Environment(\.appearanceThemeRevision) private var themeRevision
  @Binding var selection: AppearanceMode

  var body: some View {
    let _ = themeRevision
    VStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
      HStack(spacing: AppTheme.Layout.rowSpacing) {
        SettingsCardIcon(systemName: "circle.lefthalf.filled")
        Text("Appearance")
          .font(.body)
          .foregroundStyle(model.appearancePalette.textPrimary)
        Spacer(minLength: 0)
      }
      Picker("Appearance", selection: $selection) {
        ForEach(AppearanceMode.allCases) { mode in
          Text(mode.label).tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .tint(themeAccent)
      .id(themeRevision)
    }
    .padding(.vertical, AppTheme.Layout.compactSpacing)
    .settingsCardRowFrame()
  }
}

struct SettingsCardColorPickerRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  let icon: String
  let title: String

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      // Kein `.id(themeRevision)` — sonst wird der Picker nach jeder Wahl neu
      // aufgebaut und akzeptiert keine weiteren Auswahlen.
      ColorPicker(
        "",
        selection: Binding(
          get: { model.appearanceAccentColor },
          set: { model.setAppearanceAccentColor($0) }
        ),
        supportsOpacity: false
      )
      .labelsHidden()
      .tint(themeAccent)
    }
    .settingsCardRowFrame()
  }
}

struct SettingsCardPickerRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  @Binding var selection: String
  let options: [(id: String, label: String)]
  var isEnabled: Bool = true

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Picker(title, selection: $selection) {
        ForEach(options, id: \.id) { opt in
          Text(opt.label).tag(opt.id)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      // Neutral statt akzentfarben: die Zeile zeigt einen Zustand, sie ruft nicht zur Tat auf.
      .tint(model.appearancePalette.textPrimary)
      .disabled(!isEnabled)
    }
    .settingsCardRowFrame()
    .opacity(isEnabled ? 1 : 0.45)
  }
}

struct SettingsSkipSecondsPickerRow: View {
  @EnvironmentObject private var model: AppModel
  let title: String
  let backward: Bool
  @Binding var seconds: Int

  private var rowIcon: String {
    backward
      ? PlaybackController.gobackwardSystemImage(seconds: seconds)
      : PlaybackController.goforwardSystemImage(seconds: seconds)
  }

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: rowIcon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Picker(title, selection: $seconds) {
        ForEach(PlaybackController.skipIntervalOptions, id: \.self) { value in
          Text("\(value) s").tag(value)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      // Neutral statt akzentfarben: die Zeile zeigt einen Zustand, sie ruft nicht zur Tat auf.
      .tint(model.appearancePalette.textPrimary)
    }
    .settingsCardRowFrame()
  }
}

/// Kompakte Info-Karte (Titel oben, Wert unten) — wie Streak-Kacheln in Stats.
struct SettingsMetricCard: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  var tint: Color?
  let title: String
  let value: String

  private var resolvedTint: Color { tint ?? model.appearanceAccentColor }

  var body: some View {
    let palette = model.appearancePalette
    let textColumn = VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(palette.textSecondary)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
      Text(value.isEmpty ? "—" : value)
        .font(.headline.weight(.bold))
        .foregroundStyle(palette.textPrimary)
        .minimumScaleFactor(0.7)
        .lineLimit(1)
    }

    AbstandGroupedCard {
      HStack(alignment: .center, spacing: AppTheme.Layout.rowSpacing) {
        Image(systemName: icon)
          .font(.title3)
          .foregroundStyle(resolvedTint)
          .frame(width: AppTheme.Layout.settingsIconColumnWidth, alignment: .center)
        textColumn
        Spacer(minLength: 0)
      }
      .abstandCardListRowFrame()
    }
  }
}

/// Gleich hohe Admin-Metrik-Kachel (Wert + Label) für User-Summary und Library-Stats.
private struct ServerAdminMetricTile: View {
  @EnvironmentObject private var model: AppModel
  let value: String
  let label: String
  var valueColor: Color?

  var body: some View {
    let palette = model.appearancePalette
    // Abweichende Paddings (inlineSpacing/cardPadding) bewusst durchgereicht — Kachel-Optik bleibt identisch.
    AbstandGroupedCard(
      horizontalPadding: AppTheme.Layout.inlineSpacing,
      verticalPadding: AppTheme.Layout.cardPadding
    ) {
      VStack(spacing: AppTheme.Layout.compactSpacing) {
        Text(value.isEmpty ? "—" : value)
          .font(.title2.weight(.bold))
          .foregroundStyle(valueColor ?? palette.textPrimary)
          .lineLimit(1)
          .minimumScaleFactor(0.7)
        Text(label)
          .font(.caption)
          .foregroundStyle(palette.textSecondary)
          .multilineTextAlignment(.center)
          .lineLimit(2)
          .minimumScaleFactor(0.85)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
  }
}

/// Passwortzeile wie Picker-Zeilen: Titel links, Eingabe rechts (ohne doppeltes Label/Placeholder).
struct SettingsCardSecureFieldRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  @Binding var text: String
  var placeholder: String = "••••••••"
  /// Password AutoFill: `.password` (aktuell) bzw. `.newPassword` (neu + Bestätigung).
  var textContentType: UITextContentType? = nil

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      SecureField(
        "",
        text: $text,
        prompt: Text(placeholder).foregroundStyle(model.appearancePalette.textSecondary.opacity(0.55))
      )
      .font(.body)
      .foregroundStyle(model.appearancePalette.textPrimary)
      .multilineTextAlignment(.trailing)
      .textContentType(textContentType)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .frame(maxWidth: ServerAdminLayoutMetrics.inputFieldMaxWidth)
      .accessibilityLabel(title)
    }
    .settingsCardRowFrame()
  }
}

/// Read-only Username für Password AutoFill (Strong Password füllt New + Confirm nur mit Username-Kontext zuverlässig).
struct SettingsCardUsernameAutofillRow: View {
  @EnvironmentObject private var model: AppModel
  let username: String

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: "person.fill")
      Text("Username")
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      TextField("", text: .constant(username))
        .font(.body)
        .foregroundStyle(model.appearancePalette.textSecondary)
        .multilineTextAlignment(.trailing)
        .textContentType(.username)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .disabled(true)
        .frame(maxWidth: ServerAdminLayoutMetrics.inputFieldMaxWidth)
        .accessibilityLabel("Username")
        .accessibilityValue(username)
    }
    .settingsCardRowFrame()
  }
}

struct SettingsCardDivider: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    Divider()
      .overlay(model.appearancePalette.textSecondary.opacity(0.25))
      .padding(.vertical, AppTheme.Layout.settingsCardDividerSpacing)
  }
}

struct SettingsCardStepperRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  let valueLabel: String
  @Binding var value: Int
  let range: ClosedRange<Int>

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Text(valueLabel)
        .font(.subheadline)
        .foregroundStyle(model.appearancePalette.textSecondary)
        .monospacedDigit()
        .frame(minWidth: AppTheme.Layout.metaValueColumnMinWidth, alignment: .trailing)
      Stepper("", value: $value, in: range)
        .labelsHidden()
        .tint(model.appearanceAccentColor)
    }
    .settingsCardRowFrame()
  }
}

struct SettingsCardAutoDownloadIntervalRow: View {
  @EnvironmentObject private var model: AppModel
  @Binding var selection: PodcastAutoDownloadInterval

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: "clock.arrow.circlepath")
      Text("Interval")
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Picker("Interval", selection: $selection) {
        ForEach(PodcastAutoDownloadInterval.allCases) { interval in
          Text(interval.label).tag(interval)
        }
      }
      .pickerStyle(.menu)
      .labelsHidden()
      // Neutral statt akzentfarben: die Zeile zeigt einen Zustand, sie ruft nicht zur Tat auf.
      .tint(model.appearancePalette.textPrimary)
    }
    .settingsCardRowFrame()
  }
}

/// Aktionszeile in einer Settings-Karte (Clear cache, Log out, Remove from library, …).
/// `tint` färbt Symbol + Titel (z. B. `AppTheme.danger`), `isBusy` ersetzt das Endsymbol
/// durch einen Spinner — damit sehen alle Aktionszeilen der App gleich aus.
struct SettingsCardActionRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  var subtitle: String? = nil
  var trailingIcon: String? = nil
  var trailingText: String? = nil
  var tint: Color? = nil
  var isEnabled: Bool = true
  var isBusy: Bool = false

  var body: some View {
    let palette = model.appearancePalette
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon, tint: tint)
      VStack(alignment: .leading, spacing: subtitle == nil ? 0 : AppTheme.Layout.tightSpacing) {
        Text(title)
          .font(.body.weight(.medium))
          .foregroundStyle(tint ?? palette.textPrimary)
        if let subtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
      if isBusy {
        ProgressView()
          .controlSize(.small)
          .tint(model.appearanceAccentColor)
      } else if let trailingText {
        Text(trailingText)
          .font(.body)
          .foregroundStyle(palette.textSecondary)
      } else if let trailingIcon {
        Image(systemName: trailingIcon)
          .foregroundStyle(palette.textSecondary)
      }
    }
    .settingsCardCompactRowFrame(alignment: .leading)
    .opacity(isEnabled ? 1 : 0.45)
  }
}

/// Reine Anzeigezeile (Wert, Status) — gleiche Metrik wie Nav-/Aktionszeilen.
struct SettingsCardInfoRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  var subtitle: String? = nil
  var trailingIcon: String? = nil
  var trailingTint: Color? = nil

  var body: some View {
    let palette = model.appearancePalette
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      VStack(alignment: .leading, spacing: subtitle == nil ? 0 : AppTheme.Layout.tightSpacing) {
        Text(title)
          .font(.body.weight(.medium))
          .foregroundStyle(palette.textPrimary)
        if let subtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(palette.textSecondary)
            .lineLimit(2)
        }
      }
      Spacer(minLength: 0)
      if let trailingIcon {
        Image(systemName: trailingIcon)
          .foregroundStyle(trailingTint ?? palette.textSecondary)
      }
    }
    .settingsCardCompactRowFrame(alignment: .leading)
  }
}


private func startShelfSettingsIcon(category: String) -> String {
  ABSStartShelfLocalization.stripSystemImage(category: category)
}

// MARK: - Settings hub (Tab)

private enum SettingsHubSection: String, CaseIterable, Identifiable, Hashable {
  case appearance = "Appearance"
  case playback = "Playback"
  case downloads = "Downloads"
  case account = "Account"
  case stats = "Stats"
  case server = "Server"
  case debug = "Debug"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .appearance: String(localized: "Appearance")
    case .playback: String(localized: "Playback")
    case .downloads: String(localized: "Downloads")
    case .account: String(localized: "Account")
    case .stats: String(localized: "Stats")
    case .server: String(localized: "Server")
    case .debug: String(localized: "Debug")
    }
  }

  var icon: String {
    switch self {
    case .appearance: return "paintbrush.fill"
    case .playback: return "play.circle"
    case .downloads: return "arrow.down.circle"
    case .account: return "person.crop.circle"
    case .stats: return "chart.bar.fill"
    case .server: return "server.rack"
    case .debug: return "ladybug"
    }
  }

  static func stripOrder(isServerRoot: Bool) -> [SettingsHubSection] {
    // Stats zuerst in der Leiste und zugleich Startseite (`hubSection`-Default).
    // Downloads auch offline: gerade dann will man sehen und aufräumen, was auf dem Gerät liegt.
    var sections: [SettingsHubSection] = [.stats, .account, .appearance, .playback, .downloads]
    if isServerRoot { sections.append(.server) }
    sections.append(.debug)
    return sections
  }
}

private struct SettingsIconStrip<Section: Identifiable & Hashable>: View {
  @EnvironmentObject private var model: AppModel
  let sections: [Section]
  @Binding var selection: Section
  let icon: (Section) -> String
  let title: (Section) -> String

  var body: some View {
    AbstandBrowseStripIconMenu(
      items: sections.map { section in
        AbstandBrowseStripItem(
          id: String(describing: section.id),
          label: title(section),
          systemImage: icon(section)
        )
      },
      selectionID: String(describing: selection.id),
      onSelect: { id in
        if let match = sections.first(where: { String(describing: $0.id) == id }) {
          selection = match
        }
      }
    )
  }
}

struct SettingsHubRootView: View {
  @EnvironmentObject private var model: AppModel
  @State private var hubSection: SettingsHubSection = .stats
  @State private var coverCacheByteCount: Int64 = 0

  private var hubSectionIDs: [SettingsHubSection] {
    SettingsHubSection.stripOrder(
      isServerRoot: model.isServerRoot && !model.offlineHomeUIActive
    )
  }

  private var scrollBottomInset: CGFloat {
    AppTheme.Layout.scrollBottomInsetBase + model.nowPlayingAccessoryScrollBottomInset
  }

  var body: some View {
    let _ = model.appearanceThemeRevision
    let sections = hubSectionIDs
    AbstandFixedBrowseStripSectionsLayout(
      selection: hubSection,
      sectionIDs: sections,
      scrollBottomInset: scrollBottomInset,
      onRefresh: {
        guard !model.offlineHomeUIActive else { return }
        switch hubSection {
        case .account:
          await model.reloadSettingsTab(reloadCatalogs: false)
        case .stats:
          await model.loadListeningStats()
        default:
          break
        }
      }
    ) {
      SettingsIconStrip(
        sections: sections,
        selection: $hubSection,
        icon: \.icon,
        title: { $0.title }
      )
    } sectionBody: { section in
      settingsHubSectionBody(section)
    }
    .task(id: hubSection) {
      guard !model.offlineHomeUIActive else { return }
      switch hubSection {
      case .account, .downloads:
        await model.reloadSettingsTab(reloadCatalogs: false)
      case .stats:
        model.prepareListeningAchievementsForStatsTab()
        await model.loadListeningStats()
      default:
        break
      }
    }
    .onAppear {
      clampHubSectionIfNeeded()
      refreshCoverCacheByteCount()
    }
    .onChange(of: model.isServerRoot) { _, _ in
      clampHubSectionIfNeeded()
    }
    .onChange(of: model.offlineHomeUIActive) { _, offline in
      clampHubSectionIfNeeded()
      if !offline, !model.isLeavingOfflineMode {
        Task { await model.reloadSettingsTab(reloadCatalogs: false) }
      }
    }
    .onChange(of: model.coverImageCacheRevision) { _, _ in
      refreshCoverCacheByteCount()
    }
    .tint(model.appearanceAccentColor)
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
  }

  private func clampHubSectionIfNeeded() {
    let visible = hubSectionIDs
    if !visible.contains(hubSection), let first = visible.first {
      hubSection = first
    }
  }

  private func refreshCoverCacheByteCount() {
    coverCacheByteCount = model.coverImageCacheByteCount()
  }

  private var coverCacheSizeLabel: String {
    guard model.coverImageCacheAccountDirectory() != nil else {
      return String(localized: "Cover art is cached after you sign in.")
    }
    if coverCacheByteCount == 0 {
      return String(localized: "No cover cache in use.")
    }
    return ByteCountFormatter.string(fromByteCount: coverCacheByteCount, countStyle: .file)
  }

  /// Untertitel für „Manage downloads": Anzahl fertiger Downloads + ggf. aktive/wartende.
  private var manageDownloadsSubtitle: String? {
    let total = model.downloadedItemIds.count
    let active = model.downloads.activeItemId != nil ? 1 : 0
    let queued = model.downloads.queuedItemIds.count
    let paused = model.pausedDownloads.count
    var parts: [String] = []
    if total > 0 { parts.append(String(localized: "\(total) downloaded")) }
    let inFlight = active + queued
    if inFlight > 0 { parts.append(String(localized: "\(inFlight) in progress")) }
    if paused > 0 { parts.append(String(localized: "\(paused) paused")) }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  @ViewBuilder
  private func settingsHubSectionBody(_ section: SettingsHubSection) -> some View {
    LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
      switch section {
      case .appearance:
        SettingsAppearanceView()
      case .playback:
        SettingsPlaybackView()
      case .downloads:
        ServerAdminSection(title: String(localized: "Downloads")) {
          LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
            AbstandGroupedCard {
              SettingsCardToggleRow(
                icon: "arrow.down.circle",
                title: String(localized: "Auto download on Wi‑Fi"),
                isOn: $model.smartDownloadOnWiFi
              )
            }
            AbstandGroupedCard {
              SettingsCardPickerRow(
                icon: "text.line.first.and.arrowtriangle.forward",
                title: String(localized: "Download upcoming titles"),
                selection: Binding(
                  get: { "\(model.preloadUpcomingCount)" },
                  set: { model.preloadUpcomingCount = Int($0) ?? 0 }
                ),
                options: [("0", String(localized: "Off")), ("1", "1"), ("2", "2"), ("3", "3")]
              )
            }
            AbstandGroupedCard {
              SettingsCardToggleRow(
                icon: "checkmark.circle",
                title: String(localized: "Remove download when finished"),
                isOn: $model.smartDownloadRemoveWhenFinished
              )
            }
            NavigationLink {
              SettingsDownloadsManageView()
            } label: {
              AbstandGroupedCard {
                ServerAdminNavRow(
                  icon: "list.bullet.below.rectangle",
                  title: String(localized: "Manage downloads"),
                  subtitle: manageDownloadsSubtitle
                )
              }
            }
            .buttonStyle(.plain)
          }
        }
        ServerAdminSection(title: String(localized: "Cache")) {
          AbstandGroupedCard {
            Button {
              model.clearCoverImageCache()
              refreshCoverCacheByteCount()
            } label: {
              SettingsCardActionRow(
                icon: "photo.on.rectangle.angled",
                title: String(localized: "Clear cover cache"),
                subtitle: coverCacheSizeLabel,
                trailingIcon: "trash",
                isEnabled: model.coverImageCacheAccountDirectory() != nil
              )
            }
            .buttonStyle(.plain)
            .disabled(model.coverImageCacheAccountDirectory() == nil)
          }
        }
      case .account:
        SettingsAccountView()
      case .stats:
        SettingsStatsSectionView()
      case .server:
        serverSettingsMenuSections
      case .debug:
        DebugLogExportView()
      }
    }
  }

  @ViewBuilder
  private var serverSettingsMenuSections: some View {
    ServerAdminSection(title: String(localized: "Users")) {
      NavigationLink {
        ServerUsersListView()
      } label: {
        AbstandGroupedCard {
          ServerAdminNavRow(icon: "person.2.fill", title: String(localized: "Users"), subtitle: nil)
        }
      }
      .buttonStyle(.plain)
    }

    ServerAdminSection(title: String(localized: "Libraries")) {
      NavigationLink {
        ServerLibrariesListView()
      } label: {
        AbstandGroupedCard {
          ServerAdminNavRow(icon: "books.vertical.fill", title: String(localized: "Libraries"), subtitle: nil)
        }
      }
      .buttonStyle(.plain)
    }

    ServerAdminSection(title: String(localized: "Tools")) {
      NavigationLink {
        ServerM4BProgressView()
      } label: {
        AbstandGroupedCard {
          ServerAdminNavRow(
            icon: "hourglass",
            title: String(localized: "M4B Converter"),
            subtitle: {
              let activeCount = model.m4bEncodeJobs.filter(\.isActive).count
              guard activeCount > 0 else { return nil }
              return String(localized: "\(activeCount) running")
            }()
          )
        }
      }
      .buttonStyle(.plain)
    }
  }
}

// MARK: - Settings stats

/// Eine Stats-Übersicht in Settings: Level + Timeline, Top 10 und Sessions als Unterviews.
struct SettingsStatsSectionView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass

  private var isRegularWidth: Bool { horizontalSizeClass == .regular }

  private var categoryColumns: [GridItem] {
    let spacing = AppTheme.Layout.withinSectionSpacing
    if isRegularWidth {
      return [
        GridItem(.flexible(), spacing: spacing),
        GridItem(.flexible(), spacing: spacing),
      ]
    }
    return [GridItem(.flexible(), spacing: spacing)]
  }

  var body: some View {
    LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
      if let fetched = model.listeningStatsFetchedAt, model.listeningStats != nil,
        !model.isNetworkReachable
      {
        StatsOfflineCacheBanner(fetchedAt: fetched)
      }

      StatsLevelSectionView()
      StatsTimelineHubSectionView()

      if isRegularWidth {
        LazyVGrid(columns: categoryColumns, spacing: AppTheme.Layout.withinSectionSpacing) {
          ForEach(SettingsStatsCategory.allCases) { category in
            statsCategoryLink(category)
          }
        }
      } else {
        ForEach(SettingsStatsCategory.allCases) { category in
          ServerAdminSection(title: category.title) {
            statsCategoryLink(category)
          }
        }
      }
    }
  }

  private func statsCategoryLink(_ category: SettingsStatsCategory) -> some View {
    NavigationLink {
      category.detailView
        .navigationTitle(category.title)
        .toolbarTitleDisplayMode(.inline)
    } label: {
      AbstandGroupedCard {
        ServerAdminNavRow(
          icon: category.icon,
          title: category.title,
          subtitle: category.subtitle
        )
      }
    }
    .buttonStyle(.plain)
  }
}

/// Legacy-Alias — gleiche Übersicht wie Settings-Stats.
typealias HomeListeningStatsSectionView = SettingsStatsSectionView

// MARK: - Account

/// Bibliotheks-Karte einer Buch-Art (Audiobooks bzw. eBooks) — beide Sektionen identisch aufgebaut:
/// Primary-Picker (inkl. „None“), darunter je Buch-Bibliothek ein Schalter für den Tab-Picker.
private struct SettingsBookLibraryKindCard: View {
  @EnvironmentObject private var model: AppModel
  let primaryTitle: String
  let primaryIcon: String
  let libraryIcon: String
  let selection: Binding<String>
  let isNone: Bool
  let isActive: (String) -> Bool
  let setActive: (String, Bool) -> Void

  var body: some View {
    AbstandGroupedCard {
      if model.sortedBookLibraries.isEmpty {
        AbstandCardEmptyState(title: String(localized: "No book libraries on this server."))
      } else {
        SettingsCardPickerRow(
          icon: primaryIcon,
          title: primaryTitle,
          selection: selection,
          options: [(id: AppModel.libraryPickerNoneTag, label: String(localized: "None"))]
            + model.sortedBookLibraries.map { (id: $0.id, label: $0.name) }
        )
        if !isNone {
          SettingsCardDivider()
          ForEach(Array(model.sortedBookLibraries.enumerated()), id: \.element.id) { index, lib in
            if index > 0 { SettingsCardDivider() }
            SettingsCardToggleRow(
              icon: libraryIcon,
              title: lib.name,
              isOn: Binding(
                get: { isActive(lib.id) },
                set: { setActive(lib.id, $0) }
              )
            )
          }
        }
      }
    }
  }
}

struct SettingsAccountView: View {
  @EnvironmentObject private var model: AppModel
  @State private var showAddAccount = false
  @State private var showReauth = false
  @State private var accountPendingLogout: ABSStoredAccount?

  private var booksLibraryPickerSelection: Binding<String> {
    Binding(
      get: {
        if model.booksLibraryPreferenceIsNone { return AppModel.libraryPickerNoneTag }
        return model.selectedBooksLibrary?.id ?? AppModel.libraryPickerNoneTag
      },
      set: { newId in
        if newId == AppModel.libraryPickerNoneTag {
          model.clearBooksLibrarySelection()
        } else if let lib = model.sortedBookLibraries.first(where: { $0.id == newId }) {
          model.selectBooksLibrary(lib)
          Task { await model.reloadLibrary(reset: true) }
        }
      })
  }

  private var ebooksLibraryPickerSelection: Binding<String> {
    Binding(
      get: {
        if model.ebooksLibraryPreferenceIsNone { return AppModel.libraryPickerNoneTag }
        return model.selectedEbooksLibrary?.id ?? AppModel.libraryPickerNoneTag
      },
      set: { newId in
        if newId == AppModel.libraryPickerNoneTag {
          model.clearEbooksLibrarySelection()
        } else if let lib = model.sortedBookLibraries.first(where: { $0.id == newId }) {
          model.selectEbooksLibrary(lib)
        }
      })
  }

  private var podcastsLibraryPickerSelection: Binding<String> {
    Binding(
      get: {
        if model.podcastsLibraryPreferenceIsNone { return AppModel.libraryPickerNoneTag }
        return model.selectedPodcastLibrary?.id ?? AppModel.libraryPickerNoneTag
      },
      set: { newId in
        if newId == AppModel.libraryPickerNoneTag {
          model.clearPodcastLibrarySelection()
        } else if let lib = model.sortedPodcastLibraries.first(where: { $0.id == newId }) {
          model.selectPodcastLibrary(lib)
          Task { await model.reloadPodcastLibrary(reset: true) }
        }
      })
  }

  var body: some View {
    ServerAdminSection(title: String(localized: "Accounts")) {
      LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(model.storedAccounts.enumerated()), id: \.element.id) { index, account in
              if index > 0 { SettingsCardDivider() }
              Button {
                guard !model.isActiveStoredAccount(account) else { return }
                Task { await model.switchToAccount(account.accountKey) }
              } label: {
                SettingsCardInfoRow(
                  icon: model.isActiveStoredAccount(account)
                    ? "person.crop.circle.fill" : "person.crop.circle",
                  title: account.displayUsername,
                  subtitle: model.isActiveStoredAccount(account) && model.isSessionExpired
                    ? String(localized: "Session expired") : account.displayServerHost,
                  trailingIcon: model.isActiveStoredAccount(account) ? "checkmark.circle.fill" : nil,
                  trailingTint: model.appearanceAccentColor
                )
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .disabled(model.isSwitchingAccount)
              .contextMenu {
                // Aktiver Account: Abmelden nur über die „Log out“-Zeile weiter unten.
                if !model.isActiveStoredAccount(account) {
                  Button("Log out", role: .destructive) {
                    accountPendingLogout = account
                  }
                }
              }
            }
            if !model.storedAccounts.isEmpty { SettingsCardDivider() }
            Button {
              showAddAccount = true
            } label: {
              SettingsCardActionRow(icon: "plus.circle.fill", title: String(localized: "Add account"))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.isSwitchingAccount)
          }
        }
      }
    }
    .sheet(isPresented: $showAddAccount) {
      NavigationStack {
        LoginView(addAccountMode: true)
          .environmentObject(model)
          .toolbarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button("Cancel") { showAddAccount = false }
            }
          }
      }
      .presentationDetents([.large])
    }

    // Audiobooks und eBooks gleichwertig: je eigene Sektion mit Primary (inkl. „None“ → Tab aus)
    // und eigenen Zusatzbibliotheken für den Bibliotheks-Picker des jeweiligen Tabs.
    ServerAdminSection(title: String(localized: "Audiobooks")) {
      SettingsBookLibraryKindCard(
        primaryTitle: String(localized: "Primary audiobook library"),
        primaryIcon: "books.vertical.fill",
        libraryIcon: "books.vertical",
        selection: booksLibraryPickerSelection,
        isNone: model.booksLibraryPreferenceIsNone,
        isActive: { model.isBooksLibraryActive($0) },
        setActive: { model.setBooksLibraryActive($0, enabled: $1) }
      )
    }

    ServerAdminSection(title: String(localized: "eBooks")) {
      SettingsBookLibraryKindCard(
        primaryTitle: String(localized: "Primary eBook library"),
        primaryIcon: "book.closed.fill",
        libraryIcon: "book.closed",
        selection: ebooksLibraryPickerSelection,
        isNone: model.ebooksLibraryPreferenceIsNone,
        isActive: { model.isEbooksLibraryActive($0) },
        setActive: { model.setEbooksLibraryActive($0, enabled: $1) }
      )
    }

    ServerAdminSection(title: String(localized: "Account")) {
      LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        HStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          SettingsMetricCard(
            icon: "person.fill",
            title: String(localized: "Username"),
            value: model.sessionUsername
          )
          SettingsMetricCard(
            icon: "person.badge.key.fill",
            title: String(localized: "Account Type"),
            value: model.sessionAccountTypeLabel
          )
        }

        AbstandGroupedCard {
          if model.sortedPodcastLibraries.isEmpty {
            AbstandCardEmptyState(title: String(localized: "No podcast libraries on this server."))
          } else {
            SettingsCardPickerRow(
              icon: "mic.fill",
              title: String(localized: "Primary podcasts library"),
              selection: podcastsLibraryPickerSelection,
              options: [(id: AppModel.libraryPickerNoneTag, label: String(localized: "None"))]
                + model.sortedPodcastLibraries.map { (id: $0.id, label: $0.name) }
            )
            if !model.podcastsLibraryPreferenceIsNone {
              SettingsCardDivider()
              ForEach(Array(model.sortedPodcastLibraries.enumerated()), id: \.element.id) { index, lib in
                if index > 0 { SettingsCardDivider() }
                SettingsCardToggleRow(
                  icon: "mic",
                  title: lib.name,
                  isOn: Binding(
                    get: { model.isPodcastLibraryActive(lib.id) },
                    set: { model.setPodcastLibraryActive(lib.id, enabled: $0) }
                  )
                )
              }
            }
          }
        }

        NavigationLink {
          SettingsSecondAddressView()
        } label: {
          AbstandGroupedCard {
            ServerAdminNavRow(
              icon: "house",
              title: String(localized: "Second address"),
              subtitle: model.secondServerAddress.isEmpty
                ? String(localized: "Used automatically when the main address can't be reached.")
                : model.secondServerAddress
            )
          }
        }
        .buttonStyle(.plain)

        if !model.isSessionGuest {
          NavigationLink {
            SettingsChangePasswordView()
          } label: {
            AbstandGroupedCard {
              ServerAdminNavRow(
                icon: "lock.rotation",
                title: String(localized: "Change password"),
                subtitle: model.mayUseServerNetwork
                  ? nil
                  : String(localized: "Requires a server connection")
              )
            }
          }
          .buttonStyle(.plain)
          .disabled(!model.mayUseServerNetwork)
          .opacity(model.mayUseServerNetwork ? 1 : 0.45)
        }

        AbstandGroupedCard {
          Button {
            showReauth = true
          } label: {
            SettingsCardActionRow(
              icon: "arrow.clockwise.circle",
              title: String(localized: "Sign in again"),
              subtitle: model.isSessionExpired ? String(localized: "Your session has expired") : nil
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(!model.mayUseServerNetwork)
          .opacity(model.mayUseServerNetwork ? 1 : 0.45)
          .sheet(isPresented: $showReauth) {
            SessionReauthSheet()
              .environmentObject(model)
          }
          SettingsCardDivider()
          Button {
            model.logout()
          } label: {
            SettingsCardActionRow(
              icon: "rectangle.portrait.and.arrow.right",
              title: String(localized: "Log out"),
              tint: AppTheme.danger
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
    }

    ServerAdminSection(title: String(localized: "Support")) {
      NavigationLink {
        SettingsTipView()
      } label: {
        AbstandGroupedCard {
          ServerAdminNavRow(icon: "heart", title: String(localized: "Tip"), subtitle: nil)
        }
      }
      .buttonStyle(.plain)
    }
    .alert("Log out?", isPresented: Binding(
      get: { accountPendingLogout != nil },
      set: { if !$0 { accountPendingLogout = nil } }
    )) {
      Button("Log out", role: .destructive) {
        if let account = accountPendingLogout {
          model.removeStoredAccount(accountKey: account.accountKey)
        }
        accountPendingLogout = nil
      }
      Button("Cancel", role: .cancel) {
        accountPendingLogout = nil
      }
    } message: {
      if let account = accountPendingLogout {
        Text("Remove \(account.displayUsername) from @\(account.displayServerHost)?")
      }
    }
  }
}

// MARK: - Settings tip

/// Trinkgeld-Stufen als Karte — gemeinsam für die Settings-Seite und das Angebot beim Start.
struct TipOptionsCard: View {
  @EnvironmentObject private var model: AppModel
  @ObservedObject private var store = TipStore.shared
  @Environment(\.purchase) private var purchase
  @State private var purchasingTier: TipTier?
  @State private var showsThanks = false
  @State private var pendingMessage: String?
  var onThanked: () -> Void = {}

  var body: some View {
    AbstandGroupedCard {
      if !store.offers.isEmpty {
        ForEach(Array(store.offers.enumerated()), id: \.element.id) { index, offer in
          if index > 0 { SettingsCardDivider() }
          Button {
            Task { await buy(offer) }
          } label: {
            SettingsCardActionRow(
              icon: offer.tier.icon,
              title: offer.tier.title,
              trailingText: offer.product.displayPrice,
              isEnabled: purchasingTier == nil || purchasingTier == offer.tier,
              isBusy: purchasingTier == offer.tier
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(purchasingTier != nil)
        }
      } else if store.isLoading {
        AbstandLoadingSpinner(controlSize: .regular, verticalPadding: AppTheme.Layout.rowVerticalPadding)
      } else {
        AbstandCardEmptyState(
          title: String(localized: "Tips are unavailable right now."),
          message: String(localized: "Check your connection and try again.")
        )
        Button("Retry") {
          Task { await store.loadOffersIfNeeded() }
        }
        .buttonStyle(AbstandProminentButtonStyle())
        .padding(.bottom, AppTheme.Layout.rowVerticalPadding)
      }
    }
    .task { await store.loadOffersIfNeeded() }
    .alert("Thank you!", isPresented: $showsThanks) {
      Button("OK") { onThanked() }
    } message: {
      Text("Your tip keeps abstand going.")
    }
    .alert("Tip", isPresented: Binding(
      get: { pendingMessage != nil },
      set: { if !$0 { pendingMessage = nil } }
    )) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(pendingMessage ?? "")
    }
  }

  private func buy(_ offer: TipOffer) async {
    purchasingTier = offer.tier
    defer { purchasingTier = nil }
    do {
      switch try await store.complete(try await purchase(offer.product)) {
      case .completed:
        showsThanks = true
      case .pending:
        pendingMessage = String(localized: "Your tip is waiting for approval.")
      case .cancelled:
        break
      }
    } catch {
      pendingMessage = String(localized: "The purchase could not be completed. \(error.localizedDescription)")
    }
  }
}

struct SettingsTipView: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        ServerAdminSection(title: String(localized: "Leave a tip")) {
          TipOptionsCard()
          Text("abstand is a hobby project. Tips are voluntary and don't unlock anything.")
            .font(.caption)
            .foregroundStyle(model.appearancePalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
    .navigationTitle("Tip")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
  }
}

struct SettingsChangePasswordView: View {
  @EnvironmentObject private var model: AppModel
  @State private var currentPassword = ""
  @State private var newPassword = ""
  @State private var confirmPassword = ""
  @State private var busy = false
  @State private var statusMessage: String?
  @State private var statusIsError = false

  var body: some View {
    ServerAdminScrollScreen {
      ServerAdminSection(title: String(localized: "Password")) {
        LazyVStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
          AbstandGroupedCard {
            VStack(alignment: .leading, spacing: 0) {
              // Reihenfolge für System-AutoFill: Current → Username → New → Confirm.
              SettingsCardSecureFieldRow(
                icon: "lock.fill",
                title: String(localized: "Current password"),
                text: $currentPassword,
                textContentType: .password
              )
              if !model.sessionUsername.isEmpty {
                SettingsCardDivider()
                SettingsCardUsernameAutofillRow(username: model.sessionUsername)
              }
              SettingsCardDivider()
              SettingsCardSecureFieldRow(
                icon: "lock.open.fill",
                title: String(localized: "New password"),
                text: $newPassword,
                placeholder: model.isServerRoot ? String(localized: "Optional") : String(localized: "Required"),
                textContentType: .newPassword
              )
              SettingsCardDivider()
              SettingsCardSecureFieldRow(
                icon: "lock.fill",
                title: String(localized: "Confirm password"),
                text: $confirmPassword,
                placeholder: model.isServerRoot ? String(localized: "Optional") : String(localized: "Required"),
                textContentType: .newPassword
              )
            }
          }

          Button {
            Task { await submit() }
          } label: {
            HStack(spacing: AppTheme.Layout.inlineSpacing) {
              if busy {
                ProgressView()
                  .controlSize(.small)
                  .tint(model.appearancePalette.background)
              }
              Text("Save password")
            }
          }
          .buttonStyle(AbstandPrimaryButtonStyle())
          .disabled(!submitEnabled)

          if let statusMessage {
            Text(statusMessage)
              .font(.footnote)
              .foregroundStyle(statusIsError ? AppTheme.danger : AppTheme.success)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
    .navigationTitle("Change password")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
  }

  private var submitEnabled: Bool {
    guard !busy, model.mayUseServerNetwork else { return false }
    // Root darf ein leeres Passwort haben (alt wie neu) — ganz ohne Eingabe gibt es nichts zu speichern.
    if model.isServerRoot { return !(currentPassword + newPassword + confirmPassword).isEmpty }
    return !currentPassword.isEmpty && !newPassword.isEmpty && !confirmPassword.isEmpty
  }

  private func submit() async {
    statusMessage = nil
    busy = true
    defer { busy = false }
    if let err = await model.changeAccountPassword(
      current: currentPassword,
      new: newPassword,
      confirm: confirmPassword
    ) {
      statusIsError = true
      statusMessage = err
      return
    }
    statusIsError = false
    statusMessage = String(localized: "Password updated.")
    currentPassword = ""
    newPassword = ""
    confirmPassword = ""
  }
}

// MARK: - Playback

struct SettingsPlaybackView: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    SettingsPlaybackContent(player: model.player, prefetcher: model.transcriptPrefetcher)
      .environmentObject(model)
      .tint(model.appearanceAccentColor)
  }
}

private struct SettingsPlaybackContent: View {
  @ObservedObject var player: PlaybackController
  /// Eigenes `ObservableObject` — ohne Beobachtung bliebe der Vorproduktions-Status stehen.
  @ObservedObject var prefetcher: PlayerTranscriptPrefetcher
  @EnvironmentObject private var model: AppModel

  var body: some View {
    ServerAdminSection(title: String(localized: "Playback")) {
      LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        AbstandGroupedCard {
          SettingsSkipSecondsPickerRow(
            title: String(localized: "Skip back"),
            backward: true,
            seconds: $player.skipBackwardSeconds
          )
        }
        AbstandGroupedCard {
          SettingsSkipSecondsPickerRow(
            title: String(localized: "Skip forward"),
            backward: false,
            seconds: $player.skipForwardSeconds
          )
        }
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "gobackward",
            title: String(localized: "Rewind after pause"),
            subtitle: String(localized: "Goes back a few seconds, more after a longer break."),
            isOn: $player.rewindAfterPause
          )
        }
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "waveform",
            title: String(localized: "Even out volume"),
            subtitle: String(localized: "Raises quiet passages and limits loud ones."),
            isOn: $player.evenOutVolume
          )
        }
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "play.circle",
            title: String(localized: "Open player when start playing"),
            isOn: $model.openPlayerWhenStartPlaying
          )
        }
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "books.vertical",
            title: String(localized: "Continue with next in series"),
            isOn: $model.continueWithNextInSeries
          )
        }
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "antenna.radiowaves.left.and.right",
            title: String(localized: "Continue with next episode"),
            isOn: $model.continueWithNextEpisode
          )
        }
        AbstandGroupedCard {
          SettingsCastToggleRow(cast: player.cast)
        }
      }
    }
    SettingsSleepTimerSection(automation: model.sleepAutomation)
    ServerAdminSection(title: String(localized: "Teleprompter")) {
      LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        AbstandGroupedCard {
          SettingsCardPickerRow(
            icon: "translate",
            title: String(localized: "Translation language"),
            selection: $model.translationTargetLanguageCode,
            options: TranslationTargetLanguage.pickerOptions()
          )
        }
        AbstandGroupedCard {
          // `subtitle` der vereinheitlichten Zeile statt eigenem Text-Block darunter.
          SettingsCardToggleRow(
            icon: "text.bubble",
            title: String(localized: "Prepare transcripts in background"),
            subtitle: teleprompterPrefetchSubtitle,
            isOn: $model.readAlongPrefetchEnabled
          )
        }
        if model.readAlongPrefetchEnabled, model.canUploadToLibrary {
          AbstandGroupedCard {
            SettingsCardToggleRow(
              icon: "captions.bubble",
              title: String(localized: "Save transcripts on the server"),
              subtitle: String(
                localized: "Puts a subtitle file next to the audiobook, so your other devices don't have to prepare it again."),
              isOn: $model.shareTranscriptsEnabled
            )
          }
        }
      }
    }
  }

  /// Status der Transkript-Vorproduktion (Vordergrund + nachts am Strom) — nur bei eingeschaltetem
  /// Schalter; ausgeschaltet gibt es keinen Erklärtext.
  private var teleprompterPrefetchSubtitle: String? {
    guard model.readAlongPrefetchEnabled else { return nil }
    if let reason = prefetcher.pausedReason { return reason }
    if prefetcher.isRunning {
      let total = prefetcher.totalTracks
      let done = prefetcher.preparedTracks
      let progress = String(
        format: String(localized: "%d of %d tracks", comment: "Teleprompter prefetch state"), done, total)
      if let title = prefetcher.currentJobTitle {
        return String(localized: "Preparing \(title) · \(progress)")
      }
      return String(localized: "Preparing… \(progress)")
    }
    return String(
      localized: "Downloaded titles are up to date. More is prepared overnight while charging.",
      comment: "Teleprompter prefetch state")
  }
}

// MARK: - Appearance

struct SettingsAppearanceView: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    let _ = model.appearanceThemeRevision
    LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
      ServerAdminSection(title: String(localized: "Theme")) {
        LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          AbstandGroupedCard {
            SettingsCardAppearanceModeRow(selection: $model.appearanceMode)
          }
          AbstandGroupedCard {
            SettingsCardColorPickerRow(
              icon: "paintpalette.fill",
              title: String(localized: "Accent color")
            )
          }
          AbstandGroupedCard {
            Button {
              model.resetAppearanceAccentToDefault()
            } label: {
              SettingsCardActionRow(
                icon: "arrow.counterclockwise",
                title: String(localized: "Reset to default"),
                isEnabled: !model.appearanceAccentMatchesDefault
              )
            }
            .buttonStyle(.plain)
            .disabled(model.appearanceAccentMatchesDefault)
          }
        }
      }
      ServerAdminSection(title: String(localized: "Views")) {
        LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          AbstandGroupedCard {
            SettingsCardPickerRow(
              icon: "books.vertical.fill",
              title: String(localized: "Book cards"),
              selection: Binding(
                get: { model.libraryBookCardStyle.rawValue },
                set: { raw in
                  if let style = LibraryBookCardStyle(rawValue: raw) {
                    model.libraryBookCardStyle = style
                  }
                }
              ),
              options: LibraryBookCardStyle.allCases.map { (id: $0.rawValue, label: $0.label) }
            )
          }
          AbstandGroupedCard {
            SettingsCardPickerRow(
              icon: "mic.fill",
              title: String(localized: "Podcast episode cards"),
              selection: Binding(
                get: { model.libraryPodcastCardStyle.rawValue },
                set: { raw in
                  if let style = LibraryPodcastCardStyle(rawValue: raw) {
                    model.libraryPodcastCardStyle = style
                  }
                }
              ),
              options: LibraryPodcastCardStyle.allCases.map { (id: $0.rawValue, label: $0.label) }
            )
          }
          NavigationLink {
            SettingsAppearanceHomeView()
          } label: {
            AbstandGroupedCard {
              ServerAdminNavRow(
                icon: "house.fill",
                title: String(localized: "Home"),
                subtitle: String(localized: "Show or hide shelves under Dashboard")
              )
            }
          }
          .buttonStyle(.plain)
        }
      }
    }
    .tint(model.appearanceAccentColor)
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
  }
}

struct SettingsAppearanceHomeView: View {
  @EnvironmentObject private var model: AppModel
  @State private var draggingCategory: String?

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        ServerAdminSection(title: String(localized: "Home")) {
          // Kein nested List — Skill: LazyVStack im Parent-ScrollView, sonst wird die letzte Card abgeschnitten.
          LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
            ForEach(model.startSettingsCategoryList, id: \.category) { row in
              SettingsHomeShelfCard(
                category: row.category,
                title: row.label,
                isContinueListening: row.category == "recentlyListened",
                draggingCategory: $draggingCategory
              )
            }
          }
        }
      }
    }
    .navigationTitle("Home")
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .onAppear {
      model.refreshStartSettingsCategoryListLabels()
    }
  }
}

/// Einzelne Home-Regal-Card inkl. Drag-Handle in der Card (nicht List-EditMode außen).
private struct SettingsHomeShelfCard: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent

  let category: String
  let title: String
  let isContinueListening: Bool
  @Binding var draggingCategory: String?

  private var isOn: Binding<Bool> {
    Binding(
      get: { model.isStartCategoryEnabled(category) },
      set: { model.setStartCategoryEnabled(category, enabled: $0) }
    )
  }

  var body: some View {
    AbstandGroupedCard {
      HStack(spacing: AppTheme.Layout.rowSpacing) {
        SettingsCardIcon(systemName: startShelfSettingsIcon(category: category))
        Toggle(isOn: isOn) {
          Text(title)
            .font(.body)
            .foregroundStyle(model.appearancePalette.textPrimary)
        }
        .tint(themeAccent)

        if !isContinueListening {
          Image(systemName: "line.3.horizontal")
            .font(.body.weight(.semibold))
            .foregroundStyle(model.appearancePalette.textSecondary)
            .frame(minWidth: AppTheme.Layout.minTapTarget, minHeight: AppTheme.Layout.minTapTarget)
            .contentShape(Rectangle())
            .accessibilityLabel("Reorder")
            .accessibilityHint("Drag to change home shelf order")
            // Handle in der Card: Drag startet nur hier, Toggle bleibt bedienbar.
            .onDrag {
              draggingCategory = category
              return NSItemProvider(object: category as NSString)
            }
        }
      }
      .settingsCardRowFrame()
    }
    .opacity(draggingCategory == category ? 0.72 : 1)
    .onDrop(
      of: [.plainText],
      delegate: SettingsHomeShelfReorderDropDelegate(
        targetCategory: category,
        model: model,
        draggingCategory: $draggingCategory
      )
    )
  }
}

private struct SettingsHomeShelfReorderDropDelegate: DropDelegate {
  let targetCategory: String
  let model: AppModel
  @Binding var draggingCategory: String?

  func dropEntered(info: DropInfo) {
    guard let from = draggingCategory,
      from != targetCategory,
      from != "recentlyListened",
      targetCategory != "recentlyListened"
    else { return }
    model.moveStartSettingsCategory(dragging: from, onto: targetCategory)
  }

  func dropUpdated(info: DropInfo) -> DropProposal? {
    DropProposal(operation: .move)
  }

  func performDrop(info: DropInfo) -> Bool {
    draggingCategory = nil
    return true
  }

  func dropEnded(info: DropInfo) {
    draggingCategory = nil
  }
}

// MARK: - Users

struct ServerUsersListView: View {
  @EnvironmentObject private var model: AppModel
  @State private var users: [ABSAdminUserSummary] = []
  @State private var onlineIds: Set<String> = []
  @State private var loading = false
  @State private var loadError: String?

  var body: some View {
    Group {
      if loading && users.isEmpty {
        AbstandLoadingSpinner()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let loadError, users.isEmpty {
        ContentUnavailableView(
          "Could not load users",
          systemImage: "person.2.slash",
          description: Text(loadError)
        )
      } else {
        ServerAdminScrollScreen {
          LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
            ServerAdminSection(title: String(localized: "Users")) {
              LazyVStack(spacing: AppTheme.Layout.stackSpacing) {
                ForEach(users) { user in
                  NavigationLink {
                    ServerUserDetailView(userId: user.id, username: user.username)
                  } label: {
                    AbstandGroupedCard {
                      ServerUserListRow(user: user, isOnline: onlineIds.contains(user.id))
                    }
                  }
                  .buttonStyle(.plain)
                }
              }
            }
          }
        }
      }
    }
    .background(model.appearancePalette.background.ignoresSafeArea())
    .navigationTitle("Users")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .refreshable { await reload() }
    .task { await reload() }
  }

  private func reload() async {
    loading = true
    defer { loading = false }
    do {
      async let userRows = model.fetchServerUsers()
      async let online = model.fetchServerOnlineUserIds()
      users = try await userRows
      onlineIds = try await online
      loadError = nil
    } catch {
      loadError = error.localizedDescription
    }
  }
}

private struct ServerUserListRow: View {
  @EnvironmentObject private var model: AppModel
  let user: ABSAdminUserSummary
  let isOnline: Bool

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      Circle()
        .fill(isOnline ? AppTheme.success : model.appearancePalette.textSecondary.opacity(0.35))
        .frame(width: ServerAdminLayoutMetrics.userStatusDotSize, height: ServerAdminLayoutMetrics.userStatusDotSize)
      Text(user.username)
        .font(.body.weight(.medium))
        .foregroundStyle(model.appearancePalette.textPrimary)
      if user.isRoot {
        Text("root")
          .font(.caption2.weight(.semibold))
          .padding(.horizontal, AppTheme.Layout.compactSpacing)
          .padding(.vertical, AppTheme.Layout.hairlineSpacing)
          .background(model.appearanceAccentColor.opacity(0.2))
          .foregroundStyle(model.appearanceAccentColor)
          .clipShape(Capsule())
      } else if let type = user.typeLabel {
        Text(type)
          .font(.caption2)
          .foregroundStyle(model.appearancePalette.textSecondary)
      }
      Spacer(minLength: 0)
      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(model.appearancePalette.textSecondary)
    }
    .settingsCardCompactRowFrame(alignment: .leading)
  }
}

// MARK: - User detail

struct ServerUserDetailView: View {
  @EnvironmentObject private var model: AppModel
  let userId: String
  let username: String

  @State private var detail: ABSAdminUserDetail?
  @State private var loading = false
  @State private var loadError: String?
  @State private var showSessions = false

  private var progressRows: [ABSAdminMediaProgressRow] {
    detail?.mediaProgressSorted ?? []
  }

  private var inProgressCount: Int {
    progressRows.filter { $0.isInProgress }.count
  }

  private var finishedCount: Int {
    progressRows.filter(\.isFinished).count
  }

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        if loading && detail == nil {
          AbstandLoadingSpinner()
        } else if let loadError, detail == nil {
          AbstandInlineNotice(text: loadError, isError: true)
            .padding(.vertical, AppTheme.Layout.emptyStateVerticalPadding)
        } else if let detail {
          headerBlock(detail)
          summaryStrip
          recentSessionsButton
          libraryProgressSection
        }
      }
    }
    .navigationTitle(username)
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .navigationDestination(isPresented: $showSessions) {
      ServerUserListeningSessionsView(userId: userId, username: username)
    }
    .refreshable { await reload() }
    .task { await reload() }
  }

  private func headerBlock(_ detail: ABSAdminUserDetail) -> some View {
    HStack(spacing: AppTheme.Layout.inlineSpacing) {
      Text(detail.lastSeenCaption)
        .font(.subheadline)
        .foregroundStyle(model.appearancePalette.textSecondary)
      if let type = detail.typeLabel {
        Text(type)
          .font(.caption.weight(.semibold))
          .padding(.horizontal, AppTheme.Layout.inlineSpacing)
          .padding(.vertical, AppTheme.Layout.tightSpacing)
          .background(model.appearancePalette.card)
          .foregroundStyle(model.appearancePalette.textSecondary)
          .clipShape(Capsule())
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var summaryStrip: some View {
    LazyVGrid(
      columns: [
        GridItem(.flexible(), spacing: AppTheme.Layout.withinSectionSpacing),
        GridItem(.flexible(), spacing: AppTheme.Layout.withinSectionSpacing),
        GridItem(.flexible(), spacing: AppTheme.Layout.withinSectionSpacing),
      ],
      spacing: AppTheme.Layout.withinSectionSpacing
    ) {
      ServerAdminMetricTile(
        value: "\(inProgressCount)",
        label: String(localized: "In Progress"),
        valueColor: model.appearanceAccentColor
      )
      ServerAdminMetricTile(
        value: "\(finishedCount)",
        label: String(localized: "Finished"),
        valueColor: AppTheme.success
      )
      ServerAdminMetricTile(
        value: "\(progressRows.count)",
        label: String(localized: "Total"),
        valueColor: model.appearancePalette.textPrimary
      )
    }
  }

  private var recentSessionsButton: some View {
    Button {
      showSessions = true
    } label: {
      AbstandGroupedCard {
        HStack {
          Image(systemName: "clock.arrow.circlepath")
            .foregroundStyle(model.appearanceAccentColor)
          Text("Recent sessions")
            .fontWeight(.medium)
            .foregroundStyle(model.appearancePalette.textPrimary)
          Spacer()
          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
      }
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder
  private var libraryProgressSection: some View {
    if !progressRows.isEmpty {
      ServerAdminSection(title: String(localized: "Library Progress")) {
        ForEach(progressRows) { row in
          BookRowCard(
            book: row.asBookStub(),
            model: model,
            progressOverride: row.asUserMediaProgress(),
            authorLineOverride: row.resolvedAuthorForCard,
            showsPlaybackControls: false,
            showsDownloadStatus: false
          )
        }
      }
    }
  }

  private func reload() async {
    loading = true
    defer { loading = false }
    do {
      detail = try await model.fetchServerUserDetail(userId: userId)
      loadError = nil
    } catch {
      loadError = error.localizedDescription
    }
  }
}

struct ServerUserListeningSessionsView: View {
  @EnvironmentObject private var model: AppModel
  let userId: String
  let username: String

  @State private var sessions: [ABSListeningSession] = []
  @State private var loading = false
  @State private var loadError: String?

  var body: some View {
    Group {
      if loading && sessions.isEmpty {
        AbstandLoadingSpinner()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let loadError, sessions.isEmpty {
        ContentUnavailableView(
          "No sessions",
          systemImage: "clock",
          description: Text(loadError)
        )
      } else if sessions.isEmpty {
        ContentUnavailableView("No sessions", systemImage: "clock")
      } else {
        ServerAdminScrollScreen {
          LazyVStack(spacing: AppTheme.Layout.stackSpacing) {
            ForEach(sessions) { session in
              AbstandGroupedCard {
                VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
                  Text(session.libraryItemId.isEmpty ? session.id : session.libraryItemId)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(model.appearancePalette.textPrimary)
                  Text(
                    "\(formatPlaybackTime(session.startTime)) → \(formatPlaybackTime(session.currentTime))"
                  )
                  .font(.caption)
                  .foregroundStyle(model.appearancePalette.textSecondary)
                }
              }
            }
          }
        }
      }
    }
    .background(model.appearancePalette.background.ignoresSafeArea())
    .navigationTitle("Recent sessions")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .task { await reload() }
  }

  private func reload() async {
    loading = true
    defer { loading = false }
    do {
      let payload = try await model.fetchServerUserListeningSessions(userId: userId)
      sessions = payload.sessions
      loadError = nil
    } catch {
      loadError = error.localizedDescription
    }
  }
}

// MARK: - Libraries

struct ServerLibrariesListView: View {
  @EnvironmentObject private var model: AppModel
  @State private var scanningId: String?
  @State private var scanMessage: String?

  private var sortedLibraries: [ABSLibrary] {
    model.libraries.sorted { $0.displayOrderOrZero < $1.displayOrderOrZero }
  }

  var body: some View {
    Group {
      if sortedLibraries.isEmpty {
        ContentUnavailableView(
          "No libraries",
          systemImage: "books.vertical",
          description: Text("No libraries on this server.")
        )
      } else {
        ServerAdminScrollScreen {
          LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
            if let scanMessage {
              Text(scanMessage)
                .font(.caption)
                .foregroundStyle(model.appearancePalette.textSecondary)
            }
            ServerAdminSection(title: String(localized: "Libraries")) {
              LazyVStack(spacing: AppTheme.Layout.stackSpacing) {
                ForEach(sortedLibraries) { lib in
                  NavigationLink {
                    ServerLibraryDetailView(library: lib)
                  } label: {
                    AbstandGroupedCard {
                      ServerLibraryListRow(
                        library: lib,
                        isScanning: scanningId == lib.id
                      )
                    }
                  }
                  .buttonStyle(.plain)
                  .contextMenu {
                    Button {
                      Task { await scanLibrary(lib) }
                    } label: {
                      Label("Scan", systemImage: "arrow.clockwise")
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    .background(model.appearancePalette.background.ignoresSafeArea())
    .navigationTitle("Libraries")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .refreshable {
      await model.reloadSettingsTab()
    }
    .task {
      if model.libraries.isEmpty {
        await model.reloadSettingsTab()
      }
    }
  }

  private func scanLibrary(_ lib: ABSLibrary) async {
    scanningId = lib.id
    defer { scanningId = nil }
    do {
      try await model.scanServerLibrary(libraryId: lib.id)
      scanMessage = String(localized: "Scan started for \(lib.name).")
    } catch {
      scanMessage = error.localizedDescription
    }
  }
}

private struct ServerLibraryListRow: View {
  @EnvironmentObject private var model: AppModel
  let library: ABSLibrary
  let isScanning: Bool

  @State private var stats: ABSLibraryStatsResponse?
  @State private var statsFailed = false

  private var iconName: String {
    library.isPodcastLibrary ? "mic.fill" : "books.vertical.fill"
  }

  private var subtitle: String {
    if let stats {
      let itemsLabel = library.isPodcastLibrary ? String(localized: "Shows") : String(localized: "Items")
      let tracksLabel = library.isPodcastLibrary ? String(localized: "Audio files") : String(localized: "Audio tracks")
      let duration = formatPlaybackDurationShortHuman(stats.totalDuration)
      return "\(stats.totalItems) \(itemsLabel) · \(duration) · \(stats.numAudioTrack) \(tracksLabel)"
    }
    if statsFailed {
      return library.mediaType?.capitalized ?? String(localized: "Library")
    }
    return library.mediaType?.capitalized ?? String(localized: "Library")
  }

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      Image(systemName: iconName)
        .font(.body.weight(.semibold))
        .foregroundStyle(model.appearanceAccentColor)
        .frame(width: AppTheme.Layout.settingsIconColumnWidth, alignment: .center)
      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(library.name)
          .font(.body.weight(.medium))
          .foregroundStyle(model.appearancePalette.textPrimary)
        Text(subtitle)
          .font(.caption)
          .foregroundStyle(model.appearancePalette.textSecondary)
          .lineLimit(2)
          .minimumScaleFactor(0.85)
      }
      Spacer(minLength: 0)
      if isScanning || (stats == nil && !statsFailed) {
        ProgressView()
          .controlSize(.small)
      } else {
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(model.appearancePalette.textSecondary)
      }
    }
    .task(id: library.id) {
      guard stats == nil, !statsFailed else { return }
      do {
        stats = try await model.fetchServerLibraryStats(libraryId: library.id)
        statsFailed = false
      } catch {
        statsFailed = true
      }
    }
  }
}

struct ServerLibraryDetailView: View {
  @EnvironmentObject private var model: AppModel
  let library: ABSLibrary

  @State private var stats: ABSLibraryStatsResponse?
  @State private var detail: ABSLibraryDetailEnvelope?
  @State private var episodeDownloads: ABSLibraryEpisodeDownloadsPayload?
  @State private var loading = false
  @State private var loadError: String?
  @State private var scanMessage: String?

  private var isPodcast: Bool { library.isPodcastLibrary }

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        if let scanMessage {
          Text(scanMessage)
            .font(.caption)
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
        if loading && stats == nil && detail == nil {
          AbstandLoadingSpinner()
        } else if let loadError, stats == nil && detail == nil {
          AbstandInlineNotice(text: loadError, isError: true)
        } else {
          if let stats {
            ServerAdminSection(title: String(localized: "Overview")) {
              overviewGrid(stats)
            }
            topGenresSection(stats)
            topAuthorsSection(stats)
            longestItemsSection(stats)
            largestItemsSection(stats)
          }
          metaSection
          if isPodcast {
            episodeDownloadsSection
          }
        }
      }
    }
    .navigationTitle(library.name)
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Task { await scanLibrary() }
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .accessibilityLabel("Scan library")
      }
    }
    .task { await reload() }
    .refreshable { await reload() }
  }

  private func overviewGrid(_ stats: ABSLibraryStatsResponse) -> some View {
    let itemsLabel = isPodcast ? String(localized: "Shows") : String(localized: "Items")
    let tracksLabel = isPodcast ? String(localized: "Audio files") : String(localized: "Audio tracks")
    let items: [(String, String)] = [
      (itemsLabel, "\(stats.totalItems)"),
      (String(localized: "Authors"), "\(stats.totalAuthors)"),
      (String(localized: "Genres"), "\(stats.totalGenres)"),
      (String(localized: "Duration"), formatPlaybackDurationShortHuman(stats.totalDuration)),
      (String(localized: "Size"), ByteCountFormatter.string(fromByteCount: stats.totalSize, countStyle: .file)),
      (tracksLabel, "\(stats.numAudioTrack)"),
    ]
    return LazyVGrid(
      columns: [GridItem(.flexible(), spacing: AppTheme.Layout.withinSectionSpacing), GridItem(.flexible(), spacing: AppTheme.Layout.withinSectionSpacing)],
      spacing: AppTheme.Layout.withinSectionSpacing
    ) {
      ForEach(items, id: \.0) { row in
        ServerAdminMetricTile(value: row.1, label: row.0)
      }
    }
  }

  @ViewBuilder
  private func topGenresSection(_ stats: ABSLibraryStatsResponse) -> some View {
    let top = Array(stats.genresWithCount.sorted { $0.count > $1.count }.prefix(8))
    if !top.isEmpty {
      ServerAdminSection(title: String(localized: "Top Genres")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(top.enumerated()), id: \.element.genre) { index, row in
              if index > 0 { SettingsCardDivider() }
              HStack {
                Text(row.genre)
                  .font(.body)
                  .foregroundStyle(model.appearancePalette.textPrimary)
                Spacer(minLength: 0)
                Text("\(row.count)")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(model.appearancePalette.textSecondary)
              }
              .settingsCardCompactRowFrame(alignment: .leading)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func topAuthorsSection(_ stats: ABSLibraryStatsResponse) -> some View {
    let top = Array(stats.authorsWithCount.sorted { $0.count > $1.count }.prefix(8))
    if !top.isEmpty {
      ServerAdminSection(title: String(localized: "Top Authors")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(top.enumerated()), id: \.element.id) { index, row in
              if index > 0 { SettingsCardDivider() }
              HStack {
                Text(row.name)
                  .font(.body)
                  .foregroundStyle(model.appearancePalette.textPrimary)
                  .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(row.count)")
                  .font(.subheadline.weight(.semibold))
                  .foregroundStyle(model.appearancePalette.textSecondary)
              }
              .settingsCardCompactRowFrame(alignment: .leading)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func longestItemsSection(_ stats: ABSLibraryStatsResponse) -> some View {
    let top = Array(stats.longestItems.prefix(5))
    if !top.isEmpty {
      ServerAdminSection(title: String(localized: "Longest Items")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(top.enumerated()), id: \.element.id) { index, row in
              if index > 0 { SettingsCardDivider() }
              HStack {
                Text(row.title.isEmpty ? String(localized: "Untitled") : row.title)
                  .font(.body)
                  .foregroundStyle(model.appearancePalette.textPrimary)
                  .lineLimit(2)
                Spacer(minLength: AppTheme.Layout.inlineSpacing)
                Text(formatPlaybackDurationShortHuman(row.duration))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(model.appearancePalette.textSecondary)
              }
              .settingsCardCompactRowFrame(alignment: .leading)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func largestItemsSection(_ stats: ABSLibraryStatsResponse) -> some View {
    let top = Array(stats.largestItems.prefix(5))
    if !top.isEmpty {
      ServerAdminSection(title: String(localized: "Largest Items")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(top.enumerated()), id: \.element.id) { index, row in
              if index > 0 { SettingsCardDivider() }
              HStack {
                Text(row.title.isEmpty ? String(localized: "Untitled") : row.title)
                  .font(.body)
                  .foregroundStyle(model.appearancePalette.textPrimary)
                  .lineLimit(2)
                Spacer(minLength: AppTheme.Layout.inlineSpacing)
                Text(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(model.appearancePalette.textSecondary)
              }
              .settingsCardCompactRowFrame(alignment: .leading)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private var metaSection: some View {
    let folders = detail?.library.folders ?? []
    let provider = detail?.library.provider?.trimmingCharacters(in: .whitespacesAndNewlines)
    let issues = detail?.issues
    let hasMeta = !folders.isEmpty || (provider?.isEmpty == false) || issues != nil
    if hasMeta {
      ServerAdminSection(title: String(localized: "Library Info")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            if let issues {
              metaRow(title: String(localized: "Issues"), value: "\(issues)")
            }
            if let provider, !provider.isEmpty {
              if issues != nil { SettingsCardDivider() }
              metaRow(title: String(localized: "Provider"), value: provider)
            }
            ForEach(Array(folders.enumerated()), id: \.element.id) { index, folder in
              if index > 0 || issues != nil || (provider?.isEmpty == false) {
                SettingsCardDivider()
              }
              metaRow(title: String(localized: "Folder"), value: folder.fullPath)
            }
          }
        }
      }
    }
  }

  private func metaRow(title: String, value: String) -> some View {
    HStack(alignment: .top, spacing: AppTheme.Layout.rowSpacing) {
      Text(title)
        .font(.subheadline)
        .foregroundStyle(model.appearancePalette.textSecondary)
        .frame(width: ServerAdminLayoutMetrics.compactMetaLabelColumnWidth, alignment: .leading)
      Text(value)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(model.appearancePalette.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .settingsCardCompactRowFrame(alignment: .leading)
  }

  @ViewBuilder
  private var episodeDownloadsSection: some View {
    let rows = episodeDownloads?.allRows ?? []
    if !rows.isEmpty {
      ServerAdminSection(title: String(localized: "Episode Downloads")) {
        AbstandGroupedCard {
          VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
              if index > 0 { SettingsCardDivider() }
              VStack(alignment: .leading, spacing: AppTheme.Layout.hairlineSpacing) {
                Text(row.episodeDisplayTitle ?? String(localized: "Episode"))
                  .font(.body.weight(.medium))
                  .foregroundStyle(model.appearancePalette.textPrimary)
                  .lineLimit(2)
                HStack(spacing: AppTheme.Layout.inlineSpacing) {
                  if let podcast = row.podcastTitle, !podcast.isEmpty {
                    Text(podcast)
                      .font(.caption)
                      .foregroundStyle(model.appearancePalette.textSecondary)
                      .lineLimit(1)
                  }
                  Spacer(minLength: 0)
                  Text(episodeDownloadStatus(row))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(model.appearancePalette.textSecondary)
                }
              }
              .settingsCardCompactRowFrame(alignment: .leading)
            }
          }
        }
      }
    }
  }

  private func episodeDownloadStatus(_ row: ABSPodcastEpisodeDownload) -> String {
    if row.failed == true { return String(localized: "Failed") }
    if row.isFinished == true { return String(localized: "Finished") }
    if episodeDownloads?.currentDownload?.id == row.id { return String(localized: "Downloading") }
    return String(localized: "Queued")
  }

  private func scanLibrary() async {
    do {
      try await model.scanServerLibrary(libraryId: library.id)
      scanMessage = String(localized: "Scan started.")
      loadError = nil
    } catch {
      scanMessage = nil
      loadError = error.localizedDescription
    }
  }

  private func reload() async {
    loading = true
    defer { loading = false }
    do {
      async let statsTask = model.fetchServerLibraryStats(libraryId: library.id)
      async let detailTask = model.fetchServerLibraryDetail(libraryId: library.id)
      stats = try await statsTask
      detail = try await detailTask
      loadError = nil
    } catch {
      loadError = error.localizedDescription
    }
    if isPodcast {
      do {
        episodeDownloads = try await model.fetchServerLibraryEpisodeDownloads(libraryId: library.id)
      } catch {
        // 404 oder nicht verfügbar — Section weglassen
        episodeDownloads = nil
      }
    } else {
      episodeDownloads = nil
    }
  }
}

// MARK: - M4B conversion progress

/// Progress-Manager für laufende M4B-Encodes (Start über Book Detail → More → Convert).
struct ServerM4BProgressView: View {
  @EnvironmentObject private var model: AppModel
  @State private var confirmPurgeCache = false
  @State private var purgeBusy = false
  @State private var purgeMessage: String?

  var body: some View {
    ServerM4BProgressContent(
      jobs: model.m4bEncodeJobs,
      progressStore: model.m4bEncodeProgressStore,
      confirmPurgeCache: $confirmPurgeCache,
      purgeBusy: $purgeBusy,
      purgeMessage: $purgeMessage
    )
    .environmentObject(model)
  }
}

private struct ServerM4BProgressContent: View {
  @EnvironmentObject private var model: AppModel
  let jobs: [ServerM4BEncodeJob]
  @ObservedObject var progressStore: M4BEncodeProgressStore
  @Binding var confirmPurgeCache: Bool
  @Binding var purgeBusy: Bool
  @Binding var purgeMessage: String?

  private var activeJobs: [ServerM4BEncodeJob] {
    jobs.filter(\.isActive)
  }

  private var recentJobs: [ServerM4BEncodeJob] {
    jobs.filter { !$0.isActive }
  }

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        if let purgeMessage {
          AbstandInlineNotice(text: purgeMessage)
        }

        ServerAdminSection(title: String(localized: "Media Cache")) {
          Button {
            confirmPurgeCache = true
          } label: {
            AbstandGroupedCard {
              SettingsCardActionRow(
                icon: "trash",
                title: String(localized: "Delete media cache"),
                subtitle: String(localized: "Clears /metadata/cache/items (originals after M4B merge)."),
                tint: AppTheme.danger,
                isEnabled: model.isNetworkReachable && !purgeBusy,
                isBusy: purgeBusy
              )
              .contentShape(Rectangle())
            }
          }
          .buttonStyle(.plain)
          .disabled(purgeBusy || !model.isNetworkReachable)
        }

        ServerAdminSection(title: String(localized: "Conversions")) {
          if activeJobs.isEmpty && recentJobs.isEmpty {
            AbstandGroupedCard {
              AbstandCardEmptyState(
                title: String(localized: "No conversions yet."),
                message: String(localized: "Start one from a book’s More menu.")
              )
            }
          } else {
            LazyVStack(spacing: AppTheme.Layout.stackSpacing) {
              ForEach(activeJobs) { job in
                AbstandGroupedCard {
                  m4bJobRow(job)
                }
              }
              ForEach(recentJobs.prefix(12)) { job in
                AbstandGroupedCard {
                  m4bJobRow(job)
                }
              }
              if !recentJobs.isEmpty {
                Button("Clear finished") {
                  model.clearFinishedM4BEncodeJobs()
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(model.appearanceAccentColor)
                .frame(maxWidth: .infinity, alignment: .trailing)
              }
            }
          }
        }
      }
    }
    .navigationTitle("M4B Converter")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .alert("Delete media cache?", isPresented: $confirmPurgeCache) {
      Button("Cancel", role: .cancel) {}
      Button("Delete", role: .destructive) {
        Task { await purgeCache() }
      }
    } message: {
      Text("This removes cached item files on the server (including backed-up originals after M4B conversion).")
    }
  }

  private func m4bJobRow(_ job: ServerM4BEncodeJob) -> some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(job.title)
          .font(.body.weight(.medium))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .lineLimit(2)
        Text(job.author)
          .font(.caption)
          .foregroundStyle(model.appearancePalette.textSecondary)
          .lineLimit(1)
        HStack(spacing: AppTheme.Layout.inlineSpacing) {
          Text(jobStatusLabel(job))
            .font(.caption.weight(.semibold))
            .foregroundStyle(jobStatusColor(job))
            .monospacedDigit()
          if !job.isActive, let message = job.message, !message.isEmpty, message != String(localized: "Done") {
            Text(message)
              .font(.caption2)
              .foregroundStyle(model.appearancePalette.textSecondary)
          }
        }
      }
      Spacer(minLength: 0)
      if job.isActive {
        Button("Cancel") {
          Task { await model.cancelM4BEncode(libraryItemId: job.id) }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(AppTheme.danger)
      }
    }
    .settingsCardCompactRowFrame(alignment: .leading)
  }

  private func jobStatusLabel(_ job: ServerM4BEncodeJob) -> String {
    switch job.status {
    case .running:
      if let pct = progressStore.percentLabel(for: job.id) {
        return String(localized: "Converting \(pct)")
      }
      return String(localized: "Converting…")
    case .finished: return String(localized: "Finished")
    case .failed: return String(localized: "Failed")
    case .cancelled: return String(localized: "Cancelled")
    }
  }

  private func jobStatusColor(_ job: ServerM4BEncodeJob) -> Color {
    switch job.status {
    case .running: return model.appearanceAccentColor
    case .finished: return AppTheme.success
    case .failed, .cancelled: return AppTheme.danger
    }
  }

  private func purgeCache() async {
    purgeBusy = true
    defer { purgeBusy = false }
    await model.purgeServerItemsMediaCache()
    if model.errorMessage == nil {
      purgeMessage = String(localized: "Media cache purged.")
    }
  }
}

// MARK: - Podcasts (admin)

private struct ServerAdminPodcastRemoveConfirmation: Identifiable {
  let id: String
  let title: String
}

struct ServerAdminPodcastShowsListView: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    Group {
      if model.podcastShowsLoading, model.podcastShows.isEmpty {
        AbstandLoadingSpinner()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if model.podcastShows.isEmpty {
        ContentUnavailableView(
          "No podcasts",
          systemImage: "mic.fill",
          description: Text("Subscribe to a show or pull to refresh.")
        )
      } else {
        ServerAdminScrollScreen {
          LazyVStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
            ForEach(model.podcastShows) { show in
              NavigationLink {
                ServerAdminPodcastShowView(showId: show.id, showTitle: show.displayTitle)
              } label: {
                PodcastShowRowCard(show: show)
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
    }
    .background(model.appearancePalette.background.ignoresSafeArea())
    .navigationTitle("Shows")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .refreshable { await model.refreshPodcastsTab() }
    .task {
      if model.podcastShows.isEmpty {
        await model.refreshPodcastsTab()
      }
    }
  }
}

private enum ServerAdminPodcastShowTab: String, CaseIterable, Identifiable {
  case feed = "Feed"
  case settings = "Settings"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .feed: String(localized: "Feed")
    case .settings: String(localized: "Settings")
    }
  }
}

struct ServerAdminPodcastShowView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  let showId: String
  let showTitle: String

  @State private var selectedTab: ServerAdminPodcastShowTab = .feed
  @State private var removeConfirmation: ServerAdminPodcastRemoveConfirmation?
  /// Auswahl im Podcasts-Tab vor dem Öffnen — beim Verlassen wiederherstellen statt zu leeren.
  @State private var selectionBeforeAppear: String?
  @State private var didCaptureSelection = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Picker("Section", selection: $selectedTab) {
        ForEach(ServerAdminPodcastShowTab.allCases) { tab in
          Text(tab.title).tag(tab)
        }
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, AppTheme.Layout.tabPaddingH)
      .padding(.vertical, AppTheme.Layout.rowSpacing)

      Group {
        switch selectedTab {
        case .feed:
          ServerAdminPodcastRssSection(showId: showId)
        case .settings:
          ServerAdminPodcastSettingsSection(showId: showId, showTitle: showTitle) {
            removeConfirmation = ServerAdminPodcastRemoveConfirmation(id: showId, title: showTitle)
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    // Hintergrund auch hinter dem Segment-Picker — die Tabs bringen ihren eigenen Scroll-Screen mit.
    .abstandScrollScreenBackground(ignoreSafeArea: true)
    .navigationTitle(showTitle)
    .toolbarTitleDisplayMode(.inline)
    .toolbar {
      if selectedTab == .feed {
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            Task {
              await model.ensurePodcastRssFeedLoaded(
                forShowId: showId, forceReload: true, applyToTabPreview: false)
            }
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .disabled(
            !model.isNetworkReachable
              || model.podcastRssFeedLoadInProgressShowIds.contains(showId))
          .accessibilityLabel("Refresh RSS feed")
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          removeConfirmation = ServerAdminPodcastRemoveConfirmation(id: showId, title: showTitle)
        } label: {
          Image(systemName: "trash")
            .foregroundStyle(AppTheme.danger)
        }
        .disabled(!model.isNetworkReachable)
        .accessibilityLabel("Remove from library")
      }
    }
    .alert(
      "Remove from library?",
      isPresented: Binding(
        get: { removeConfirmation != nil },
        set: { if !$0 { removeConfirmation = nil } }
      )
    ) {
      Button("Remove from library", role: .destructive) {
        guard let item = removeConfirmation else { return }
        let id = item.id
        removeConfirmation = nil
        Task {
          let ok = await model.removePodcastShowFromLibrary(showLibraryItemId: id)
          if ok { dismiss() }
        }
      }
      Button("Cancel", role: .cancel) {
        removeConfirmation = nil
      }
    } message: {
      if let item = removeConfirmation {
        Text(
          String(localized: "\"\(item.title)\" will be deleted on the server. Local downloads for this show will be removed.")
        )
      }
    }
    .task(id: showId) {
      await model.preloadPodcastShowAdminContext(showId: showId)
    }
    .onChange(of: selectedTab) { _, tab in
      Task {
        switch tab {
        case .feed:
          await model.ensurePodcastRssFeedLoaded(
            forShowId: showId, forceReload: false, applyToTabPreview: false)
        case .settings:
          await model.preparePodcastShowSettingsSheet(showId: showId)
        }
      }
    }
    .onAppear {
      guard !didCaptureSelection else { return }
      didCaptureSelection = true
      selectionBeforeAppear = model.podcastSelectedShowId
    }
    .onDisappear {
      // Vorherige Auswahl behalten; gelöschte Sendung → keine Auswahl.
      let previous = selectionBeforeAppear?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let restore: String? =
        !previous.isEmpty && model.podcastShows.contains(where: { $0.id == previous }) ? previous : nil
      let current = model.podcastSelectedShowId?.trimmingCharacters(in: .whitespacesAndNewlines)
      guard restore != current else { return }
      Task { await model.selectPodcastShowFilter(restore) }
    }
    .tint(model.appearanceAccentColor)
  }
}

private struct ServerAdminPodcastRssSection: View {
  @EnvironmentObject private var model: AppModel
  let showId: String

  var body: some View {
    let loading = model.podcastRssFeedLoadInProgressShowIds.contains(showId)
    let drafts = model.podcastRssFeedCachedDrafts(forShowId: showId)
    let unavailable = model.podcastRssFeedUnavailableMessage(forShowId: showId)

    let libraryOnly = libraryEpisodesNotInFeed(showId: showId, drafts: drafts)

    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.withinSectionSpacing) {
        if let unavailable {
          AbstandInlineNotice(text: unavailable, isError: true)
        }

        if loading, drafts.isEmpty, libraryOnly.isEmpty, unavailable == nil {
          AbstandLoadingSpinner(verticalPadding: AppTheme.Layout.emptyStateVerticalPadding)
        } else if drafts.isEmpty, libraryOnly.isEmpty, unavailable == nil {
          AbstandSectionEmptyState(text: String(localized: "No episodes found in the feed."), isStandalone: true)
        } else {
          ForEach(drafts) { draft in
            PodcastRssFeedDraftRow(
              draft: draft,
              podcastLibraryItemId: showId,
              showsDeleteWhenInLibrary: true
            )
          }
          if !libraryOnly.isEmpty {
            TabContentSectionTitle(title: String(localized: "In library only"))
              .padding(.top, AppTheme.Layout.withinSectionSpacing)
            ForEach(libraryOnly, id: \.progressLookupKey) { episode in
              ServerAdminPodcastLibraryEpisodeRow(showId: showId, episode: episode)
            }
          }
        }
      }
    }
    .refreshable {
      await model.reloadPodcastShowEpisodeListForCurrentShow(showId)
      await model.ensurePodcastRssFeedLoaded(forShowId: showId, forceReload: true)
    }
  }

  private func libraryEpisodesNotInFeed(
    showId: String,
    drafts: [ABSPodcastRssFeedEpisodeDraft]
  ) -> [ABSPodcastEpisodeListItem] {
    model.podcastFeedEpisodes(forShowId: showId).filter { episode in
      !drafts.contains { $0.matchesLibraryEpisode(episode) }
    }
  }
}

private struct ServerAdminPodcastLibraryEpisodeRow: View {
  @EnvironmentObject private var model: AppModel
  let showId: String
  let episode: ABSPodcastEpisodeListItem

  @State private var deleteConfirmation = false

  private var publishedCaption: String {
    guard let ms = episode.publishedAt, ms > 0 else { return "—" }
    let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    return d.formatted(date: .abbreviated, time: .omitted)
  }

  private var showTitle: String {
    let t = model.podcastShows.first(where: { $0.id == showId })?.displayTitle
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return t.isEmpty ? "—" : t
  }

  // Gleiches Zeilenlayout wie `PodcastRssFeedDraftRow` (Show-Cover links, Mülltonne rechts unten).
  var body: some View {
    let palette = model.appearancePalette
    let sid = showId.trimmingCharacters(in: .whitespacesAndNewlines)
    LibraryRowLayout.libraryRowCardChrome(
      cardColor: palette.card,
      showsBottomProgressBar: false,
      progressValue: 0
    ) {
      HStack(alignment: .top, spacing: LibraryRowLayout.cardInset) {
        LibraryRowLayout.coverSlot {
          LibraryRowLayout.rowCoverImage(
            url: model.coverURL(for: sid),
            token: model.token,
            itemId: sid,
            cacheAccount: model.coverImageCacheAccountDirectory(),
            cacheRevision: model.coverImageCacheRevision(forBookId: sid)
          )
        }
        .accessibilityHidden(true)

        LibraryRowLayout.metadataColumn(showsProgressBar: false) {
          VStack(alignment: .leading, spacing: AppTheme.Layout.hairlineSpacing) {
            Text(episode.episodeTitle)
              .font(.headline.weight(.semibold))
              .foregroundStyle(palette.textPrimary)
              .lineLimit(1)
              .truncationMode(.tail)
              .minimumScaleFactor(0.85)
              .fixedSize(horizontal: false, vertical: true)
            LibraryRowCollapsedMetaLine(label: String(localized: "Show"), value: showTitle)
            Spacer(minLength: 0)
            HStack(spacing: AppTheme.Layout.inlineSpacing) {
              Text(publishedCaption)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(palette.textSecondary)
              Spacer(minLength: 0)
              Button {
                deleteConfirmation = true
              } label: {
                Image(systemName: "trash")
                  .font(.title3)
                  .foregroundStyle(AppTheme.danger)
              }
              .buttonStyle(.plain)
              .frame(minWidth: AppTheme.Layout.metaValueColumnMinWidth, alignment: .trailing)
              .disabled(!model.isNetworkReachable)
              .accessibilityLabel("Remove episode from library")
            }
          }
          .padding(.trailing, AppTheme.Layout.tightSpacing)
        }
      }
    }
    .abstandThemeRefresh()
    .alert("Remove episode?", isPresented: $deleteConfirmation) {
      Button("Remove", role: .destructive) {
        Task { await model.deletePodcastEpisodeFromLibrary(showLibraryItemId: showId, episode: episode) }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(PodcastEpisodeRemovalText.message(for: episode.episodeTitle))
    }
  }
}

struct PodcastShowAutoDownloadSettingsContent: View {
  @EnvironmentObject private var model: AppModel
  let showId: String

  private var controlsDisabled: Bool {
    !model.isNetworkReachable || model.podcastAutoDownloadSettingsSaving
  }

  private var intervalBinding: Binding<PodcastAutoDownloadInterval> {
    Binding(
      get: { model.podcastAutoDownloadInterval },
      set: { interval in
        model.podcastAutoDownloadInterval = interval
        Task { await model.savePodcastAutoDownloadSettings(showId: showId) }
      }
    )
  }

  private var autoDownloadBinding: Binding<Bool> {
    Binding(
      get: { model.podcastAutoDownloadEnabled },
      set: { enabled in
        model.podcastAutoDownloadEnabled = enabled
        Task { await model.savePodcastAutoDownloadSettings(showId: showId) }
      }
    )
  }

  private var episodesToKeepBinding: Binding<Int> {
    Binding(
      get: { model.podcastMaxEpisodesToKeep },
      set: { value in
        model.podcastMaxEpisodesToKeep = value
        Task { await model.savePodcastAutoDownloadSettings(showId: showId) }
      }
    )
  }

  private var newEpisodesPerCheckBinding: Binding<Int> {
    Binding(
      get: { model.podcastMaxNewEpisodesToDownload },
      set: { value in
        model.podcastMaxNewEpisodesToDownload = value
        Task { await model.savePodcastAutoDownloadSettings(showId: showId) }
      }
    )
  }

  var body: some View {
    AbstandGroupedCard {
      Group {
        if model.podcastAutoDownloadSettingsShowId != showId {
          AbstandLoadingSpinner(controlSize: .small, verticalPadding: AppTheme.Layout.blockSpacing)
        } else {
          VStack(alignment: .leading, spacing: 0) {
            SettingsCardToggleRow(
              icon: "arrow.down.circle",
              title: String(localized: "Download new episodes automatically"),
              isOn: autoDownloadBinding
            )
            .disabled(controlsDisabled)

            if model.podcastAutoDownloadEnabled {
              SettingsCardDivider()
              SettingsCardAutoDownloadIntervalRow(selection: intervalBinding)
                .disabled(controlsDisabled)
            }

            SettingsCardDivider()
            SettingsCardStepperRow(
              icon: "tray.full",
              title: String(localized: "Max. episodes to keep"),
              valueLabel: PodcastAutoDownloadLimitInfo.episodesToKeepLabel(
                model.podcastMaxEpisodesToKeep),
              value: episodesToKeepBinding,
              range: 0 ... 500
            )
            .disabled(controlsDisabled)

            SettingsCardDivider()
            SettingsCardStepperRow(
              icon: "plus.rectangle.on.rectangle",
              title: String(localized: "Max. new episodes per check"),
              valueLabel: PodcastAutoDownloadLimitInfo.newEpisodesPerCheckLabel(
                model.podcastMaxNewEpisodesToDownload),
              value: newEpisodesPerCheckBinding,
              range: 0 ... 100
            )
            .disabled(controlsDisabled)
          }
          .animation(.none, value: model.podcastAutoDownloadSettingsSaving)
        }
      }
    }
    .task(id: showId) {
      if model.podcastAutoDownloadSettingsShowId != showId {
        await model.loadPodcastAutoDownloadSettings(showId: showId)
      }
    }
  }
}

private enum PodcastAutoDownloadLimitInfo {
  static func episodesToKeepLabel(_ value: Int) -> String {
    value == 0 ? String(localized: "All episodes") : "\(value)"
  }

  static func newEpisodesPerCheckLabel(_ value: Int) -> String {
    value == 0 ? String(localized: "No limit") : "\(value)"
  }
}

private enum PodcastShowTranscriptionLanguage: String, CaseIterable, Identifiable {
  case automatic = ""
  case german = "German"
  case english = "English"
  case french = "French"
  case spanish = "Spanish"
  case italian = "Italian"
  case dutch = "Dutch"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .automatic: return String(localized: "Automatic")
    case .german: return String(localized: "German")
    case .english: return String(localized: "English")
    case .french: return String(localized: "French")
    case .spanish: return String(localized: "Spanish")
    case .italian: return String(localized: "Italian")
    case .dutch: return String(localized: "Dutch")
    }
  }
}

private struct PodcastShowTranscriptionLanguageSettingsContent: View {
  @EnvironmentObject private var model: AppModel
  let showId: String

  private var selection: Binding<String> {
    Binding(
      get: { model.podcastShowTranscriptionLanguage },
      set: { language in
        model.podcastShowTranscriptionLanguage = language
        Task { await model.savePodcastShowTranscriptionLanguage(showId: showId) }
      }
    )
  }

  var body: some View {
    AbstandGroupedCard {
      Group {
        if model.podcastShowTranscriptionLanguageShowId != showId {
          AbstandLoadingSpinner(controlSize: .small, verticalPadding: AppTheme.Layout.blockSpacing)
        } else {
          SettingsCardPickerRow(
            icon: "captions.bubble",
            title: String(localized: "Language"),
            selection: selection,
            options: PodcastShowTranscriptionLanguage.allCases.map {
              (id: $0.rawValue, label: $0.title)
            },
            isEnabled: model.isNetworkReachable && !model.podcastShowTranscriptionLanguageSaving
          )
        }
      }
    }
    .task(id: showId) {
      if model.podcastShowTranscriptionLanguageShowId != showId {
        await model.preparePodcastShowSettingsSheet(showId: showId)
      }
    }
  }
}

private struct ServerAdminPodcastSettingsSection: View {
  @EnvironmentObject private var model: AppModel
  let showId: String
  let showTitle: String
  let onRemove: () -> Void

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        ServerAdminSection(title: String(localized: "Language")) {
          PodcastShowTranscriptionLanguageSettingsContent(showId: showId)
        }

        ServerAdminSection(title: String(localized: "Auto download")) {
          PodcastShowAutoDownloadSettingsContent(showId: showId)
        }

        if model.isServerAdmin {
          AbstandGroupedCard {
            Button {
              Task { await model.checkAndDownloadNewPodcastEpisodes(showId: showId) }
            } label: {
              SettingsCardActionRow(
                icon: "arrow.clockwise.circle",
                title: String(localized: "Check & download new episodes"),
                isEnabled: model.isNetworkReachable
                  && model.podcastCheckNewInProgressShowId != showId,
                isBusy: model.podcastCheckNewInProgressShowId == showId
              )
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.isNetworkReachable || model.podcastCheckNewInProgressShowId == showId)
          }
        }

        AbstandGroupedCard {
          Button {
            onRemove()
          } label: {
            SettingsCardActionRow(
              icon: "minus.circle",
              title: String(localized: "Remove from library"),
              tint: AppTheme.danger,
              isEnabled: model.isNetworkReachable
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(!model.isNetworkReachable)
        }
      }
    }
  }
}

// MARK: - Manage downloads (aktive + gespeicherte Downloads verwalten)

/// Zeigt laufende/wartende Downloads sowie alle gespeicherten Offline-Dateien mit Löschfunktion.
private struct SettingsDownloadsManageView: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent

  /// Geladene Manifeste + Ordnergrößen; einmal beim Erscheinen und nach Löschungen neu aufgebaut.
  @State private var rows: [DownloadManageRow] = []
  @State private var totalBytes: Int64 = 0
  /// Live-Fortschritt des aktiven Downloads — direkt (ohne AppModel-Throttling) beobachtet,
  /// damit die ProgressView auch bei schnellen Podcast-Episoden (oft nur ein Track) sichtbar läuft.
  @State private var activeDownloadProgress: Double = 0
  /// Zähler für Neuladen: mehrere Auslöser im selben Durchlauf ergeben einen einzigen Lauf,
  /// `.task(id:)` bricht einen noch laufenden älteren ab.
  @State private var reloadGeneration = 0

  var body: some View {
    ServerAdminScrollScreen {
      LazyVStack(alignment: .leading, spacing: AppTheme.Layout.sectionSpacing) {
        activeSection
        pausedSection
        savedSection
      }
    }
    .themeAccentFromAppModel(model)
    .abstandThemeRefresh()
    .navigationTitle("Downloads")
    .toolbarTitleDisplayMode(.inline)
    .tint(model.appearanceAccentColor)
    .task(id: reloadGeneration) { await reload() }
    // `@Published` feuert beim Abonnieren sofort — `dropFirst`, sonst lädt der Screen beim Öffnen
    // viermal statt einmal (den ersten Lauf übernimmt `.task`).
    .onReceive(model.$downloadedItemIds.dropFirst()) { _ in
      reloadGeneration &+= 1
    }
    .onReceive(model.downloads.$activeItemId.dropFirst()) { _ in
      activeDownloadProgress = model.downloads.progress
      reloadGeneration &+= 1
    }
    .onReceive(model.downloads.$progress) { p in
      // Nur während ein Download aktiv ist — sonst bleibt die Anzeige auf dem letzten Stand.
      guard model.downloads.activeItemId != nil else { return }
      activeDownloadProgress = p
    }
    .onReceive(model.downloads.$queuedItemIds.dropFirst()) { _ in
      reloadGeneration &+= 1
    }
  }

  // MARK: Active / queued

  @ViewBuilder
  private var activeSection: some View {
    let activeId = model.downloads.activeItemId
    let queued = model.downloads.queuedItemIds
    if activeId != nil || !queued.isEmpty {
      ServerAdminSection(title: String(localized: "In progress")) {
        LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          if let activeId {
            let entry = model.downloadCatalogEntry(forStorageId: activeId)
            AbstandGroupedCard {
              DownloadManageActiveRow(
                storageId: activeId,
                entry: entry,
                progress: activeDownloadProgress,
                isQueued: false,
                token: model.token,
                coverURL: entry.flatMap { model.coverURL(for: $0.libraryItemId) },
                cacheAccount: model.coverImageCacheAccountDirectory(),
                cacheRevision: entry.map { model.coverImageCacheRevision(forBookId: $0.libraryItemId) }
                  ?? model.coverImageCacheRevision,
                onCancel: { model.removeLocalDownload(bookId: activeId) }
              )
            }
          }
          ForEach(Array(queued.enumerated()), id: \.element) { _, qid in
            let entry = model.downloadCatalogEntry(forStorageId: qid)
            AbstandGroupedCard {
              DownloadManageActiveRow(
                storageId: qid,
                entry: entry,
                progress: 0,
                isQueued: true,
                token: model.token,
                coverURL: entry.flatMap { model.coverURL(for: $0.libraryItemId) },
                cacheAccount: model.coverImageCacheAccountDirectory(),
                cacheRevision: entry.map { model.coverImageCacheRevision(forBookId: $0.libraryItemId) }
                  ?? model.coverImageCacheRevision,
                onCancel: { model.removeLocalDownload(bookId: qid) }
              )
            }
          }
        }
      }
    }
  }

  // MARK: Paused

  /// Unterbrochene Downloads: laufen von selbst weiter, sobald es geht — oder hier per Hand.
  @ViewBuilder
  private var pausedSection: some View {
    let paused = model.pausedDownloads
    if !paused.isEmpty {
      ServerAdminSection(title: String(localized: "Paused")) {
        LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          ForEach(paused) { entry in
            AbstandGroupedCard {
              DownloadManagePausedRow(
                entry: entry,
                token: model.token,
                coverURL: model.coverURL(for: entry.libraryItemId),
                cacheAccount: model.coverImageCacheAccountDirectory(),
                cacheRevision: model.coverImageCacheRevision(forBookId: entry.libraryItemId)
              )
            }
          }
        }
      }
    }
  }

  // MARK: Saved downloads

  @ViewBuilder
  private var savedSection: some View {
    ServerAdminSection(title: String(localized: "Downloaded")) {
      if rows.isEmpty {
        AbstandGroupedCard {
          AbstandCardEmptyState(
            title: String(localized: "No downloads yet."),
            message: String(localized: "Downloaded audiobooks and episodes appear here.")
          )
        }
      } else {
        LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
          if totalBytes > 0 {
            AbstandGroupedCard {
              SettingsCardInfoRow(
                icon: "internaldrive",
                title: String(localized: "Total storage"),
                subtitle: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
              )
            }
          }
          ForEach(rows) { row in
            AbstandGroupedCard {
              DownloadManageSavedRow(
                row: row,
                token: model.token,
                coverURL: model.coverURL(for: row.libraryItemId),
                cacheAccount: model.coverImageCacheAccountDirectory(),
                cacheRevision: model.coverImageCacheRevision(forBookId: row.libraryItemId),
                onDelete: { delete(row) }
              )
            }
          }
        }
      }
    }
  }

  // MARK: Helpers

  /// Lädt alle Manifeste + Ordnergrößen; sortiert nach Speicherdatum (neu zuerst).
  /// Manifest-Lesen und rekursive Ordnergröße laufen abseits des MainActors; nur Ordner-URLs,
  /// Account-Filter und das Setzen des States bleiben auf dem Main-Thread.
  private func reload() async {
    let folders: [(id: String, root: URL)] = model.downloadedItemIds.sorted().compactMap { id in
      guard let root = try? model.downloads.downloadFolder(for: id) else { return nil }
      return (id, root)
    }
    let scanned = await Task.detached(priority: .userInitiated) {
      Self.scanDownloadFolders(folders)
    }.value
    guard !Task.isCancelled else { return }
    var collected: [DownloadManageRow] = []
    var sum: Int64 = 0
    for (id, manifest, bytes) in scanned {
      guard model.downloadManifestBelongsToActiveAccount(manifest) else { continue }
      sum += bytes
      collected.append(
        DownloadManageRow(
          storageId: id,
          libraryItemId: manifest.libraryItemId,
          episodeId: manifest.episodeId,
          title: manifest.displayTitle ?? String(localized: "Unknown title"),
          author: manifest.displayAuthor,
          isPodcastEpisode: manifest.episodeId != nil,
          savedAtEpoch: manifest.savedAtEpoch,
          totalDuration: manifest.totalDuration,
          byteCount: bytes
        )
      )
    }
    collected.sort { $0.savedAtEpoch > $1.savedAtEpoch }
    rows = collected
    totalBytes = sum
  }

  private func delete(_ row: DownloadManageRow) {
    model.removeLocalDownload(bookId: row.storageId)
  }

  /// Manifest + Größe je Download-Ordner — reine Dateiarbeit, darf abseits des MainActors laufen.
  nonisolated private static func scanDownloadFolders(
    _ folders: [(id: String, root: URL)]
  ) -> [(id: String, manifest: ABSDownloadManifest, bytes: Int64)] {
    folders.compactMap { folder in
      guard let manifest = ABSDownloadManifest.load(from: folder.root) else { return nil }
      return (folder.id, manifest, folderSize(at: folder.root))
    }
  }

  /// Rekursive Verzeichnisgröße (Bytes) — nur für Anzeige, bewusst einfach gehalten.
  nonisolated private static func folderSize(at url: URL) -> Int64 {
    var total: Int64 = 0
    let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
    guard let enumerator = FileManager.default.enumerator(
      at: url,
      includingPropertiesForKeys: keys,
      options: [.skipsHiddenFiles]
    ) else { return 0 }
    for case let fileURL as URL in enumerator {
      guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
        values.isRegularFile == true,
        let size = values.fileSize
      else { continue }
      total += Int64(size)
    }
    return total
  }
}

/// Eine gespeicherte Download-Zeile (Manifest-Metadaten + Größe).
private struct DownloadManageRow: Identifiable {
  let storageId: String
  let libraryItemId: String
  let episodeId: String?
  let title: String
  let author: String?
  let isPodcastEpisode: Bool
  let savedAtEpoch: TimeInterval
  let totalDuration: Double?
  let byteCount: Int64

  var id: String { storageId }

  var sizeLabel: String {
    ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
  }

  var durationLabel: String? {
    guard let d = totalDuration, d > 0 else { return nil }
    return formatDuration(seconds: d)
  }

  /// Einmal gebaut statt pro Zeile; `autoupdatingCurrent` folgt Sprach-/Regionswechseln wie vorher
  /// der pro Aufruf neu erzeugte Formatter.
  private static let savedDateFormatter: DateFormatter = {
    let fmt = DateFormatter()
    fmt.locale = .autoupdatingCurrent
    fmt.timeZone = .autoupdatingCurrent
    fmt.dateStyle = .medium
    fmt.timeStyle = .none
    return fmt
  }()

  var savedLabel: String {
    guard savedAtEpoch > 0 else { return "" }
    return Self.savedDateFormatter.string(from: Date(timeIntervalSince1970: savedAtEpoch))
  }

  /// Kompakte Daueranzeige (z. B. „10h 23m").
  private func formatDuration(seconds: Double) -> String {
    let total = Int(seconds.rounded())
    let h = total / 3600
    let m = (total % 3600) / 60
    if h > 0 { return "\(h)h \(m)m" }
    return "\(m)m"
  }
}

/// Zeile für aktiven oder wartenden Download mit Cover, Titel, Medienart und Progress / „Queued"-Badge.
private struct DownloadManageActiveRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  let storageId: String
  let entry: DownloadCatalogEntry?
  let progress: Double
  let isQueued: Bool
  let token: String
  let coverURL: URL?
  let cacheAccount: URL?
  let cacheRevision: Int
  let onCancel: () -> Void

  private var titleText: String {
    entry?.title?.nilIfEmpty ?? (isQueued ? String(localized: "Waiting…") : String(localized: "Downloading…"))
  }

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      // Cover (quadratisch, 44 pt) — falls Library-ID bekannt; sonst Platzhalter-Icon.
      if let lid = entry?.libraryItemId {
        ZStack {
          model.appearancePalette.cardShadow
          CoverImageView(
            url: coverURL,
            token: token,
            itemId: lid,
            cacheAccount: cacheAccount,
            cacheRevision: cacheRevision,
            contentMode: .fill
          )
          .clipShape(RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous))
        }
        .frame(width: AppTheme.Layout.minTapTarget, height: AppTheme.Layout.minTapTarget)
      } else {
        SettingsCardIcon(
          systemName: isQueued ? "circle.dashed" : "arrow.down.circle",
          tint: themeAccent
        )
      }

      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(titleText)
          .font(.body.weight(.medium))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .lineLimit(2)
        if let subtitle = entry?.subtitle, !subtitle.isEmpty {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(model.appearancePalette.textSecondary)
            .lineLimit(1)
        }
        if isQueued {
          Text("Queued")
            .font(.caption2)
            .foregroundStyle(themeAccent)
        } else if entry?.isPodcastEpisode != true {
          // Fortschrittsbalken nur bei Hörbüchern — bei Podcast-Folgen (oft Einzel-Track
          // ohne zuverlässige Content-Length) springt der Balken sonst nur von 0 auf fertig.
          ProgressView(value: progress)
            .tint(themeAccent)
            .padding(.top, AppTheme.Layout.hairlineWidth)
        } else {
          Text("Downloading…")
            .font(.caption2)
            .foregroundStyle(model.appearancePalette.textSecondary)
        }
      }
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Button(action: onCancel) {
        Image(systemName: "xmark.circle.fill")
          .font(.title3)
          .foregroundStyle(model.appearancePalette.textSecondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Cancel download")
    }
  }
}

/// Unterbrochener Download: Grund der Pause, Fortsetzen und Abbrechen.
private struct DownloadManagePausedRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  let entry: UnfinishedDownload
  let token: String
  let coverURL: URL?
  let cacheAccount: URL?
  let cacheRevision: Int

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      ZStack {
        model.appearancePalette.cardShadow
        CoverImageView(
          url: coverURL,
          token: token,
          itemId: entry.libraryItemId,
          cacheAccount: cacheAccount,
          cacheRevision: cacheRevision,
          contentMode: .fill
        )
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous))
      }
      .frame(width: AppTheme.Layout.minTapTarget, height: AppTheme.Layout.minTapTarget)

      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(entry.title)
          .font(.body.weight(.medium))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .lineLimit(2)
        if !entry.author.isEmpty {
          Text(entry.author)
            .font(.caption)
            .foregroundStyle(model.appearancePalette.textSecondary)
            .lineLimit(1)
        }
        Text(entry.message ?? String(localized: "Continues when the connection is back."))
          .font(.caption2)
          .foregroundStyle(entry.needsUserAction ? AppTheme.danger : model.appearancePalette.textSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      Button {
        model.resumeDownload(entry)
      } label: {
        Image(systemName: "arrow.clockwise.circle.fill")
          .font(.title3)
          .foregroundStyle(themeAccent)
          .frame(minHeight: AppTheme.Layout.minTapTarget)
      }
      .buttonStyle(.plain)
      .disabled(!model.mayUseServerNetwork)
      .accessibilityLabel("Resume download")
      Button {
        model.removeLocalDownload(bookId: entry.storageItemId)
      } label: {
        Image(systemName: "xmark.circle.fill")
          .font(.title3)
          .foregroundStyle(model.appearancePalette.textSecondary)
          .frame(minHeight: AppTheme.Layout.minTapTarget)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Cancel download")
    }
  }
}

/// Gespeicherte Download-Zeile mit Cover, Titel, Metadaten und Löschen-Button.
private struct DownloadManageSavedRow: View {
  @EnvironmentObject private var model: AppModel
  @Environment(\.themeAccent) private var themeAccent
  let row: DownloadManageRow
  let token: String
  let coverURL: URL?
  let cacheAccount: URL?
  let cacheRevision: Int
  let onDelete: () -> Void

  @State private var confirmDelete = false

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      // Cover (quadratisch, 44 pt) — serverseitig gecacht, funktioniert dank CoverImageCache auch offline.
      ZStack {
        model.appearancePalette.cardShadow
        CoverImageView(
          url: coverURL,
          token: token,
          itemId: row.libraryItemId,
          cacheAccount: cacheAccount,
          cacheRevision: cacheRevision,
          contentMode: .fill
        )
        .clipShape(RoundedRectangle(cornerRadius: AppTheme.Layout.coverCornerRadius, style: .continuous))
      }
      .frame(width: AppTheme.Layout.minTapTarget, height: AppTheme.Layout.minTapTarget)

      VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
        Text(row.title)
          .font(.body.weight(.medium))
          .foregroundStyle(model.appearancePalette.textPrimary)
          .lineLimit(2)
        if let author = row.author, !author.isEmpty {
          Text(author)
            .font(.caption)
            .foregroundStyle(model.appearancePalette.textSecondary)
            .lineLimit(1)
        }
        HStack(spacing: AppTheme.Layout.compactSpacing) {
          if let dur = row.durationLabel {
            Text(dur)
          }
          if !row.savedLabel.isEmpty {
            Text("·")
            Text(row.savedLabel)
          }
        }
        .font(.caption2)
        .foregroundStyle(model.appearancePalette.textSecondary)
        .lineLimit(1)
      }
      Spacer(minLength: AppTheme.Layout.inlineSpacing)

      Text(row.sizeLabel)
        .font(.caption.monospacedDigit())
        .foregroundStyle(model.appearancePalette.textSecondary)

      Button(role: .destructive) {
        confirmDelete = true
      } label: {
        Image(systemName: "trash")
          .font(.body)
          .foregroundStyle(AppTheme.danger)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Remove download")
      .removeDownloadAlert(isPresented: $confirmDelete, onRemove: onDelete)
    }
  }
}

// MARK: - Debug log export

private struct DebugLogExportView: View {
  @EnvironmentObject private var model: AppModel
  @State private var showShareSheet = false
  @State private var shareText = ""
  /// Snapshot statt Live-Binding: der Collector publiziert bewusst nicht mehr
  /// (kein objectWillChange aus heißen Playback-Pfaden) — Refresh holt den Stand.
  @State private var entries: [DebugLogCollector.Entry] = []

  var body: some View {
    ServerAdminSection(title: String(localized: "Debug Log")) {
      AbstandGroupedCard {
        VStack(alignment: .leading, spacing: 0) {
          SettingsCardInfoRow(
            icon: "doc.text.magnifyingglass",
            title: String(localized: "Collected entries"),
            subtitle: entries.count == 1 ? String(localized: "1 entry") : String(localized: "\(entries.count) entries")
          )
          SettingsCardDivider()
          // Die drei Aktionen bleiben nebeneinander in einer Zeile — sie sind gleichrangig
          // und kurz; einzelne Zeilen mit Chevron würden hier mehr Platz als Inhalt kosten.
          HStack(spacing: AppTheme.Layout.withinSectionSpacing) {
            Button {
              shareText = DebugLogCollector.shared.exportText
              showShareSheet = true
            } label: {
              Label("Export", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(AbstandProminentButtonStyle())
            .disabled(entries.isEmpty)

            // Der Collector publiziert bewusst nicht mehr (kein objectWillChange aus heißen
            // Playback-Pfaden) — der Stand wird hier explizit nachgeladen.
            Button {
              entries = DebugLogCollector.shared.entries
            } label: {
              Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(AbstandProminentButtonStyle())

            Button(role: .destructive) {
              DebugLogCollector.shared.clear()
              entries = []
            } label: {
              Label("Clear", systemImage: "trash")
            }
            // Destruktiv: Der Prominent-Style zieht seine Füllung aus `themeAccent`,
            // daher hier lokal auf Danger umgestellt (kein `.tint`).
            .environment(\.themeAccent, AppTheme.danger)
            .buttonStyle(AbstandProminentButtonStyle())
            .disabled(entries.isEmpty)
          }
          .settingsCardRowFrame()
        }
      }

      if entries.isEmpty {
        AbstandGroupedCard {
          AbstandCardEmptyState(
            title: String(localized: "No log entries yet."),
            message: String(localized: "Entries appear here while the app runs.")
          )
        }
      } else {
        AbstandGroupedCard {
          VStack(alignment: .leading, spacing: AppTheme.Layout.tightSpacing) {
            ForEach(entries.suffix(50)) { entry in
              Text(entry.message)
                .font(.caption.monospaced())
                .foregroundStyle(model.appearancePalette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
      }
    }
    .onAppear { entries = DebugLogCollector.shared.entries }
    .sheet(isPresented: $showShareSheet) {
      ShareSheet(items: [shareText])
    }
  }
}

private struct ShareSheet: UIViewControllerRepresentable {
  let items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
