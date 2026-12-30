import Foundation
import Observation

/// Was gerade auf die Uhr kopiert wird. Die Dateien schickt das iPhone über das System, auch wenn
/// beide Apps geschlossen sind; hier steht nur, was die Uhr noch erwartet.
@MainActor
@Observable
final class WatchCopies {
  struct Wanted: Codable, Equatable {
    var title: WatchTitle
    var failure: WatchCopyFailure?
  }

  enum Status: Equatable {
    case waiting
    case loadingOnPhone
    case copying(percent: Int)
    case failed(WatchCopyFailure)
  }

  /// So lange darf das iPhone einen Auftrag nicht mehr kennen, bis die Uhr ihn neu stellt.
  private static let orderAgainSeconds = 20.0

  private(set) var wanted: [Wanted] = [] {
    didSet { if wanted != oldValue { WatchLibrary.write(wanted, to: file) } }
  }
  private var phoneCopies: [WatchCopyState] = []

  @ObservationIgnored private let library: WatchLibrary
  @ObservationIgnored private let phone: PhoneLink
  @ObservationIgnored private var unknownSince: [String: ContinuousClock.Instant] = [:]
  /// Dateien, die vor ihrer Dateiliste angekommen sind.
  @ObservationIgnored private var early: [(info: WatchFileInfo, url: URL)] = []

  private var file: URL { library.root.appending(path: "wanted.json") }

  init(library: WatchLibrary, phone: PhoneLink) {
    self.library = library
    self.phone = phone
    wanted = WatchLibrary.read([Wanted].self, from: file) ?? []
    // Rest eines abgebrochenen Kopierens.
    for title in library.titles where !title.isComplete && !isWanted(title.key) { library.remove(title.key) }
    wanted.removeAll { library.title($0.title.key)?.isComplete == true }
  }

  func status(_ key: String) -> Status? {
    guard let entry = wanted.first(where: { $0.title.key == key }) else { return nil }
    if let failure = entry.failure { return .failed(failure) }
    let onPhone = phoneCopies.first { $0.key == key }
    if onPhone?.isLoadingOnPhone == true { return .loadingOnPhone }
    guard let stored = library.title(key) else { return .waiting }
    let total = stored.contents.tracks.reduce(0) { $0 + $1.size }
    let loaded = library.loadedTracks(stored).reduce(0) { $0 + $1.size } + (onPhone?.bytesInFlight ?? 0)
    return .copying(percent: total > 0 ? Int(min(99, loaded * 100 / total)) : 0)
  }

  func start(_ title: WatchTitle) {
    wanted.removeAll { $0.title.key == title.key }
    wanted.append(Wanted(title: title))
    order(title)
  }

  func cancel(_ key: String) {
    guard isWanted(key) else { return }
    forget(key)
    if library.title(key)?.isComplete == false { library.remove(key) }
    Task { await phone.send(.cancelCopy(key: key)) }
  }

  func fail(_ key: String, _ failure: WatchCopyFailure) {
    guard let index = wanted.firstIndex(where: { $0.title.key == key }) else { return }
    wanted[index].failure = failure
    // Nach einem Abriss bleibt das schon Kopierte für den nächsten Versuch.
    if failure != .interrupted, library.title(key)?.isComplete == false { library.remove(key) }
  }

  func receive(_ contents: WatchContents) {
    let key = contents.title.key
    guard isWanted(key) else { return }
    library.save(contents)
    let waiting = early.filter { $0.info.key == key }
    early.removeAll { $0.info.key == key }
    for entry in waiting { add(entry.info, entry.url) }
    finishIfComplete(key)
  }

  func receive(_ info: WatchFileInfo, at url: URL) {
    if isWanted(info.key), library.title(info.key) == nil {
      early.append((info, url))
    } else {
      add(info, url)
      finishIfComplete(info.key)
    }
  }

  /// Das iPhone kennt einen offenen Auftrag nicht mehr (App gelöscht, Übertragung verloren): neu stellen.
  func phoneReported(_ state: PhoneState) {
    phoneCopies = state.copies
    let known = Set(state.copies.map(\.key))
    for entry in wanted where entry.failure == nil {
      let key = entry.title.key
      if known.contains(key) {
        unknownSince[key] = nil
      } else if let since = unknownSince[key] {
        if ContinuousClock.now - since > .seconds(Self.orderAgainSeconds) { order(entry.title) }
      } else {
        unknownSince[key] = .now
      }
    }
  }

  private func isWanted(_ key: String) -> Bool { wanted.contains { $0.title.key == key } }

  private func order(_ title: WatchTitle) {
    unknownSince[title.key] = .now
    let loaded = library.title(title.key).map(library.loadedTracks) ?? []
    let order = WatchCopyOrder(title: title, freeBytes: library.freeBytes, loaded: loaded)
    Task { await phone.send(.copy(order)) }
  }

  private func add(_ info: WatchFileInfo, _ url: URL) {
    if !library.add(info, from: url) { try? FileManager.default.removeItem(at: url) }
  }

  private func finishIfComplete(_ key: String) {
    if library.title(key)?.isComplete == true { forget(key) }
  }

  private func forget(_ key: String) {
    wanted.removeAll { $0.title.key == key }
    unknownSince[key] = nil
    for entry in early where entry.info.key == key { try? FileManager.default.removeItem(at: entry.url) }
    early.removeAll { $0.info.key == key }
  }
}
