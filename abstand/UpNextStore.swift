import Combine
import Foundation
import SwiftUI

/// Ein Titel der Warteschlange. Nur Kennung und Anzeigetext, alles andere kommt beim Start frisch dazu.
struct UpNextItem: Codable, Identifiable, Hashable {
  let itemId: String
  let episodeId: String?
  let title: String
  let author: String

  /// Gleicher Schlüssel wie `progressByItemId`.
  var id: String {
    if let episodeId, !episodeId.isEmpty { return "\(itemId)-\(episodeId)" }
    return itemId
  }

  init(itemId: String, episodeId: String?, title: String, author: String) {
    self.itemId = itemId
    self.episodeId = episodeId
    self.title = title
    self.author = author
  }

  init(book: ABSBook) {
    itemId = book.id
    episodeId = nil
    title = book.displayTitle
    author = book.displayAuthors
  }

  init(episode: ABSPodcastEpisodeListItem) {
    itemId = episode.libraryItemId
    episodeId = episode.episodeId
    title = episode.episodeTitle
    author = episode.showTitle
  }
}

/// Warteschlange „Als Nächstes“, lokal je Account. Eigenes Objekt, damit Änderungen nicht die ganze App
/// neu zeichnen.
@MainActor
final class UpNextStore: ObservableObject {
  @Published private(set) var items: [UpNextItem] = []

  private var accountKey: String?
  private var accountObservation: AnyCancellable?

  init(model: AppModel) {
    load(accountKey: model.activeAccountKey)
    // `@Published` meldet vor dem Setzen, darum der gelieferte Wert statt `model.activeAccountKey`.
    accountObservation = model.$activeAccountKey.removeDuplicates().sink { [weak self] key in
      self?.load(accountKey: key)
    }
  }

  func contains(_ item: UpNextItem) -> Bool { items.contains { $0.id == item.id } }

  func playNext(_ item: UpNextItem) { playNext([item]) }

  func append(_ item: UpNextItem) { append([item]) }

  /// Mehrere Titel in ihrer Reihenfolge an den Anfang. Schon wartende wandern mit, nie doppelt.
  func playNext(_ added: [UpNextItem]) {
    let added = Self.unique(added)
    save(added + without(added))
  }

  func append(_ added: [UpNextItem]) {
    let added = Self.unique(added)
    save(without(added) + added)
  }

  private func without(_ removed: [UpNextItem]) -> [UpNextItem] {
    let ids = Set(removed.map(\.id))
    return items.filter { !ids.contains($0.id) }
  }

  private static func unique(_ items: [UpNextItem]) -> [UpNextItem] {
    var seen = Set<String>()
    return items.filter { seen.insert($0.id).inserted }
  }

  func remove(id: String) {
    guard items.contains(where: { $0.id == id }) else { return }
    save(items.filter { $0.id != id })
  }

  func move(fromOffsets source: IndexSet, toOffset destination: Int) {
    var next = items
    next.move(fromOffsets: source, toOffset: destination)
    save(next)
  }

  func clear() { save([]) }

  // MARK: Speicher

  private static func storedLists() -> [String: [UpNextItem]] {
    guard let data = UserDefaults.standard.data(forKey: AppModel.Keys.upNext) else { return [:] }
    return (try? ABSJSON.decoder().decode([String: [UpNextItem]].self, from: data)) ?? [:]
  }

  private func load(accountKey key: String?) {
    accountKey = key
    items = key.flatMap { Self.storedLists()[$0] } ?? []
  }

  private func save(_ next: [UpNextItem]) {
    guard let accountKey else { return }
    items = next
    var lists = Self.storedLists()
    lists[accountKey] = next.isEmpty ? nil : next
    if let data = try? ABSJSON.encoder().encode(lists) {
      UserDefaults.standard.set(data, forKey: AppModel.Keys.upNext)
    }
  }

  static func removeStoredList(accountKey: String) {
    var lists = storedLists()
    guard lists.removeValue(forKey: accountKey) != nil,
      let data = try? ABSJSON.encoder().encode(lists)
    else { return }
    UserDefaults.standard.set(data, forKey: AppModel.Keys.upNext)
  }
}
