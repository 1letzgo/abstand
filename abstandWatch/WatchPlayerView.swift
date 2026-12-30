import SwiftUI
import WatchKit

/// Ein Player für beides: was auf der Uhr läuft, geht vor; sonst Fernbedienung fürs iPhone.
struct WatchPlayerView: View {
  @Environment(WatchModel.self) private var model

  var body: some View {
    let remote = model.remote
    if let here = model.player.now, here.isPlaying || remote?.isPlaying != true {
      let player = model.player
      controls(here, elapsed: 0, isRemote: false) { control in
        switch control {
        case .toggle: player.toggle()
        case .pause: player.pause()
        case .back: player.back()
        case .forward: player.forward()
        case .nextRate: player.nextRate()
        }
      }
    } else if let remote {
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        let elapsed = (ContinuousClock.now - model.phone.receivedAt) / .seconds(1)
        controls(remote, elapsed: elapsed, isRemote: true) { model.phone.control($0) }
      }
    } else if model.phone.isReachable == false {
      Text("iPhone not reachable").foregroundStyle(.secondary)
    } else {
      ProgressView()
    }
  }

  private func controls(
    _ now: WatchNowPlaying, elapsed: Double, isRemote: Bool, perform: @escaping (WatchControl) -> Void
  ) -> some View {
    var title = now.title
    title.position = now.position(after: elapsed)
    let back = model.phone.state?.backSeconds ?? 15
    let forward = model.phone.state?.forwardSeconds ?? 30
    let rate = now.rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    return VStack(spacing: WatchLayout.rowSpacing) {
      VStack(spacing: WatchLayout.textSpacing) {
        Text(isRemote ? "iPhone" : "Watch").font(.caption2).foregroundStyle(.tint)
        Text(title.title).font(.headline).lineLimit(1)
        Text(now.chapter.isEmpty ? title.author : now.chapter)
          .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
      }
      .accessibilityElement(children: .combine)
      HStack {
        control(skipSymbol("gobackward", back), "Back \(back) seconds") { perform(.back) }
        Spacer(minLength: 0)
        Button {
          perform(.toggle)
        } label: {
          ZStack {
            Circle().stroke(.quaternary, lineWidth: WatchLayout.ringWidth)
            Circle().trim(from: 0, to: title.duration > 0 ? title.position / title.duration : 0)
              .stroke(.tint, style: StrokeStyle(lineWidth: WatchLayout.ringWidth, lineCap: .round))
              .rotationEffect(.degrees(-90))
            Image(systemName: now.isPlaying ? "pause.fill" : "play.fill").font(.title2)
          }
          .frame(width: WatchLayout.largeControl, height: WatchLayout.largeControl)
          .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(now.isPlaying ? "Pause" : "Play")
        Spacer(minLength: 0)
        control(skipSymbol("goforward", forward), "Forward \(forward) seconds") { perform(.forward) }
      }
      HStack {
        // Krone = Lautstärke des Geräts, das gerade spielt.
        VolumeControl(origin: isRemote ? .companion : .local)
          .id(isRemote)
          .frame(width: WatchLayout.volume, height: WatchLayout.volume)
        Spacer(minLength: 0)
        Text(WatchTime.left(title)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        Spacer(minLength: 0)
        Button { perform(.nextRate) } label: { Text(verbatim: rate).font(.caption).bold() }
          .buttonStyle(.plain)
          .foregroundStyle(.tint)
          .accessibilityLabel("Speed")
          .accessibilityValue(rate)
      }
    }
    .scenePadding(.horizontal)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      WatchCover(itemId: title.itemId).opacity(WatchLayout.coverOpacity).ignoresSafeArea()
    }
  }

  private func control(_ symbol: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).font(.title3)
        .frame(width: WatchLayout.smallControl, height: WatchLayout.smallControl)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  /// Symbole mit Zahl gibt es nur für einige Sprungweiten.
  private func skipSymbol(_ name: String, _ seconds: Int) -> String {
    [5, 10, 15, 30, 45, 60, 75, 90].contains(seconds) ? "\(name).\(seconds)" : name
  }
}

private struct VolumeControl: WKInterfaceObjectRepresentable {
  let origin: WKInterfaceVolumeControl.Origin

  func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
    let control = WKInterfaceVolumeControl(origin: origin)
    // Die Krone gehört sofort der Lautstärke.
    Task { @MainActor in control.focus() }
    return control
  }

  func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {}
}
