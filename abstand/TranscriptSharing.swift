import Foundation

// Fertige Transkripte als Untertitel-Datei neben die Audiodatei auf den Server legen (nur mit Schalter und
// Server-Rechten) und dort vorhandene Dateien in den Download holen. So wird jedes Hörbuch nur einmal erkannt.

// MARK: - Datei schreiben

nonisolated enum SubtitleWriter {
  /// Neue Zeile nach einem Satz ab so vielen Wörtern, spätestens nach `maxWords` oder `maxSeconds`.
  private static let sentenceWords = 5
  private static let maxWords = 14
  private static let maxSeconds = 8.0
  /// Eine Sprechpause beendet die Zeile. Nur so bleibt in der Datei das Ende des Worts davor erhalten.
  private static let pauseSeconds = 0.6

  /// VTT mit Zeitmarke vor jedem Wort (`<hh:mm:ss.mmm>`) — `SubtitleParser` liest die Wortzeiten zurück.
  static func vtt(from words: [PlayerTranscriptTrackCache.Word]) -> Data {
    var output = "WEBVTT\n"
    for line in lines(of: words) {
      let start = milliseconds(line[0].s)
      let end = max(milliseconds(line.map(\.e).max() ?? 0), milliseconds(line[line.count - 1].s) + 1, start + 1)
      output += "\n\(stamp(start)) --> \(stamp(end))\n"
      var last = start
      for (index, word) in line.enumerated() {
        if index > 0 {
          last = max(milliseconds(word.s), last)
          output += " <\(stamp(last))>"
        }
        output += escaped(word.t)
      }
      output += "\n"
    }
    return Data(output.utf8)
  }

  private static func lines(of words: [PlayerTranscriptTrackCache.Word]) -> [[PlayerTranscriptTrackCache.Word]] {
    var lines: [[PlayerTranscriptTrackCache.Word]] = []
    var current: [PlayerTranscriptTrackCache.Word] = []
    for word in words where !word.t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      if let first = current.first, let last = current.last {
        let endsSentence = last.t.trimmingCharacters(in: .whitespacesAndNewlines).last.map { ".!?…".contains($0) } ?? false
        if current.count >= maxWords || word.e - first.s > maxSeconds || word.s - last.e > pauseSeconds
          || (endsSentence && current.count >= sentenceWords)
        {
          lines.append(current)
          current = []
        }
      }
      current.append(word)
    }
    if !current.isEmpty { lines.append(current) }
    return lines
  }

  private static func milliseconds(_ seconds: Double) -> Int { Int((max(0, seconds) * 1000).rounded()) }

  private static func stamp(_ ms: Int) -> String {
    String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
  }

  private static func escaped(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }
}

// MARK: - Ziel auf dem Server

/// Was `GET /api/items/:id` über den Ablageort sagt (nicht in `ABSBook`, nur hier gebraucht).
nonisolated struct ServerItemLocation: Decodable, Sendable {
  let libraryId: String
  let folderId: String
  let path: String
  let relPath: String
  let isFile: Bool
  let mediaType: String?
}

/// `POST /api/upload` kennt keinen Titel, sondern baut den Zielordner aus Autor/Serie/Titel. Bestehende Ordner
/// trifft man nur, wenn ihr Pfad aus höchstens drei Teilen besteht und jeder die Bereinigung des Servers
/// (`sanitizeFilename`) unverändert übersteht. Sonst entstünde ein neuer Ordner — dann lieber nichts hochladen.
nonisolated struct SubtitleUploadTarget: Equatable, Sendable {
  let libraryId: String
  let folderId: String
  /// Absoluter Pfad des Bibliotheksordners und Pfad des Titels darin.
  let folderPath: String
  let itemPath: String
  let author: String?
  let series: String?
  let title: String

  init?(_ location: ServerItemLocation) {
    guard !location.isFile, location.mediaType == "book", location.path.hasSuffix("/" + location.relPath) else { return nil }
    let parts = location.relPath.components(separatedBy: "/")
    guard (1...3).contains(parts.count), parts.allSatisfy(Self.survivesSanitizing) else { return nil }
    let folder = String(location.path.dropLast(location.relPath.count + 1))
    guard !folder.isEmpty else { return nil }
    libraryId = location.libraryId
    folderId = location.folderId
    folderPath = folder
    itemPath = location.relPath
    title = parts[parts.count - 1]
    author = parts.count > 1 ? parts[0] : nil
    series = parts.count > 2 ? parts[1] : nil
  }

  /// Streng: lieber ein Name zu viel abgelehnt als ein falscher Ordner angelegt.
  static func survivesSanitizing(_ name: String) -> Bool {
    let scalars = name.unicodeScalars
    guard let last = scalars.last, last != ".", last != " ",
      // Der Server zählt zwei Bytes je UTF-16-Einheit und kürzt über 255.
      name.utf16.count * 2 <= 255,
      // Der Server normalisiert auf NFC; zerlegte Umlaute (NFD) ergäben einen anderen Ordner.
      name.precomposedStringWithCanonicalMapping.unicodeScalars.elementsEqual(scalars),
      !name.contains("  ")
    else { return false }
    let illegal = CharacterSet(charactersIn: "/?<>\\:*|\"")
    for scalar in scalars {
      if illegal.contains(scalar) || scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return false }
      if scalar != " ", scalar.properties.isWhitespace || scalar.value == 0xFEFF { return false }
    }
    return name.range(
      of: "^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\\..*)?$", options: [.regularExpression, .caseInsensitive]) == nil
  }
}

/// Dateiname `<Audiodatei>.<Sprache>.vtt`.
nonisolated enum SubtitleUploadName {
  /// `nil`, wenn die Zuordnung (`SubtitleMatcher`) die neue Datei nicht genau diesem Track gäbe — etwa bei
  /// gleichnamigen Dateien in Unterordnern (`CD1/01.mp3`, `CD2/01.mp3`).
  static func fileName(
    for audioPath: String, language: String, allAudioPaths: [String], existing: [SubtitleMatcher.Candidate]
  ) -> String? {
    let stem = ((audioPath as NSString).lastPathComponent as NSString).deletingPathExtension
    let name = "\(stem).\(language).vtt"
    guard !stem.isEmpty, SubtitleUploadTarget.survivesSanitizing(name) else { return nil }
    let probe = SubtitleMatcher.Candidate(ino: "neu", path: name, format: .vtt)
    for path in allAudioPaths {
      let hit = SubtitleMatcher.match(
        audioPath: path, candidates: existing + [probe], language: language, isOnlyAudioFile: allAudioPaths.count == 1)
      guard (hit?.ino == probe.ino) == (path == audioPath) else { return nil }
    }
    return name
  }
}

// MARK: - Abgleich

/// Abgleich je heruntergeladenem Hörbuch, angestoßen von `PlayerTranscriptPrefetcher`.
@MainActor
final class TranscriptSharing {
  struct Connection {
    let client: ABSAPIClient
    /// Schalter an und Rechte `upload` und `update` vorhanden.
    let mayUpload: Bool
    let isAdmin: Bool
  }

  /// `nil` ohne Server-Verbindung.
  var connection: (() -> Connection?)?
  /// Dateien für diesen Download geholt (Storage-ID) — der Player kennt sie noch nicht.
  var onFetched: ((String) -> Void)?

  /// Nach einem Netzfehler nicht jedes weitere Buch in dieselbe Wartezeit laufen lassen.
  private static let retrySeconds: TimeInterval = 300
  private var pausedUntil = Date.distantPast
  /// So lange gilt ein Buch als abgeglichen. Danach könnte ein anderes Gerät Dateien abgelegt haben.
  private static let settledSeconds: TimeInterval = 3600
  /// Letzter Abgleich, Schlüssel mit Upload-Erlaubnis: Schalter an → neuer Versuch.
  private var settled: [String: Date] = [:]
  /// Möglichkeiten beim letzten Abgleich — beim App-Start läuft er oft vor der Anmeldung.
  private var lastSyncMode: (connected: Bool, mayUpload: Bool)?

  private var scans: [String: Task<Void, Never>] = [:]
  private var uploadedNames: [String: Set<String>] = [:]

  /// Schalter oder Konto geändert.
  func reset() {
    scans.values.forEach { $0.cancel() }
    scans = [:]
    uploadedNames = [:]
    settled = [:]
    pausedUntil = .distantPast
  }

  /// Anmeldung bestätigt: Kann jetzt mehr als beim letzten Abgleich?
  var wouldGainFromAnotherRun: Bool {
    guard let last = lastSyncMode, let now = connection?() else { return false }
    return !last.connected || (now.mayUpload && !last.mayUpload)
  }

  /// Positionen der Tracks, die eine Untertitel-Datei im Download haben — sie brauchen keine Erkennung.
  func coveredTracks(of job: PlayerTranscriptJob) -> Set<Int> {
    guard let share = job.share else { return [] }
    return Set(
      share.serverTrackIndices.indices.filter {
        SubtitleDownloads.existing(root: share.folder, trackIndex: share.serverTrackIndices[$0]) != nil
      })
  }

  /// Holt vorhandene Dateien vom Server und legt vollständige eigene Transkripte dort ab.
  /// `locale`: Sprache der eigenen Transkripte (`nil` = nur holen). `finishedTrack`: gerade fertig geworden.
  func sync(_ job: PlayerTranscriptJob, locale: Locale?, finishedTrack: Bool = false) async {
    guard let share = job.share else { return }
    guard let connection = connection?() else {
      lastSyncMode = (false, false)
      return
    }
    lastSyncMode = (true, connection.mayUpload)
    if connection.mayUpload, connection.isAdmin, scans[share.itemId] == nil, awaitingScan.contains(share.itemId) {
      scanUntilListed(share.itemId)
    }
    guard Date() >= pausedUntil, connection.mayUpload || !finishedTrack else { return }
    let missing = Set(share.serverTrackIndices.indices).subtracting(coveredTracks(of: job))
    let key = "\(job.storageId)|\(connection.mayUpload)|\(locale?.identifier ?? "")"
    guard !missing.isEmpty, finishedTrack || settled[key].map({ Date().timeIntervalSince($0) > Self.settledSeconds }) ?? true
    else { return }
    do {
      try await sync(job, share: share, missing: missing, locale: locale, connection: connection)
      settled[key] = Date()
    } catch {
      guard !Task.isCancelled, !AbstandErrorFilter.isBenignCancellation(error) else { return }
      Self.log("\(job.storageId) failed: \(error.localizedDescription)")
      if error is URLError { pausedUntil = Date().addingTimeInterval(Self.retrySeconds) }
    }
  }

  private func sync(
    _ job: PlayerTranscriptJob, share: PlayerTranscriptJob.Share, missing: Set<Int>, locale: Locale?,
    connection: Connection
  ) async throws {
    let client = connection.client
    // Immer frisch: der gespeicherte Titel kennt Dateien anderer Geräte noch nicht.
    let data = try await client.itemResponseData(id: share.itemId, expanded: true)
    let detail = try ABSJSON.decoder().decode(ABSBook.self, from: data)
    let files = detail.libraryFiles ?? []
    let language = detail.media.metadata.language
    let serverTracks = Dictionary(
      (detail.media.tracks ?? []).map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })

    // Nur Tracks, die auf dem Server noch dieselben sind wie im Download.
    let tracks = missing.sorted().compactMap { position -> (position: Int, track: ABSAudioTrack)? in
      guard position < job.sources.count, let track = serverTracks[share.serverTrackIndices[position]],
        abs(track.duration - job.sources[position].duration) < 2
      else { return nil }
      return (position, track)
    }
    let found = SubtitleSource.sources(
      itemId: detail.id, files: files, tracks: Array(serverTracks.values), language: language, isPodcast: false)

    var open: [(position: Int, track: ABSAudioTrack)] = []
    var fetched = false
    defer { if fetched { onFetched?(job.storageId) } }
    for entry in tracks {
      guard let source = found[entry.track.index], case .server(let itemId, let ino) = source.location else {
        open.append(entry)
        continue
      }
      let file = try await client.itemFileData(itemId: itemId, ino: ino)
      try Task.checkCancellation()
      // Leere oder kaputte Datei: eigene Erkennung behalten.
      guard !SubtitleParser.cues(from: file, format: source.format).isEmpty else { continue }
      try Self.store(file, share: share, trackIndex: entry.track.index, format: source.format)
      fetched = true
      Self.log("\(job.storageId) track=\(entry.track.index) fetched from server")
    }

    guard connection.mayUpload, let locale, !open.isEmpty, let code = SubtitleMatcher.languageCode(locale.identifier(.bcp47))
    else { return }
    // Kein Transkript in einer fremden Sprache ablegen (von Hand gewählte Erkennungssprache).
    if let bookCode = SubtitleMatcher.languageCode(language), bookCode != code { return }
    guard let location = try? JSONDecoder().decode(ServerItemLocation.self, from: data),
      let target = SubtitleUploadTarget(location)
    else { return Self.log("\(job.storageId) not uploaded: folder layout not supported by the server upload") }

    func path(of track: ABSAudioTrack) -> String? {
      track.relPath ?? files.first { $0.ino == track.ino }?.metadata?.relPath
    }
    let audioPaths = serverTracks.values.compactMap(path)
    guard audioPaths.count == serverTracks.count else { return }
    var candidates = SubtitleMatcher.candidates(in: files)
    var unlisted = false
    for entry in open {
      guard let audioPath = path(of: entry.track),
        let cache = await PlayerTranscriptLibrary.cache(
          bookId: job.storageId, trackIndex: job.sources[entry.position].trackIndex, locale: locale),
        cache.isOnsetRefined,
        cache.firstUncoveredTime(from: 0, duration: job.sources[entry.position].duration) == nil
      else { continue }
      let words = cache.allWords
      guard !words.isEmpty else { continue }
      guard
        let name = SubtitleUploadName.fileName(
          for: audioPath, language: code, allAudioPaths: audioPaths, existing: candidates)
      else {
        Self.log("\(job.storageId) track=\(entry.track.index) not uploaded: file name not usable")
        continue
      }
      let vtt = await Task.detached(priority: .utility) { SubtitleWriter.vtt(from: words) }.value
      try Task.checkCancellation()
      // Ältere Server überschreiben beim Hochladen: vorher fragen, ob die Datei schon da ist (auch eine, die
      // der Server noch nicht eingelesen hat). Dann holt sie ein späterer Lauf.
      guard try await !client.fileExists(folderPath: target.folderPath, path: "\(target.itemPath)/\(name)") else {
        Self.log("\(job.storageId) track=\(entry.track.index) already on server")
        unlisted = true
        uploadedNames[share.itemId, default: []].insert(name)
        continue
      }
      do {
        try await client.uploadSubtitle(vtt, name: name, to: target)
      } catch ABSAPIError.httpStatus(409, _) {
        // Neuere Server überschreiben nicht: Ein anderes Gerät war schneller.
        continue
      }
      // Lokale Kopie = „ist auf dem Server"; das Gerät liest ab jetzt dieselbe Datei wie alle anderen.
      try Self.store(vtt, share: share, trackIndex: entry.track.index, format: .vtt)
      candidates.append(.init(ino: "neu-\(entry.track.index)", path: name, format: .vtt))
      unlisted = true
      uploadedNames[share.itemId, default: []].insert(name)
      Self.log("\(job.storageId) track=\(entry.track.index) uploaded, \(words.count) words")
    }
    if unlisted, connection.isAdmin {
      setAwaitingScan(share.itemId, true)
      scanUntilListed(share.itemId)
    }
  }

  // MARK: Einlesen auf dem Server

  /// Hochgeladen, aber vom Server noch nicht eingelesen. Gespeichert, falls die App vorher endet.
  private var awaitingScan: Set<String> {
    Set(UserDefaults.standard.stringArray(forKey: AppModel.Keys.transcriptItemsAwaitingScan) ?? [])
  }

  private func setAwaitingScan(_ itemId: String, _ awaiting: Bool) {
    var ids = awaitingScan
    if awaiting { ids.insert(itemId) } else { ids.remove(itemId) }
    UserDefaults.standard.set(ids.sorted(), forKey: AppModel.Keys.transcriptItemsAwaitingScan)
  }

  /// Der Server übersieht reine Untertitel-Dateien in seiner Ordnerüberwachung, und solange sie dort
  /// anstehen (10 s nach der letzten Änderung), überspringt sie auch das Einlesen. Also danach einlesen
  /// und nachsehen. Geht nur als Admin, sonst findet sie der nächste Bibliotheks-Scan.
  private func scanUntilListed(_ itemId: String) {
    scans[itemId]?.cancel()
    scans[itemId] = Task { [weak self] in
      for delay in [15, 30, 60] {
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, let self, let connection = self.connection?(), connection.isAdmin else { return }
        do {
          try await connection.client.scanLibraryItem(id: itemId)
          let item = try await connection.client.item(id: itemId, expanded: true)
          let names = Set((item.libraryFiles ?? []).compactMap { $0.metadata?.filename })
          guard self.uploadedNames[itemId, default: []].isSubset(of: names) else { continue }
          Self.log("\(itemId) listed by the server")
        } catch ABSAPIError.httpStatus(let status, _) where status == 403 || status == 404 {
          Self.log("\(itemId) scan refused: \(status)")
        } catch {
          continue
        }
        guard !Task.isCancelled else { return }
        self.uploadedNames[itemId] = nil
        self.setAwaitingScan(itemId, false)
        self.scans[itemId] = nil
        return
      }
      // Bleibt vorgemerkt: der nächste App-Start versucht es wieder.
    }
  }

  private static func store(
    _ data: Data, share: PlayerTranscriptJob.Share, trackIndex: Int, format: SubtitleFormat
  ) throws {
    // Download inzwischen gelöscht: seinen Ordner nicht wieder anlegen.
    guard ABSDownloadManifest.load(from: share.folder) != nil else { throw CancellationError() }
    let url = SubtitleDownloads.fileURL(root: share.folder, trackIndex: trackIndex, format: format)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }

  private static func log(_ message: String) {
    DebugLogCollector.shared.log("transcript sharing: \(message)")
  }
}
