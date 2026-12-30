import SwiftUI
import UIKit

/// Aktionen für eine ganze Playlist, Sammlung oder Reihe.
extension AppModel {
  /// Nicht beendete Titel in Listenreihenfolge; sind alle beendet, die ganze Liste.
  func titlesForBulkAction(_ titles: [UpcomingTitle]) -> [UpcomingTitle] {
    let unfinished = titles.filter { !isLocallyMarkedFinished(progressKey: $0.id) }
    return unfinished.isEmpty ? titles : unfinished
  }

  /// Was „Alle herunterladen“ noch zu tun hätte. Angehaltene Downloads zählen dazu.
  func titlesToDownload(_ titles: [UpcomingTitle]) -> [UpcomingTitle] {
    titlesForBulkAction(titles).filter { title in
      let id = storageId(of: title)
      return !downloadedItemIds.contains(id) && downloads.activeItemId != id
        && !downloads.queuedItemIds.contains(id)
    }
  }

  /// Geladene und noch laufende Downloads aus der Liste.
  func titlesWithDownload(_ titles: [UpcomingTitle]) -> [UpcomingTitle] {
    let unfinished = Set(unfinishedDownloads.filter { $0.accountKey == activeAccountKey }.map(\.storageItemId))
    return titles.filter { title in
      let id = storageId(of: title)
      return downloadedItemIds.contains(id) || unfinished.contains(id)
    }
  }

  func downloadAll(_ titles: [UpcomingTitle]) {
    for title in titlesToDownload(titles) {
      switch title {
      case .book(let book): startDownload(book: book)
      case .episode(let episode): startDownloadPodcastEpisode(episode)
      }
    }
  }

  func removeDownloads(_ titles: [UpcomingTitle]) {
    // Von hinten, sonst startet beim Abbrechen des laufenden Downloads kurz der nächste aus der Liste.
    let ids = titlesWithDownload(titles).map(storageId(of:))
    for id in ids where downloads.activeItemId != id { removeLocalDownload(bookId: id) }
    for id in ids where downloads.activeItemId == id { removeLocalDownload(bookId: id) }
    refreshDownloadedShelfFromManifests()
  }

  /// Einträge für die Warteschlange, ohne den Titel, der gerade läuft.
  func upNextItems(for titles: [UpcomingTitle]) -> [UpNextItem] {
    let activeId = activeUpcomingTitle?.id
    return titlesForBulkAction(titles).filter { $0.id != activeId }.map(UpNextItem.init(title:))
  }
}

extension UpNextItem {
  init(title: UpcomingTitle) {
    switch title {
    case .book(let book): self.init(book: book)
    case .episode(let episode): self.init(episode: episode)
    }
  }
}

/// Offene Rückfrage zu einer Sammelaktion.
enum BulkDownloadPrompt {
  case download([UpcomingTitle])
  case remove([UpcomingTitle])

  var count: Int {
    switch self {
    case .download(let titles), .remove(let titles): return titles.count
    }
  }
}

/// Menüeinträge „Als Nächstes“, „Warteschlange“ und Downloads für eine ganze Liste.
struct BulkTitleMenuItems: View {
  @EnvironmentObject private var model: AppModel
  let titles: [UpcomingTitle]
  @Binding var prompt: BulkDownloadPrompt?

  var body: some View {
    let queueItems = model.upNextItems(for: titles)
    let toDownload = model.titlesToDownload(titles)
    let withDownload = model.titlesWithDownload(titles)
    if !titles.isEmpty {
      Section {
        Button {
          model.upNext.playNext(queueItems)
          UINotificationFeedbackGenerator().notificationOccurred(.success)
        } label: {
          Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .disabled(queueItems.isEmpty)
        Button {
          model.upNext.append(queueItems)
          UINotificationFeedbackGenerator().notificationOccurred(.success)
        } label: {
          Label("Add to queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
        .disabled(queueItems.isEmpty)
      } header: {
        Text("\(queueItems.count) titles")
      }
      Section {
        if !toDownload.isEmpty {
          Button {
            prompt = .download(toDownload)
          } label: {
            Label("Download all", systemImage: "arrow.down.circle")
          }
          .disabled(!model.mayUseServerNetwork || !model.isNetworkReachable)
        }
        if !withDownload.isEmpty {
          Button(role: .destructive) {
            prompt = .remove(withDownload)
          } label: {
            Label("Remove downloads", systemImage: "trash")
          }
        }
      }
    }
  }
}

extension View {
  func bulkDownloadAlert(_ prompt: Binding<BulkDownloadPrompt?>) -> some View {
    modifier(BulkDownloadAlert(prompt: prompt))
  }
}

private struct BulkDownloadAlert: ViewModifier {
  @EnvironmentObject private var model: AppModel
  @Binding var prompt: BulkDownloadPrompt?

  private var title: String {
    switch prompt {
    case .download(let titles): return String(localized: "Download \(titles.count) titles?")
    case .remove(let titles): return String(localized: "Remove \(titles.count) downloads?")
    case nil: return ""
    }
  }

  func body(content: Content) -> some View {
    content.alert(
      title, isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
      presenting: prompt
    ) { prompt in
      switch prompt {
      case .download(let titles):
        Button("Download") { model.downloadAll(titles) }
      case .remove(let titles):
        Button("Remove", role: .destructive) { model.removeDownloads(titles) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { prompt in
      switch prompt {
      case .download: Text("They load one after the other.")
      case .remove: Text("The files are removed from this device. They stay on your server.")
      }
    }
  }
}
