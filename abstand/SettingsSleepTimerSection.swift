import SwiftUI

/// Einstellungen > Playback: Sleep-Timer nachts automatisch und per Schütteln verlängern.
struct SettingsSleepTimerSection: View {
  @ObservedObject var automation: SleepTimerAutomation

  var body: some View {
    ServerAdminSection(title: String(localized: "Sleep timer")) {
      LazyVStack(spacing: AppTheme.Layout.withinSectionSpacing) {
        AbstandGroupedCard {
          SettingsCardToggleRow(
            icon: "moon.zzz",
            title: String(localized: "Start automatically at night"),
            isOn: $automation.startsAtNight
          )
        }
        if automation.startsAtNight {
          AbstandGroupedCard {
            SettingsCardTimeRow(icon: "sunset", title: String(localized: "From"), minutes: $automation.fromMinutes)
          }
          AbstandGroupedCard {
            SettingsCardTimeRow(icon: "sunrise", title: String(localized: "Until"), minutes: $automation.untilMinutes)
          }
          AbstandGroupedCard {
            SettingsCardPickerRow(
              icon: "timer",
              title: String(localized: "Duration"),
              selection: Binding(
                get: { "\(automation.durationMinutes)" },
                set: { automation.durationMinutes = Int($0) ?? automation.durationMinutes }
              ),
              options: durationOptions
            )
          }
        }
        if automation.isShakeAvailable {
          AbstandGroupedCard {
            SettingsCardToggleRow(
              icon: "iphone.radiowaves.left.and.right",
              title: String(localized: "Shake to extend"),
              subtitle: String(localized: "In the last minute, or up to a minute after the timer has stopped playback."),
              isOn: $automation.shakeExtends
            )
          }
        }
      }
    }
  }

  private var durationOptions: [(id: String, label: String)] {
    Set(SleepTimerAutomation.durationOptions + [automation.durationMinutes]).sorted().map {
      ("\($0)", String(format: String(localized: "%lld min", comment: "Sleep timer: minutes"), $0))
    }
  }
}

/// Uhrzeit als Minuten seit Mitternacht.
private struct SettingsCardTimeRow: View {
  @EnvironmentObject private var model: AppModel
  let icon: String
  let title: String
  @Binding var minutes: Int

  private var date: Binding<Date> {
    Binding(
      get: {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: .now) ?? .now
      },
      set: { minutes = SleepNightWindow.minuteOfDay($0) }
    )
  }

  var body: some View {
    HStack(spacing: AppTheme.Layout.rowSpacing) {
      SettingsCardIcon(systemName: icon)
      Text(title)
        .font(.body)
        .foregroundStyle(model.appearancePalette.textPrimary)
      Spacer(minLength: AppTheme.Layout.inlineSpacing)
      DatePicker(title, selection: date, displayedComponents: .hourAndMinute)
        .labelsHidden()
    }
    .settingsCardRowFrame()
  }
}
