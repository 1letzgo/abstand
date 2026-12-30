import SwiftUI
import WidgetKit

/// Widget-Extension der App. „Continue listening“ und die Live Activity des Sleep-Timers.
@main
struct AbstandWidgetsBundle: WidgetBundle {
  var body: some Widget {
    ContinueListeningWidget()
    SleepTimerLiveActivity()
  }
}
