import Foundation
import os

/// Lädt Hörbuch- und Podcast-Dateien über eine **Hintergrund-URLSession**: iOS lädt weiter, auch wenn
/// die App pausiert oder vom System beendet wird, und startet sie zum Abschließen neu.
///
/// Fertige Dateien landen zuerst in einem eigenen Ablageordner (`DownloadStaging/<storageId>/`). Von dort
/// holt sie der `DownloadManager` ab — so geht nichts verloren, wenn beim Eintreffen niemand wartet.
///
/// Ausnahme: Server mit Custom Headers laufen über eine normale Session. Hintergrund-Sessions folgen
/// Weiterleitungen, ohne die App zu fragen; die Header könnten sonst an einen fremden Host gehen.
nonisolated final class AudioFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  static let shared = AudioFileDownloader()
  static let backgroundSessionIdentifier = "de.letzgo.abstand.downloads"

  struct TrackKey: Hashable, Sendable {
    let storageId: String
    let trackIndex: Int

    fileprivate var taskDescription: String { "\(storageId)/\(trackIndex)" }

    fileprivate init?(taskDescription: String?) {
      guard let raw = taskDescription, let slash = raw.lastIndex(of: "/"),
        let index = Int(raw[raw.index(after: slash)...])
      else { return nil }
      storageId = String(raw[..<slash])
      trackIndex = index
    }

    init(storageId: String, trackIndex: Int) {
      self.storageId = storageId
      self.trackIndex = trackIndex
    }
  }

  /// Fertig geladene Datei im Ablageordner.
  struct StagedFile: Sendable {
    let url: URL
    let mimeType: String?
  }

  private struct StagedInfo: Codable {
    var mimeType: String?
  }

  private struct State {
    var tasks: [TrackKey: URLSessionTask] = [:]
    /// Abgebrochene Tasks — ihre verspäteten Callbacks zählen nicht mehr.
    var ignoredTasks: Set<ObjectIdentifier> = []
    var waiters: [TrackKey: CheckedContinuation<StagedFile, Error>] = [:]
    /// Je Titel: (Track-Index, Anteil 0…1).
    var progressHandlers: [String: @Sendable (Int, Double) -> Void] = [:]
    var lastProgressAt: [TrackKey: Date] = [:]
    /// HTTP-Fehler aus `didFinishDownloadingTo`, bis `didCompleteWithError` sie abholt.
    var httpErrors: [ObjectIdentifier: Error] = [:]
    var backgroundEventsCompletion: (@Sendable () -> Void)?
  }

  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  private var backgroundSession: URLSession!
  private var foregroundSession: URLSession!
  /// Laufende Tasks aus einem früheren App-Start übernehmen, bevor neue entstehen.
  private var attachTask: Task<Void, Never>!

  private override init() {
    super.init()
    let background = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
    background.isDiscretionary = false
    background.sessionSendsLaunchEvents = true
    background.httpMaximumConnectionsPerHost = 2
    background.timeoutIntervalForRequest = 60
    background.timeoutIntervalForResource = 3 * 24 * 3_600
    backgroundSession = URLSession(configuration: background, delegate: self, delegateQueue: nil)

    let foreground = URLSessionConfiguration.default
    foreground.waitsForConnectivity = true
    foreground.httpMaximumConnectionsPerHost = 2
    foreground.timeoutIntervalForRequest = 60
    foreground.timeoutIntervalForResource = 24 * 3_600
    foregroundSession = URLSession(configuration: foreground, delegate: self, delegateQueue: nil)

    let session: URLSession = backgroundSession
    attachTask = Task { [state] in
      let running = await session.allTasks
      state.withLockUnchecked { state in
        for task in running where task.state == .running || task.state == .suspended {
          guard let key = TrackKey(taskDescription: task.taskDescription), state.tasks[key] == nil else { continue }
          state.tasks[key] = task
        }
      }
    }
  }

  // MARK: - Laden

  /// Alle noch fehlenden Tracks eines Titels sofort einreihen — nur so lädt iOS im Hintergrund
  /// den ganzen Titel und nicht nur die gerade laufende Datei.
  func enqueue(_ items: [(key: TrackKey, request: URLRequest, expectedBytes: Int64?)]) async {
    await attachTask.value
    // Während des Wartens abgebrochen? Dann nichts mehr starten.
    guard !Task.isCancelled else { return }
    for item in items {
      startIfNeeded(item.key, request: item.request, expectedBytes: item.expectedBytes)
    }
  }

  /// Wartet auf die Datei eines Tracks; hängt sich an einen laufenden Task oder startet einen neuen.
  /// HTTP-Fehler kommen als `ABSAPIError`, Netzwerkfehler als `URLError`.
  func file(for key: TrackKey, request: URLRequest, expectedBytes: Int64?) async throws -> StagedFile {
    await attachTask.value
    try Task.checkCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        // Erst eintragen, dann starten/prüfen — sonst könnte ein schneller Abschluss dazwischen fallen.
        let replaced = state.withLockUnchecked { state -> CheckedContinuation<StagedFile, Error>? in
          let old = state.waiters[key]
          state.waiters[key] = continuation
          return old
        }
        replaced?.resume(throwing: CancellationError())
        if Task.isCancelled {
          takeWaiter(key)?.resume(throwing: CancellationError())
          return
        }
        if let staged = stagedFile(for: key) {
          takeWaiter(key)?.resume(returning: staged)
          return
        }
        startIfNeeded(key, request: request, expectedBytes: expectedBytes)
      }
    } onCancel: {
      takeWaiter(key)?.resume(throwing: CancellationError())
    }
  }

  private func startIfNeeded(_ key: TrackKey, request: URLRequest, expectedBytes: Int64?) {
    guard stagedFile(for: key) == nil else { return }
    let hasCustomHeaders = request.url.map { !AbstandCustomHeadersStore.headers(for: $0).isEmpty } ?? false
    let session: URLSession = hasCustomHeaders ? foregroundSession : backgroundSession
    let started = state.withLockUnchecked { state -> URLSessionTask? in
      guard state.tasks[key] == nil else { return nil }
      let task: URLSessionDownloadTask
      if let resumeData = takeResumeData(for: key) {
        task = session.downloadTask(withResumeData: resumeData)
      } else {
        task = session.downloadTask(with: request)
      }
      task.taskDescription = key.taskDescription
      if let expectedBytes, expectedBytes > 0 { task.countOfBytesClientExpectsToReceive = expectedBytes }
      state.tasks[key] = task
      return task
    }
    started?.resume()
  }

  func setProgressHandler(storageId: String, _ handler: (@Sendable (Int, Double) -> Void)?) {
    state.withLockUnchecked { $0.progressHandlers[storageId] = handler }
  }

  /// Bricht alle Dateien eines Titels ab und räumt den Ablageordner.
  func cancel(storageId: String) {
    let (tasks, waiters) = state.withLockUnchecked { state in
      let keys = state.tasks.keys.filter { $0.storageId == storageId }
      let tasks = keys.compactMap { state.tasks.removeValue(forKey: $0) }
      for task in tasks { state.ignoredTasks.insert(ObjectIdentifier(task)) }
      let waiting = state.waiters.keys.filter { $0.storageId == storageId }
      let waiters = waiting.compactMap { state.waiters.removeValue(forKey: $0) }
      state.progressHandlers[storageId] = nil
      return (tasks, waiters)
    }
    tasks.forEach { $0.cancel() }
    waiters.forEach { $0.resume(throwing: CancellationError()) }
    removeStaging(storageId: storageId)
  }

  /// Nach dem App-Start: Tasks und Ablagen ohne zugehörigen offenen Download aufräumen.
  func discardOrphans(keeping storageIds: Set<String>) async {
    await attachTask.value
    var candidates = Set(state.withLockUnchecked { $0.tasks.keys.map(\.storageId) })
    if let names = try? FileManager.default.contentsOfDirectory(atPath: Self.stagingRoot.path) {
      candidates.formUnion(names)
    }
    for id in candidates.subtracting(storageIds) { cancel(storageId: id) }
  }

  // MARK: - Ablage

  private static let stagingRoot = URL.applicationSupportDirectory
    .appendingPathComponent("DownloadStaging", isDirectory: true)

  private func stagingURL(for key: TrackKey, _ ext: String) -> URL {
    Self.stagingRoot
      .appendingPathComponent(key.storageId, isDirectory: true)
      .appendingPathComponent("\(key.trackIndex).\(ext)")
  }

  private func ensureStagingFolder(for key: TrackKey) throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: Self.stagingRoot.appendingPathComponent(key.storageId, isDirectory: true),
      withIntermediateDirectories: true)
    var root = Self.stagingRoot
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? root.setResourceValues(values)
  }

  func stagedFile(for key: TrackKey) -> StagedFile? {
    let url = stagingURL(for: key, "bin")
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let info = (try? Data(contentsOf: stagingURL(for: key, "json")))
      .flatMap { try? ABSJSON.decoder().decode(StagedInfo.self, from: $0) }
    return StagedFile(url: url, mimeType: info?.mimeType)
  }

  /// Datei wurde übernommen: Reste dieses Tracks entfernen.
  func clearStaging(for key: TrackKey) {
    for ext in ["bin", "json", "resume"] {
      try? FileManager.default.removeItem(at: stagingURL(for: key, ext))
    }
  }

  func removeStaging(storageId: String) {
    guard !storageId.isEmpty else { return }
    try? FileManager.default.removeItem(
      at: Self.stagingRoot.appendingPathComponent(storageId, isDirectory: true))
  }

  /// Fortsetzungsdaten gelten genau einmal — passen sie nicht mehr, lädt der nächste Versuch neu.
  private func takeResumeData(for key: TrackKey) -> Data? {
    let url = stagingURL(for: key, "resume")
    guard let data = try? Data(contentsOf: url) else { return nil }
    try? FileManager.default.removeItem(at: url)
    return data
  }

  // MARK: - Hintergrund-Ereignisse

  /// Aus `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
  func setBackgroundEventsCompletion(_ completion: @escaping @Sendable () -> Void) {
    state.withLockUnchecked { $0.backgroundEventsCompletion = completion }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let completion = state.withLockUnchecked { state in
      let completion = state.backgroundEventsCompletion
      state.backgroundEventsCompletion = nil
      return completion
    }
    guard let completion else { return }
    // Kurz Luft lassen, damit der `DownloadManager` die Dateien übernehmen kann, bevor iOS wieder einfriert.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { completion() }
  }

  // MARK: - Delegate

  private func takeWaiter(_ key: TrackKey) -> CheckedContinuation<StagedFile, Error>? {
    state.withLockUnchecked { $0.waiters.removeValue(forKey: key) }
  }

  /// Gültig, solange der Task nicht abgebrochen oder durch einen neueren ersetzt wurde.
  private func currentKey(for task: URLSessionTask) -> TrackKey? {
    guard let key = TrackKey(taskDescription: task.taskDescription) else { return nil }
    return state.withLockUnchecked { state in
      if state.ignoredTasks.contains(ObjectIdentifier(task)) { return nil }
      if let known = state.tasks[key], known !== task, known.taskIdentifier != task.taskIdentifier { return nil }
      return key
    }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    let expected =
      totalBytesExpectedToWrite > 0
      ? totalBytesExpectedToWrite : downloadTask.countOfBytesClientExpectsToReceive
    guard expected > 0, let key = currentKey(for: downloadTask) else { return }
    let now = Date()
    let handler = state.withLockUnchecked { state -> (@Sendable (Int, Double) -> Void)? in
      if let last = state.lastProgressAt[key], now.timeIntervalSince(last) < 0.1 { return nil }
      state.lastProgressAt[key] = now
      return state.progressHandlers[key.storageId]
    }
    handler?(key.trackIndex, min(1, max(0, Double(totalBytesWritten) / Double(expected))))
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let key = currentKey(for: downloadTask) else { return }
    let id = ObjectIdentifier(downloadTask)
    if let http = downloadTask.response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
      let error: ABSAPIError =
        http.statusCode == 401 ? .unauthorized(nil) : .httpStatus(http.statusCode, nil)
      state.withLockUnchecked { $0.httpErrors[id] = error }
      return
    }
    // Abgebrochene Übertragung, die der Server trotzdem als fertig meldet: nicht als Download übernehmen.
    let announced = (downloadTask.response as? HTTPURLResponse).flatMap { http in
      http.value(forHTTPHeaderField: "Content-Encoding") == nil ? http.expectedContentLength : nil
    }
    let received = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value
    if let received, received == 0 || (announced ?? 0) > received {
      state.withLockUnchecked { $0.httpErrors[id] = URLError(.networkConnectionLost) }
      return
    }
    // iOS löscht `location` nach diesem Aufruf — darum hier und sofort verschieben.
    do {
      try ensureStagingFolder(for: key)
      let info = StagedInfo(mimeType: downloadTask.response?.mimeType)
      try ABSJSON.encoder().encode(info).write(to: stagingURL(for: key, "json"), options: .atomic)
      let target = stagingURL(for: key, "bin")
      try? FileManager.default.removeItem(at: target)
      try FileManager.default.moveItem(at: location, to: target)
    } catch {
      state.withLockUnchecked { $0.httpErrors[id] = error }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let id = ObjectIdentifier(task)
    guard let key = currentKey(for: task) else {
      state.withLockUnchecked {
        $0.ignoredTasks.remove(id)
        $0.httpErrors[id] = nil
      }
      return
    }
    if let resumeData = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
      (try? ensureStagingFolder(for: key)) != nil
    {
      try? resumeData.write(to: stagingURL(for: key, "resume"), options: .atomic)
    }
    let (waiter, storedError) = state.withLockUnchecked { state in
      state.tasks[key] = nil
      state.lastProgressAt[key] = nil
      return (state.waiters.removeValue(forKey: key), state.httpErrors.removeValue(forKey: id))
    }
    guard let waiter else { return }
    if let failure = storedError ?? error {
      // `cancelled` ohne unser Zutun (Nutzer hat die App beendet) ist kein Abbruch durch den Nutzer.
      if (failure as? URLError)?.code == .cancelled {
        waiter.resume(throwing: URLError(.networkConnectionLost))
      } else {
        waiter.resume(throwing: failure)
      }
    } else if let staged = stagedFile(for: key) {
      waiter.resume(returning: staged)
    } else {
      waiter.resume(throwing: ABSAPIError.emptyBody)
    }
  }

  // MARK: - TLS und Weiterleitungen (wie alle Server-Sessions)

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    AbstandTrustDelegate.handle(challenge, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    AbstandTrustDelegate.shared.urlSession(
      session, task: task, willPerformHTTPRedirection: response, newRequest: request,
      completionHandler: completionHandler)
  }
}
