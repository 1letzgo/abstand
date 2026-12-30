import AppIntents
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Timeline

struct ContinueListeningEntry: TimelineEntry {
  let date: Date
  let snapshot: ContinueWidgetSnapshot
}

/// Die App stößt jede Änderung selbst an (`WidgetCenter.reloadTimelines`), hier reicht der Ist-Stand.
struct ContinueListeningProvider: TimelineProvider {
  func placeholder(in context: Context) -> ContinueListeningEntry {
    ContinueListeningEntry(date: .now, snapshot: .preview)
  }

  func getSnapshot(in context: Context, completion: @escaping (ContinueListeningEntry) -> Void) {
    let stored = ContinueWidgetStore.load()
    completion(
      ContinueListeningEntry(
        date: .now, snapshot: context.isPreview && stored.items.isEmpty ? .preview : stored))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<ContinueListeningEntry>) -> Void) {
    completion(
      Timeline(entries: [ContinueListeningEntry(date: .now, snapshot: ContinueWidgetStore.load())], policy: .never))
  }
}

extension ContinueWidgetSnapshot {
  /// Beispiel für die Widget-Galerie.
  static let preview = ContinueWidgetSnapshot(items: [
    ContinueWidgetItem(
      itemId: "preview", title: "Moby-Dick", author: "Herman Melville", progress: 0.4,
      remainingSeconds: 5 * 3600)
  ])
}

// MARK: - Widget

struct ContinueListeningWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: ContinueWidgetStore.widgetKind, provider: ContinueListeningProvider()) { entry in
      ContinueListeningWidgetView(snapshot: entry.snapshot)
    }
    .configurationDisplayName("Continue listening")
    .description("Picks up where you left off.")
    .supportedFamilies([
      .systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline,
    ])
  }
}

/// Maße (Werte wie `AppTheme.Layout`, das hier nicht erreichbar ist).
private enum ContinueWidgetMetrics {
  static let tightSpacing: CGFloat = 2
  static let stackSpacing: CGFloat = 6
  static let rowSpacing: CGFloat = 12
  static let coverRadius: CGFloat = 6
  static let smallCover: CGFloat = 64
  static let mediumMainCover: CGFloat = 96
  static let playButton: CGFloat = 36
  static let progressHeight: CGFloat = 4
  static let minimumScale: CGFloat = 0.8
  static let coverSymbolScale: CGFloat = 0.4
}

private struct ContinueListeningWidgetView: View {
  @Environment(\.widgetFamily) private var family
  @Environment(\.colorScheme) private var colorScheme

  let snapshot: ContinueWidgetSnapshot

  private var palette: SleepActivityPalette { .palette(for: colorScheme) }
  private var item: ContinueWidgetItem? { snapshot.items.first }

  var body: some View {
    content
      .containerBackground(for: .widget) {
        if family == .systemSmall || family == .systemMedium { palette.background }
      }
  }

  @ViewBuilder
  private var content: some View {
    switch family {
    case .accessoryCircular: circular
    case .accessoryRectangular: rectangular
    case .accessoryInline: inline
    case .systemMedium: medium
    default: small
    }
  }

  // MARK: Homescreen

  @ViewBuilder
  private var small: some View {
    if let item {
      VStack(alignment: .leading, spacing: ContinueWidgetMetrics.stackSpacing) {
        HStack(alignment: .top) {
          ContinueWidgetCover(item: item, size: ContinueWidgetMetrics.smallCover, palette: palette)
          Spacer(minLength: 0)
          playButton(item)
        }
        Spacer(minLength: 0)
        titles(item, lines: 2)
        ContinueWidgetProgressBar(value: item.progress, palette: palette)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    } else {
      emptyState
    }
  }

  @ViewBuilder
  private var medium: some View {
    if let item {
      HStack(spacing: ContinueWidgetMetrics.rowSpacing) {
        ContinueWidgetCover(item: item, size: ContinueWidgetMetrics.mediumMainCover, palette: palette)
        VStack(alignment: .leading, spacing: ContinueWidgetMetrics.stackSpacing) {
          titles(item, lines: 2)
          remaining(item)
            .font(.caption2)
            .foregroundStyle(palette.textSecondary)
          Spacer(minLength: 0)
          HStack(spacing: ContinueWidgetMetrics.rowSpacing) {
            ContinueWidgetProgressBar(value: item.progress, palette: palette)
            playButton(item)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      emptyState
    }
  }

  private var emptyState: some View {
    VStack(alignment: .leading, spacing: ContinueWidgetMetrics.stackSpacing) {
      Image(systemName: "headphones")
        .font(.title2)
        .foregroundStyle(palette.accent)
        .accessibilityHidden(true)
      Spacer(minLength: 0)
      Text("Nothing in progress")
        .font(.headline)
        .foregroundStyle(palette.textPrimary)
      Text("Start a title in abstand.")
        .font(.caption)
        .foregroundStyle(palette.textSecondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func titles(_ item: ContinueWidgetItem, lines: Int) -> some View {
    VStack(alignment: .leading, spacing: ContinueWidgetMetrics.tightSpacing) {
      Text(verbatim: item.title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(palette.textPrimary)
        .lineLimit(lines)
        .minimumScaleFactor(ContinueWidgetMetrics.minimumScale)
      if !item.author.isEmpty {
        Text(verbatim: item.author)
          .font(.caption)
          .foregroundStyle(palette.textSecondary)
          .lineLimit(1)
      }
    }
  }

  private func playButton(_ item: ContinueWidgetItem) -> some View {
    let isPlaying = snapshot.playingId == item.id
    return Button(intent: ToggleWidgetTitleIntent(itemId: item.itemId, episodeId: item.episodeId)) {
      Image(systemName: isPlaying ? "pause.fill" : "play.fill")
        .font(.callout.weight(.semibold))
        .foregroundStyle(palette.background)
        .frame(width: ContinueWidgetMetrics.playButton, height: ContinueWidgetMetrics.playButton)
        .background(palette.accent, in: Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(isPlaying ? Text("Pause") : Text("Play"))
  }

  private func remaining(_ item: ContinueWidgetItem) -> Text {
    let time = Duration.seconds(max(60, item.remainingSeconds))
      .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    return Text("\(time) left")
  }

  // MARK: Sperrbildschirm

  private var circular: some View {
    Gauge(value: item?.progress ?? 0) {
      Image(systemName: "headphones")
    } currentValueLabel: {
      Image(systemName: "headphones")
    }
    .gaugeStyle(.accessoryCircularCapacity)
    .widgetAccentable()
    .accessibilityLabel(item.map { Text(verbatim: $0.title) } ?? Text("Nothing in progress"))
  }

  @ViewBuilder
  private var rectangular: some View {
    if let item {
      VStack(alignment: .leading, spacing: ContinueWidgetMetrics.tightSpacing) {
        Text(verbatim: item.title)
          .font(.headline)
          .lineLimit(1)
          .widgetAccentable()
        remaining(item)
          .font(.caption)
          .foregroundStyle(.secondary)
        ProgressView(value: item.progress)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      Label("Nothing in progress", systemImage: "headphones")
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder
  private var inline: some View {
    if let item {
      Label { Text(verbatim: item.title) } icon: { Image(systemName: "headphones") }
    } else {
      Label("Nothing in progress", systemImage: "headphones")
    }
  }
}

private struct ContinueWidgetProgressBar: View {
  let value: Double
  let palette: SleepActivityPalette

  var body: some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(palette.progressTrack)
        Capsule().fill(palette.accent)
          .frame(width: proxy.size.width * min(1, max(0, value)))
          .widgetAccentable()
      }
    }
    .frame(height: ContinueWidgetMetrics.progressHeight)
    .accessibilityElement()
    .accessibilityLabel("Progress")
    .accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
  }
}

private struct ContinueWidgetCover: View {
  let item: ContinueWidgetItem
  let size: CGFloat
  let palette: SleepActivityPalette

  var body: some View {
    Group {
      if let url = ContinueWidgetStore.coverURL(item.coverFile), let image = UIImage(contentsOfFile: url.path) {
        Image(uiImage: image)
          .resizable()
          .widgetAccentedRenderingMode(.desaturated)
          .scaledToFill()
      } else {
        palette.progressTrack
          .overlay {
            Image(systemName: "book.closed.fill")
              .font(.system(size: size * ContinueWidgetMetrics.coverSymbolScale))
              .foregroundStyle(palette.textSecondary)
          }
      }
    }
    .frame(width: size, height: size)
    .clipShape(.rect(cornerRadius: ContinueWidgetMetrics.coverRadius, style: .continuous))
    .accessibilityHidden(true)
  }
}
