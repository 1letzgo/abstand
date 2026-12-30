import Foundation

// Untertitel-Dateien neben der Audiodatei (.vtt, .srt, .lrc): lesen, zuordnen und als Wörter mit
// Zeiten für den Teleprompter aufbereiten. Liegt eine passende Datei vor, ersetzt sie die eigene Texterkennung.

nonisolated enum SubtitleFormat: String, CaseIterable, Sendable {
  /// Reihenfolge = Vorrang bei mehreren passenden Dateien.
  case vtt, srt, lrc

  var priority: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

// MARK: - Zeilen lesen

nonisolated struct SubtitleCue: Equatable, Sendable {
  var start: Double
  var end: Double
  var text: String
  /// Eigene Wortzeiten der Datei (erweitertes LRC, VTT-Zeitmarken); sonst leer.
  var timedWords: [TimedWord] = []

  struct TimedWord: Equatable, Sendable {
    let start: Double
    let text: String
  }
}

nonisolated enum SubtitleParser {
  /// Längste Anzeige einer LRC-Zeile: das Format kennt kein Zeilenende.
  private static let maxLRCLineSeconds: Double = 12

  static func cues(from data: Data, format: SubtitleFormat) -> [SubtitleCue] {
    guard let text = decode(data) else { return [] }
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")
    let cues = format == .lrc ? lrcCues(lines) : blockCues(lines)
    return cues.filter { !$0.text.isEmpty && $0.end > $0.start }.sorted { $0.start < $1.start }
  }

  private static func decode(_ data: Data) -> String? {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
      return String(data: data, encoding: .utf16)
    }
    let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
    return String(data: body, encoding: .utf8) ?? String(data: body, encoding: .windowsCP1252)
  }

  /// SRT und VTT: Zeitzeile mit „-->", danach Text bis zur Leerzeile.
  private static func blockCues(_ lines: [String]) -> [SubtitleCue] {
    var cues: [SubtitleCue] = []
    var index = 0
    while index < lines.count {
      let line = lines[index]
      index += 1
      guard let arrow = line.range(of: "-->"),
        let start = seconds(String(line[..<arrow.lowerBound])),
        // Hinter der Endzeit stehen in VTT noch Positionsangaben.
        let endToken = line[arrow.upperBound...].split(whereSeparator: \.isWhitespace).first,
        let end = seconds(String(endToken))
      else { continue }
      var body: [String] = []
      while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
        body.append(lines[index])
        index += 1
      }
      let raw = body.joined(separator: " ")
      cues.append(
        SubtitleCue(
          start: start, end: end, text: plainText(raw), timedWords: timedWords(in: raw, lineStart: start)))
    }
    return cues
  }

  private static func lrcCues(_ lines: [String]) -> [SubtitleCue] {
    var starts: [(time: Double, raw: String)] = []
    var offset: Double = 0
    for line in lines {
      var rest = Substring(line.trimmingCharacters(in: .whitespaces))
      var times: [Double] = []
      while rest.first == "[", let close = rest.firstIndex(of: "]") {
        let tag = String(rest[rest.index(after: rest.startIndex)..<close])
        if let time = seconds(tag) {
          times.append(time)
        } else if tag.lowercased().hasPrefix("offset:"), let ms = Double(tag.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
          // Positiver Versatz zeigt den Text früher.
          offset = -ms / 1000
        }
        rest = rest[rest.index(after: close)...]
      }
      starts.append(contentsOf: times.map { ($0, String(rest)) })
    }
    starts.sort { $0.time < $1.time }
    return starts.enumerated().map { index, entry in
      let start = max(0, entry.time + offset)
      let next = index + 1 < starts.count ? starts[index + 1].time + offset : .infinity
      let words = timedWords(in: entry.raw, lineStart: start, offset: offset)
      return SubtitleCue(
        start: start, end: min(next, max(start, words.last?.start ?? 0) + maxLRCLineSeconds),
        text: plainText(entry.raw), timedWords: words)
    }
  }

  /// „01:02:03,450", „02:03.45", „[mm:ss]" → Sekunden.
  static func seconds(_ raw: String) -> Double? {
    let parts = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
      .split(separator: ":", omittingEmptySubsequences: false)
    guard (2...3).contains(parts.count) else { return nil }
    var total: Double = 0
    for part in parts {
      guard let first = part.first, first.isNumber, let value = Double(part) else { return nil }
      total = total * 60 + value
    }
    return total
  }

  /// Ohne `<…>`-Auszeichnung, `{\an8}`-Angaben und HTML-Zeichen.
  static func plainText(_ raw: String) -> String {
    var text = raw.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
    text = text.replacingOccurrences(of: "\\{\\\\[^}]*\\}", with: "", options: .regularExpression)
    for (entity, character) in [
      ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&lrm;", ""),
      ("&rlm;", ""), ("&amp;", "&"),
    ] {
      text = text.replacingOccurrences(of: entity, with: character)
    }
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// `<00:12.30>` vor einem Wort (erweitertes LRC und VTT).
  private static func timedWords(in raw: String, lineStart: Double, offset: Double = 0) -> [SubtitleCue.TimedWord] {
    guard raw.range(of: "<[0-9]{1,2}:[0-9]", options: .regularExpression) != nil else { return [] }
    var words: [SubtitleCue.TimedWord] = []
    var time = lineStart
    var rest = Substring(raw)
    func add(_ chunk: Substring) {
      let text = plainText(String(chunk))
      if !text.isEmpty { words.append(.init(start: time, text: text)) }
    }
    while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
      if let stamp = seconds(String(rest[rest.index(after: open)..<close])) {
        add(rest[..<open])
        time = max(0, stamp + offset)
        rest = rest[rest.index(after: close)...]
      } else {
        // Andere Auszeichnung: aus dem laufenden Text nehmen, Zeit bleibt.
        rest = rest[..<open] + rest[rest.index(after: close)...]
      }
    }
    add(rest)
    return words
  }

  // MARK: Wörter

  /// Wörter in lokaler Track-Zeit. Ohne eigene Wortzeiten verteilt sich die Zeile nach Zeichenzahl.
  static func words(from cues: [SubtitleCue]) -> [PlayerTranscriptTrackCache.Word] {
    var words: [PlayerTranscriptTrackCache.Word] = []
    for (index, cue) in cues.enumerated() {
      // Überlappende Zeilen: die nächste beginnt, bevor diese endet.
      let next = index + 1 < cues.count ? cues[index + 1].start : .infinity
      let end = next > cue.start ? min(cue.end, next) : cue.end
      if cue.timedWords.isEmpty {
        words.append(contentsOf: spread(cue.text, from: cue.start, to: end))
      } else {
        for (position, chunk) in cue.timedWords.enumerated() {
          let chunkEnd = position + 1 < cue.timedWords.count ? cue.timedWords[position + 1].start : end
          words.append(contentsOf: spread(chunk.text, from: chunk.start, to: max(chunk.start, chunkEnd)))
        }
      }
    }
    return words
  }

  private static func spread(_ text: String, from start: Double, to end: Double) -> [PlayerTranscriptTrackCache.Word] {
    let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
    // Ein Zeichen Grundgewicht je Wort, sonst bekämen kurze Wörter fast keine Zeit.
    let total = Double(tokens.reduce(0) { $0 + $1.count + 1 })
    guard total > 0 else { return [] }
    var cursor = start
    return tokens.map { token in
      let length = (end - start) * Double(token.count + 1) / total
      defer { cursor += length }
      return PlayerTranscriptTrackCache.Word(t: token, s: cursor, e: cursor + length)
    }
  }
}

// MARK: - Zuordnung

nonisolated enum SubtitleMatcher {
  struct Candidate: Sendable {
    let ino: String
    /// Pfad relativ zum Titelordner, sonst nur der Dateiname.
    let path: String
    let format: SubtitleFormat
  }

  /// Datei ohne Endung, klein geschrieben.
  private static func stem(_ path: String) -> String {
    (path as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased()
  }

  private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

  static func candidates(in files: [ABSLibraryFile]) -> [Candidate] {
    files.compactMap { file in
      guard let path = file.metadata?.relPath ?? file.metadata?.filename,
        let format = SubtitleFormat(rawValue: (path as NSString).pathExtension.lowercased())
      else { return nil }
      return Candidate(ino: file.ino, path: path, format: format)
    }
  }

  /// Gleicher Pfad, dann gleicher eindeutiger Name, dann Name mit Sprachkürzel (Buchsprache zuerst),
  /// dann irgendeine Datei, wenn es nur eine Audiodatei gibt (nie bei Podcasts).
  static func match(
    audioPath: String, candidates: [Candidate], language: String?, isOnlyAudioFile: Bool
  ) -> Candidate? {
    let ordered = candidates.sorted {
      ($0.format.priority, $0.path) < ($1.format.priority, $1.path)
    }
    let audioStem = stem(audioPath)
    let audioName = name(audioStem)
    if audioPath.contains("/"), let hit = ordered.first(where: { stem($0.path) == audioStem }) { return hit }

    let sameName = ordered.filter { name(stem($0.path)) == audioName }
    if let best = sameName.first, sameName.filter({ $0.format == best.format }).count == 1 { return best }

    let code = languageCode(language)
    let withLanguage = ordered.compactMap { candidate -> (Candidate, String)? in
      let candidateName = name(stem(candidate.path))
      guard candidateName.hasPrefix(audioName + ".") else { return nil }
      let suffix = candidateName.dropFirst(audioName.count + 1)
      guard let tag = suffix.split(separator: ".").first, let found = languageCode(String(tag)) else { return nil }
      return (candidate, found)
    }
    if let hit = withLanguage.first(where: { $0.1 == code }) ?? withLanguage.first { return hit.0 }

    return isOnlyAudioFile && sameName.isEmpty ? ordered.first : nil
  }

  /// „de", „de-DE", „ger", „German", „Deutsch" → „de".
  static func languageCode(_ raw: String?) -> String? {
    guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty
    else { return nil }
    let primary = value.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? value
    if primary.count == 2 || primary.count == 3 {
      let code = Locale.LanguageCode(primary)
      guard code.isISOLanguage else { return nil }
      return code.identifier(.alpha2) ?? primary
    }
    for locale in [Locale(identifier: "en"), Locale(identifier: "de")] {
      if let match = Locale.LanguageCode.isoLanguageCodes.first(where: {
        locale.localizedString(forLanguageCode: $0.identifier)?.lowercased() == value
      }) {
        return match.identifier(.alpha2) ?? match.identifier
      }
    }
    return nil
  }
}

// MARK: - Download-Ordner

nonisolated enum SubtitleDownloads {
  static let folderName = "subtitles"

  static func fileURL(root: URL, trackIndex: Int, format: SubtitleFormat) -> URL {
    root.appendingPathComponent(folderName, isDirectory: true)
      .appendingPathComponent("track_\(trackIndex).\(format.rawValue)")
  }

  /// `trackIndex`: Index des Servers, wie bei den Audiodateien.
  static func existing(root: URL, trackIndex: Int) -> SubtitleSource? {
    for format in SubtitleFormat.allCases {
      let url = fileURL(root: root, trackIndex: trackIndex, format: format)
      if FileManager.default.fileExists(atPath: url.path) {
        return SubtitleSource(location: .file(url), format: format)
      }
    }
    return nil
  }
}

nonisolated struct SubtitleSource: Equatable, Sendable {
  enum Location: Equatable, Sendable {
    case file(URL)
    case server(itemId: String, ino: String)
  }

  let location: Location
  let format: SubtitleFormat
}

extension SubtitleSource {
  /// Passende Dateien je Server-Track-Index. `tracks` müssen den Pfad oder Dateinamen kennen.
  nonisolated static func sources(
    itemId: String, files: [ABSLibraryFile], tracks: [ABSAudioTrack], language: String?, isPodcast: Bool
  ) -> [Int: SubtitleSource] {
    let candidates = SubtitleMatcher.candidates(in: files)
    guard !candidates.isEmpty else { return [:] }
    var found: [Int: SubtitleSource] = [:]
    for track in tracks {
      let viaIno = files.first { $0.ino == track.ino }
      guard
        let path = track.relPath ?? viaIno?.metadata?.relPath ?? viaIno?.metadata?.filename ?? track.title
      else { continue }
      if let hit = SubtitleMatcher.match(
        audioPath: path, candidates: candidates, language: language,
        isOnlyAudioFile: !isPodcast && tracks.count == 1)
      {
        found[track.index] = SubtitleSource(location: .server(itemId: itemId, ino: hit.ino), format: hit.format)
      }
    }
    return found
  }

  /// Download: Untertitel neben die Audiodateien legen. Fehlen sie, bleibt der Download trotzdem gültig.
  static func download(
    client: ABSAPIClient, book: ABSBook, episodeId: String?, tracks: [ABSAudioTrack], folder: URL
  ) async {
    guard let detail = await detailWithFiles(client: client, book: book) else { return }
    let sources = sources(
      itemId: book.id, files: detail.libraryFiles ?? [], tracks: tracks,
      language: detail.media.metadata.language, isPodcast: episodeId != nil)
    for (index, source) in sources {
      guard case .server(let itemId, let ino) = source.location,
        let data = try? await client.itemFileData(itemId: itemId, ino: ino)
      else { continue }
      let url = SubtitleDownloads.fileURL(root: folder, trackIndex: index, format: source.format)
      try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: url, options: .atomic)
    }
  }

  static func detailWithFiles(client: ABSAPIClient, book: ABSBook) async -> ABSBook? {
    // Ältere gespeicherte Titel kennen die Pfade nicht.
    if let files = book.libraryFiles, files.contains(where: { $0.metadata?.relPath != nil }) { return book }
    return try? await client.item(id: book.id, expanded: true)
  }

  func loadWords(client: ABSAPIClient?) async -> [PlayerTranscriptTrackCache.Word] {
    let data: Data?
    switch location {
    case .file(let url):
      data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
    case .server(let itemId, let ino):
      data = try? await client?.itemFileData(itemId: itemId, ino: ino)
    }
    guard let data else { return [] }
    let format = format
    return await Task.detached(priority: .userInitiated) {
      SubtitleParser.words(from: SubtitleParser.cues(from: data, format: format))
    }.value
  }
}
