import Combine
import Foundation

extension Notification.Name {
  /// Download-Ordner fertig geschrieben oder gelöscht — z. B. für den „alle Tracks lokal“-Cache im Player.
  static let abstandDownloadFolderDidChange = Notification.Name("abstand_download_folder_did_change")
}

private struct DownloadWIP: Codable {
  var storageItemId: String
  var libraryItemId: String
  var episodeId: String?
  var completedTrackIndexes: [Int]
}

/// Aufgelöste Tracks + Session für einen Download-Lauf (einheitlich Bücher & Podcast-Folgen).
private struct DownloadTrackResolution {
  var book: ABSBook
  var tracks: [ABSAudioTrack]
  var streamSessionId: String
  var ownsPlaySession: Bool
  var serverSession: ABSPlaySession?
}

/// Wie ein Download-Lauf geendet hat.
enum DownloadOutcome {
  case finished
  /// Vom Nutzer abgebrochen — kein Fehler, keine Meldung.
  case cancelled
  /// Fertige Teile bleiben liegen, der nächste Versuch setzt dort fort.
  case interrupted(Error)
  /// Titel ist nicht (mehr) ladbar — Teile wurden gelöscht.
  case failed(Error)
}

/// Zu wenig freier Speicher (vorab geprüft oder beim Schreiben bemerkt).
struct DownloadStorageError: LocalizedError {
  /// `nil`, wenn der Platz erst beim Schreiben ausging.
  var requiredBytes: Int64?
  var availableBytes: Int64

  var errorDescription: String? {
    let free = availableBytes.formatted(.byteCount(style: .file))
    guard let requiredBytes else { return String(localized: "Not enough storage. \(free) is free.") }
    return String(localized: "Not enough storage. This download needs \(requiredBytes.formatted(.byteCount(style: .file))), \(free) is free.")
  }
}

/// Vollständige Parameter eines Download-Requests (für sequenzielle Queue-Ausführung).
private struct QueuedDownload {
  var client: ABSAPIClient
  var book: ABSBook
  var episodeId: String?
  var storageItemId: String
  var reusePlaySessionId: String?
  var reusePlaySessionTracks: [ABSAudioTrack]?
  var wifiOnly: Bool
  var completion: ((DownloadOutcome) -> Void)?
}

@MainActor
final class DownloadManager: ObservableObject {
  @Published private(set) var activeItemId: String?
  @Published private(set) var progress: Double = 0
  /// Wartende Downloads (FIFO). `activeItemId`/`progress` beschreiben weiterhin nur den aktiven Lauf.
  @Published private(set) var queuedItemIds: [String] = []
  /// Zähler abgeschlossener Downloads — Trigger für Haptik/Feedback in der UI (`sensoryFeedback`).
  @Published private(set) var completedDownloadCount: Int = 0

  private var task: Task<Void, Never>?

  private static let trackDownloadMaxAttempts = 3
  nonisolated private static let wipFilename = "download-wip.json"

  private var downloadRunId: Int = 0
  /// Interne FIFO-Queue mit allen Parametern für verzögerten Start.
  private var downloadQueue: [QueuedDownload] = []
  private var activeCompletion: ((DownloadOutcome) -> Void)?
  /// Anteil 0…1 je Track-Index des aktiven Laufs (iOS lädt zwei Dateien gleichzeitig).
  private var trackFractions: [Int: Double] = [:]

  /// Bricht den Download für `itemId` gezielt ab: entweder aus der Queue entfernen (wartet noch)
  /// oder, falls aktiv, den Lauf beenden und das nächste Queue-Element starten. Löscht keine fertigen Teile
  /// (`deleteDownload`), aber alles, was noch in der Ablage liegt.
  func cancel(itemId: String) {
    if let idx = downloadQueue.firstIndex(where: { $0.storageItemId == itemId }) {
      let entry = downloadQueue.remove(at: idx)
      queuedItemIds = downloadQueue.map(\.storageItemId)
      AudioFileDownloader.shared.cancel(storageId: itemId)
      entry.completion?(.cancelled)
      return
    }
    guard activeItemId == itemId else {
      AudioFileDownloader.shared.cancel(storageId: itemId)
      return
    }
    // Neuer Lauf-Zähler: der abgebrochene Lauf meldet sich nicht mehr zu Wort.
    downloadRunId += 1
    let completion = activeCompletion
    activeCompletion = nil
    task?.cancel()
    task = nil
    activeItemId = nil
    progress = 0
    AudioFileDownloader.shared.cancel(storageId: itemId)
    completion?(.cancelled)
    startNextQueuedDownload()
  }

  /// Wurzel `…/Downloads` (ohne Item-ID).
  private func downloadsRootURL() throws -> URL {
    let base = URL.documentsDirectory
    return base.appendingPathComponent("Downloads", isDirectory: true)
  }

  private func setExcludedFromBackup(_ url: URL) {
    var u = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? u.setResourceValues(values)
  }

  func downloadFolder(for itemId: String) throws -> URL {
    let root = try downloadsRootURL()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    setExcludedFromBackup(root)
    let dir = root.appendingPathComponent(itemId, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    setExcludedFromBackup(dir)
    return dir
  }

  /// Entfernt den kompletten Download-Ordner inkl. partieller Tracks und `download-wip.json`.
  /// Bei einem Fehlschlag nur, wenn der Titel endgültig nicht ladbar ist (`isFinalDownloadError`) — sonst
  /// bleiben fertige Tracks + WIP liegen, damit der nächste Versuch dort weitermacht.
  func deleteDownload(itemId: String) {
    guard let root = try? downloadsRootURL() else { return }
    let url = root.appendingPathComponent(itemId, isDirectory: true)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try? FileManager.default.removeItem(at: url)
    NotificationCenter.default.post(name: .abstandDownloadFolderDidChange, object: nil)
  }

  /// Endgültig: kein Recht, gelöscht oder ohne Audiodateien. Alles andere (Netz, 5xx, abgelaufene
  /// Anmeldung, voller Speicher) lässt sich später fortsetzen.
  nonisolated static func isFinalDownloadError(_ error: Error) -> Bool {
    if case ABSAPIError.httpStatus(let code, _) = error { return [403, 404, 410].contains(code) }
    return error is ABSPlaybackError
  }

  /// Lohnt ein sofortiger neuer Versuch? Nicht bei endgültigen Fehlern, 401 oder vollem Speicher.
  nonisolated static func isWorthRetrying(_ error: Error) -> Bool {
    if isFinalDownloadError(error) || error is DownloadStorageError || error is CancellationError { return false }
    if case ABSAPIError.unauthorized = error { return false }
    if let urlError = error as? URLError {
      return ![.cancelled, .notConnectedToInternet, .dataNotAllowed, .serverCertificateUntrusted]
        .contains(urlError.code)
    }
    return true
  }

  nonisolated static func freeStorageBytes() -> Int64 {
    let values = try? URL.documentsDirectory.resourceValues(
      forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage ?? .max
  }

  /// „Kein Platz“ kommt je nach Schicht als POSIX-, Cocoa- oder URL-Fehler an.
  nonisolated static func storageErrorIfDiskFull(_ error: Error) -> Error {
    if error is DownloadStorageError { return error }
    var current: NSError? = error as NSError
    while let e = current {
      let full =
        (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC))
        || (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError)
        || (e.domain == NSURLErrorDomain && e.code == NSURLErrorCannotWriteToFile)
      if full { return DownloadStorageError(requiredBytes: nil, availableBytes: freeStorageBytes()) }
      current = e.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return error
  }

  private func wipURL(in folder: URL) -> URL {
    folder.appendingPathComponent(Self.wipFilename)
  }

  private func loadWIP(folder: URL, storageId: String, episodeId: String?) -> DownloadWIP? {
    let url = wipURL(in: folder)
    guard let data = try? Data(contentsOf: url) else { return nil }
    guard let wip = try? ABSJSON.decoder().decode(DownloadWIP.self, from: data) else { return nil }
    guard wip.storageItemId == storageId else { return nil }
    let wEp = wip.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let eEp = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if wEp != eEp { return nil }
    return wip
  }

  private func saveWIP(_ wip: DownloadWIP, folder: URL) throws {
    let data = try ABSJSON.encoder().encode(wip)
    try data.write(to: wipURL(in: folder), options: .atomic)
  }

  /// Lauf abschließen — nur, wenn `runId` noch der aktuelle ist (sonst wurde inzwischen abgebrochen).
  private func finishRunIfCurrent(_ runId: Int, itemId: String, outcome: DownloadOutcome) {
    guard runId == downloadRunId else { return }
    let completion = activeCompletion
    activeCompletion = nil
    activeItemId = nil
    AudioFileDownloader.shared.setProgressHandler(storageId: itemId, nil)
    switch outcome {
    case .finished:
      progress = 1
      completedDownloadCount &+= 1
      AudioFileDownloader.shared.removeStaging(storageId: itemId)
      NotificationCenter.default.post(name: .abstandDownloadFolderDidChange, object: nil)
    case .failed, .cancelled:
      progress = 0
      AudioFileDownloader.shared.cancel(storageId: itemId)
      deleteDownload(itemId: itemId)
    case .interrupted:
      progress = 0
    }
    completion?(outcome)
    startNextQueuedDownload()
  }

  /// Startet den nächsten wartenden Download (FIFO), sofern keiner aktiv läuft.
  /// Wird nach jedem Completion-Pfad aufgerufen — auch nach gezieltem `cancel(itemId:)`.
  private func startNextQueuedDownload() {
    guard activeItemId == nil, !downloadQueue.isEmpty else { return }
    let entry = downloadQueue.removeFirst()
    queuedItemIds = downloadQueue.map(\.storageItemId)
    runDownload(entry)
  }

  private static func sortedCatalogTracks(from book: ABSBook) -> [ABSAudioTrack] {
    (book.media.tracks ?? []).sorted { $0.index < $1.index }
  }

  private static func allTracksHaveDirectIno(_ tracks: [ABSAudioTrack]) -> Bool {
    !tracks.isEmpty
      && tracks.allSatisfy {
        !($0.ino ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
  }

  /// Einheitliche Track-Quelle (vgl. Absorb: Play-Session; Bücher optional direkt per `ino`).
  private func resolveDownloadTracks(
    client: ABSAPIClient,
    book: ABSBook,
    episodeId: String?,
    reusePlaySessionId: String?,
    reusePlaySessionTracks: [ABSAudioTrack]?
  ) async throws -> DownloadTrackResolution {
    let trimmedEp = episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedEp: String? = trimmedEp.isEmpty ? nil : trimmedEp
    let isPodcastEpisode = resolvedEp != nil

    var workingBook = book
    var sorted = Self.sortedCatalogTracks(from: workingBook)

    let reuseSid = reusePlaySessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasReuse = !(reuseSid ?? "").isEmpty

    if hasReuse {
      let reused = (reusePlaySessionTracks ?? []).sorted { $0.index < $1.index }
      if !reused.isEmpty {
        return DownloadTrackResolution(
          book: workingBook,
          tracks: reused,
          streamSessionId: reuseSid!,
          ownsPlaySession: false,
          serverSession: nil
        )
      }
      // Parallele Session ohne Track-Liste: bei Podcast kein zweites `POST …/play`.
      if isPodcastEpisode {
        throw ABSPlaybackError.noTracks
      }
    }

    if !isPodcastEpisode, sorted.isEmpty {
      let expanded = try await client.item(id: workingBook.id, expanded: true)
      workingBook = expanded
      sorted = Self.sortedCatalogTracks(from: workingBook)
    }

    if isPodcastEpisode {
      let session = try await client.startPlaySession(
        itemId: workingBook.id,
        episodeId: resolvedEp,
        deviceId: PlaybackController.stableDeviceId(),
        appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
      )
      let sessionTracks = (session.audioTracks ?? []).sorted { $0.index < $1.index }
      guard !sessionTracks.isEmpty else { throw ABSPlaybackError.noTracks }
      return DownloadTrackResolution(
        book: workingBook,
        tracks: sessionTracks,
        streamSessionId: session.id,
        ownsPlaySession: true,
        serverSession: session
      )
    }

    if Self.allTracksHaveDirectIno(sorted) {
      return DownloadTrackResolution(
        book: workingBook,
        tracks: sorted,
        streamSessionId: "",
        ownsPlaySession: false,
        serverSession: nil
      )
    }

    let session = try await client.startPlaySession(
      itemId: workingBook.id,
      episodeId: nil,
      deviceId: PlaybackController.stableDeviceId(),
      appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    )
    let sessionTracks = (session.audioTracks ?? []).sorted { $0.index < $1.index }
    let tracks = !sessionTracks.isEmpty ? sessionTracks : sorted
    guard !tracks.isEmpty else { throw ABSPlaybackError.noTracks }
    return DownloadTrackResolution(
      book: workingBook,
      tracks: tracks,
      streamSessionId: session.id,
      ownsPlaySession: true,
      serverSession: session
    )
  }

  func startDownload(
    client: ABSAPIClient,
    book: ABSBook,
    episodeId: String? = nil,
    storageItemId: String? = nil,
    reusePlaySessionId: String? = nil,
    reusePlaySessionTracks: [ABSAudioTrack]? = nil,
    wifiOnly: Bool = false,
    completion: ((DownloadOutcome) -> Void)? = nil
  ) {
    let id = storageItemId ?? book.id
    // Bereits aktiv oder wartend → idempotentes No-Op (kein Doppel-Enqueue, kein EPIPE-Risiko).
    if activeItemId == id || queuedItemIds.contains(id) {
      return
    }
    let entry = QueuedDownload(
      client: client,
      book: book,
      episodeId: episodeId,
      storageItemId: id,
      reusePlaySessionId: reusePlaySessionId,
      reusePlaySessionTracks: reusePlaySessionTracks,
      wifiOnly: wifiOnly,
      completion: completion
    )
    // Wenn gerade ein Download läuft → an Queue anhängen, späterer Start via `startNextQueuedDownload`.
    if activeItemId != nil {
      downloadQueue.append(entry)
      queuedItemIds = downloadQueue.map(\.storageItemId)
      return
    }
    runDownload(entry)
  }

  /// Eine Datei holen: hängt sich an den laufenden Hintergrund-Task oder startet neu. Nach 401 einmal
  /// das Token erneuern, vorübergehende Fehler bis zu dreimal versuchen.
  private func fetchTrack(
    _ key: AudioFileDownloader.TrackKey, url: URL, client: ABSAPIClient, expectedBytes: Int64?, wifiOnly: Bool
  ) async throws -> AudioFileDownloader.StagedFile {
    var attempt = 0
    var didRenew = false
    while true {
      try Task.checkCancellation()
      let (request, bearer) = await client.audioDownloadRequest(for: url, wifiOnly: wifiOnly)
      do {
        return try await AudioFileDownloader.shared.file(
          for: key, request: request, expectedBytes: expectedBytes)
      } catch ABSAPIError.unauthorized(let body) {
        // Der Task kann noch mit einem älteren Token gestartet worden sein — einmal frisch versuchen.
        guard !didRenew, await client.renewAfterDownloadUnauthorized(sentBearer: bearer) else {
          throw ABSAPIError.unauthorized(body)
        }
        didRenew = true
      } catch {
        attempt += 1
        guard attempt < Self.trackDownloadMaxAttempts, Self.isWorthRetrying(Self.storageErrorIfDiskFull(error))
        else { throw error }
        try await Task.sleep(for: .seconds(2 * attempt))
      }
    }
  }

  /// Führt einen einzelnen Download-Lauf aus (aus `startDownload` oder `startNextQueuedDownload`).
  private func runDownload(_ entry: QueuedDownload) {
    downloadRunId += 1
    let runId = downloadRunId
    let id = entry.storageItemId
    let client = entry.client
    let book = entry.book
    activeItemId = id
    activeCompletion = entry.completion
    progress = 0
    trackFractions = [:]
    let trimmedEp = entry.episodeId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedEp: String? = trimmedEp.isEmpty ? nil : trimmedEp
    let reuseSid: String? = {
      guard let r = entry.reusePlaySessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty else {
        return nil
      }
      return r
    }()

    task = Task { @MainActor in
      var ownsPlaySession = false
      var streamSessionId = ""
      do {
        // Disk-I/O off-Main — nur Ergebnis zurück auf MainActor.
        let prepared = try await Task.detached(priority: .utility) { [id, resolvedEp] in
            let fm = FileManager.default
            let base = URL.documentsDirectory
            let root = base.appendingPathComponent("Downloads", isDirectory: true)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var rootURL = root
            var rootValues = URLResourceValues()
            rootValues.isExcludedFromBackup = true
            try? rootURL.setResourceValues(rootValues)
            let itemDir = root.appendingPathComponent(id, isDirectory: true)
            var resume = Set<Int>()
            if fm.fileExists(atPath: itemDir.path),
              ABSDownloadManifest.load(from: itemDir) == nil
            {
              let wipURL = itemDir.appendingPathComponent(DownloadManager.wipFilename)
              if let data = try? Data(contentsOf: wipURL),
                let wip = try? ABSJSON.decoder().decode(DownloadWIP.self, from: data),
                wip.storageItemId == id,
                (wip.episodeId ?? "") == (resolvedEp ?? ""),
                !wip.completedTrackIndexes.isEmpty
              {
                resume = Set(wip.completedTrackIndexes)
              } else {
                try fm.removeItem(at: itemDir)
              }
            } else if fm.fileExists(atPath: itemDir.path) {
              try fm.removeItem(at: itemDir)
            }
            try fm.createDirectory(at: itemDir, withIntermediateDirectories: true)
            var itemURL = itemDir
            var itemValues = URLResourceValues()
            itemValues.isExcludedFromBackup = true
            try? itemURL.setResourceValues(itemValues)
            return (itemDir, resume)
          }.value
        let folder = prepared.0
        var resumeCompleted = prepared.1

        let resolved = try await resolveDownloadTracks(
          client: client,
          book: book,
          episodeId: resolvedEp,
          reusePlaySessionId: reuseSid,
          reusePlaySessionTracks: entry.reusePlaySessionTracks
        )
        let downloadBook = resolved.book
        let sorted = resolved.tracks
        streamSessionId = resolved.streamSessionId
        ownsPlaySession = resolved.ownsPlaySession
        let serverSession = resolved.serverSession

        let weights: [Double] = sorted.map { tr in
          let d = tr.duration
          if d.isFinite, d > 0 { return max(d, 30) }
          return 300
        }
        let sumW = max(weights.reduce(0, +), 1)
        // Fertige Teile zählen voll, laufende anteilig.
        for tr in sorted where resumeCompleted.contains(tr.index) { trackFractions[tr.index] = 1 }
        let updateProgress = { @MainActor in
          var done: Double = 0
          for (i, tr) in sorted.enumerated() { done += weights[i] * (self.trackFractions[tr.index] ?? 0) }
          self.progress = min(1, done / sumW)
        }
        updateProgress()

        var savedAudioExtension: String?
        var wip = DownloadWIP(
          storageItemId: id,
          libraryItemId: downloadBook.id,
          episodeId: resolvedEp,
          completedTrackIndexes: Array(resumeCompleted).sorted()
        )

        let pending = sorted.filter { !resumeCompleted.contains($0.index) }
        let downloader = AudioFileDownloader.shared
        try Self.checkFreeStorage(for: pending, storageId: id)

        var urls: [Int: URL] = [:]
        for tr in pending {
          if let ino = tr.ino, !ino.isEmpty {
            urls[tr.index] = try await client.itemFileDownloadURL(itemId: downloadBook.id, ino: ino)
          } else {
            guard !streamSessionId.isEmpty else { throw ABSPlaybackError.noTracks }
            urls[tr.index] = try await client.publicStreamURL(sessionId: streamSessionId, trackIndex: tr.index)
          }
        }

        downloader.setProgressHandler(storageId: id) { trackIndex, fraction in
          Task { @MainActor in
            // Verspätete Meldungen eines abgebrochenen Laufs oder fertigen Tracks zählen nicht.
            guard runId == self.downloadRunId, self.activeItemId == id,
              (self.trackFractions[trackIndex] ?? 0) < 1
            else { return }
            self.trackFractions[trackIndex] = min(fraction, 0.999)
            updateProgress()
          }
        }

        // Alles sofort einreihen, damit iOS auch bei pausierter App den ganzen Titel lädt.
        var items: [(key: AudioFileDownloader.TrackKey, request: URLRequest, expectedBytes: Int64?)] = []
        for tr in pending {
          guard let url = urls[tr.index] else { continue }
          let request = await client.audioDownloadRequest(for: url, wifiOnly: entry.wifiOnly).request
          items.append((.init(storageId: id, trackIndex: tr.index), request, tr.byteCount))
        }
        try Task.checkCancellation()
        await downloader.enqueue(items)

        for tr in pending {
          try Task.checkCancellation()
          guard let url = urls[tr.index] else { continue }
          let key = AudioFileDownloader.TrackKey(storageId: id, trackIndex: tr.index)
          let staged = try await fetchTrack(
            key, url: url, client: client, expectedBytes: tr.byteCount, wifiOnly: entry.wifiOnly)
          try Task.checkCancellation()
          let ext = ABSAPIClient.pickAudioFileExtension(mimeType: staged.mimeType, fileURL: staged.url)
          let stem = (PlaybackController.trackFilename(index: tr.index) as NSString).deletingPathExtension
          let finalURL = folder.appendingPathComponent("\(stem).\(ext)")
          if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
          }
          try FileManager.default.moveItem(at: staged.url, to: finalURL)
          downloader.clearStaging(for: key)
          if savedAudioExtension == nil { savedAudioExtension = ext }
          trackFractions[tr.index] = 1
          updateProgress()
          resumeCompleted.insert(tr.index)
          wip.completedTrackIndexes = Array(resumeCompleted).sorted()
          try? saveWIP(wip, folder: folder)
        }

        if savedAudioExtension == nil, let first = sorted.first,
          let u = PlaybackController.resolvedLocalTrackURL(root: folder, trackIndex: first.index, manifest: nil)
        {
          let ext = u.pathExtension.lowercased()
          if !ext.isEmpty { savedAudioExtension = ext }
        }

        let totalDur: Double?
        if let s = serverSession, s.duration > 0 {
          totalDur = s.duration
        } else if let d = downloadBook.media.duration, d > 0 {
          totalDur = d
        } else {
          totalDur = nil
        }
        let chapterSource: [ABSChapter]? = {
          if let ch = downloadBook.media.chapters, !ch.isEmpty { return ch }
          if let ch = serverSession?.chapters, !ch.isEmpty { return ch }
          if let ch = serverSession?.libraryItem.media.chapters, !ch.isEmpty { return ch }
          return nil
        }()
        await SubtitleSource.download(
          client: client, book: downloadBook, episodeId: resolvedEp, tracks: sorted, folder: folder)
        try Task.checkCancellation()
        let manifest = ABSDownloadManifest(
          format: 1,
          libraryItemId: downloadBook.id,
          episodeId: resolvedEp,
          libraryId: downloadBook.libraryId,
          displayTitle: downloadBook.displayTitle,
          displayAuthor: downloadBook.displayAuthors,
          playSessionId: streamSessionId,
          savedAtEpoch: Date().timeIntervalSince1970,
          audioFileExtension: savedAudioExtension,
          totalDuration: totalDur,
          tracks: sorted.map { tr in
            ABSDownloadManifest.Track(
              index: tr.index,
              startOffset: tr.startOffset,
              duration: tr.duration,
              title: tr.title
            )
          },
          chapters: chapterSource?.map { ABSDownloadManifest.Chapter($0) }
        )
        try manifest.write(to: folder)
        try? FileManager.default.removeItem(at: wipURL(in: folder))
        if ownsPlaySession {
          try? await client.closePlaySession(sessionId: streamSessionId)
        }
        finishRunIfCurrent(runId, itemId: id, outcome: .finished)
      } catch {
        if ownsPlaySession, !streamSessionId.isEmpty {
          try? await client.closePlaySession(sessionId: streamSessionId)
        }
        let cause = Self.storageErrorIfDiskFull(error)
        finishRunIfCurrent(
          runId, itemId: id,
          outcome: Self.isFinalDownloadError(cause) ? .failed(cause) : .interrupted(cause))
      }
    }
  }

  /// Vor dem ersten Byte: Passen alle noch fehlenden Dateien? Ohne Größenangaben vom Server keine Prüfung.
  private static func checkFreeStorage(for tracks: [ABSAudioTrack], storageId: String) throws {
    let required = tracks.reduce(Int64(0)) { sum, tr in
      let staged = AudioFileDownloader.shared.stagedFile(for: .init(storageId: storageId, trackIndex: tr.index))
      return staged == nil ? sum + (tr.byteCount ?? 0) : sum
    }
    let free = freeStorageBytes()
    if required > free { throw DownloadStorageError(requiredBytes: required, availableBytes: free) }
  }
}
