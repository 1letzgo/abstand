import SwiftUI

/// Einheitliche Rückfrage, bevor eine heruntergeladene Datei vom Gerät verschwindet.
extension View {
  func removeDownloadAlert(isPresented: Binding<Bool>, onRemove: @escaping () -> Void) -> some View {
    alert("Remove download?", isPresented: isPresented) {
      Button("Remove", role: .destructive, action: onRemove)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The file is removed from this device. It stays on your server.")
    }
  }
}

/// Menü eines laufenden, wartenden oder pausierten Downloads — ein Tipp allein bricht nie etwas ab.
struct DownloadProgressMenu<Label: View>: View {
  @EnvironmentObject private var model: AppModel
  let storageId: String
  @ViewBuilder let label: () -> Label

  var body: some View {
    let paused = model.pausedDownload(storageItemId: storageId)
    Menu {
      if let paused {
        Section(paused.message ?? String(localized: "Paused")) {
          Button("Resume download", systemImage: "arrow.clockwise") { model.resumeDownload(paused) }
            .disabled(!model.mayUseServerNetwork)
          cancelButton
        }
      } else {
        cancelButton
      }
    } label: {
      label()
    }
  }

  private var cancelButton: some View {
    Button("Cancel download", systemImage: "xmark", role: .destructive) {
      model.removeLocalDownload(bookId: storageId)
    }
  }
}

/// Text beim Entfernen einer Podcast-Folge: der Server löscht nur den Eintrag, nicht die Audiodatei.
enum PodcastEpisodeRemovalText {
  static func message(for title: String) -> String {
    String(localized: "“\(title)” is removed from the library. The audio file stays on your server.")
  }
}
