import AVFoundation
import Foundation
import UniformTypeIdentifiers

extension AVURLAsset {
  /// Stream vom eigenen Server mit Auth- und Custom-Headern. Server mit gemerktem selbstsigniertem
  /// Zertifikat laufen über `SelfSignedStreamLoader`, weil `AVPlayer` solche Zertifikate immer ablehnt.
  nonisolated static func serverStream(url: URL, token: String) -> AVURLAsset {
    guard AbstandCertificateStore.usesSelfSigned(url),
      let loaderURL = SelfSignedStreamLoader.loaderURL(for: url)
    else {
      return AVURLAsset(
        url: url, options: AbstandHTTPSession.authorizedAssetHeaders(token: token, url: url))
    }
    let loader = SelfSignedStreamLoader(url: url, token: token)
    let asset = AVURLAsset(url: loaderURL)
    asset.resourceLoader.setDelegate(loader, queue: loader.queue)
    // `setDelegate` hält nur schwach — der Loader muss so lange leben wie das Asset.
    objc_setAssociatedObject(
      asset, &SelfSignedStreamLoader.associationKey, loader, .OBJC_ASSOCIATION_RETAIN)
    return asset
  }
}

/// Lädt einen Audiostream stückweise über die eigene `URLSession` (mit `AbstandTrustDelegate`) und
/// reicht ihn an den Player weiter. Der Player fragt dafür eine Adresse mit eigenem Schema an.
nonisolated final class SelfSignedStreamLoader: NSObject, AVAssetResourceLoaderDelegate,
  @unchecked Sendable
{
  nonisolated(unsafe) static var associationKey: UInt8 = 0
  private static let scheme = "abstand-stream"
  private static let chunkSize: Int64 = 1 << 20
  private static let maxRetries = 5

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.timeoutIntervalForRequest = 30
    return URLSession(
      configuration: config, delegate: AbstandTrustDelegate.shared, delegateQueue: nil)
  }()

  let queue = DispatchQueue(label: "de.letzgo.abstand.stream-loader")
  private let url: URL
  private let token: String
  /// Nur auf `queue` benutzen.
  private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

  private struct RequestBox: @unchecked Sendable {
    let request: AVAssetResourceLoadingRequest
  }

  init(url: URL, token: String) {
    self.url = url
    self.token = token
  }

  static func loaderURL(for url: URL) -> URL? {
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
    parts?.scheme = scheme
    return parts?.url
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    let box = RequestBox(request: loadingRequest)
    tasks[ObjectIdentifier(loadingRequest)] = Task.detached { [weak self] in await self?.serve(box) }
    return true
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
  }

  private func serve(_ box: RequestBox) async {
    do {
      let data = box.request.dataRequest
      var offset = data?.currentOffset ?? 0
      var end = Int64.max
      if let data, !data.requestsAllDataToEndOfResource {
        end = data.requestedOffset + Int64(data.requestedLength)
      }
      repeat {
        let part = try await fetch(from: offset, to: min(end, offset + Self.chunkSize))
        end = min(end, part.total)
        let bytes = part.data.prefix(Int(max(0, min(Int64(part.data.count), end - offset))))
        let alive = answer(box) { request in
          if let info = request.contentInformationRequest {
            info.contentType = part.contentType
            info.contentLength = part.total
            info.isByteRangeAccessSupported = part.supportsRanges
          }
          request.dataRequest?.respond(with: Data(bytes))
        }
        guard alive, !bytes.isEmpty else { break }
        offset += Int64(bytes.count)
      } while offset < end
      finish(box, error: nil)
    } catch {
      finish(box, error: error)
    }
  }

  /// Antworten nur auf `queue` und nur, solange der Player die Anfrage nicht abgebrochen hat.
  private func answer(_ box: RequestBox, _ body: (AVAssetResourceLoadingRequest) -> Void) -> Bool {
    queue.sync {
      guard !box.request.isCancelled, !box.request.isFinished else { return false }
      body(box.request)
      return true
    }
  }

  private func finish(_ box: RequestBox, error: Error?) {
    _ = answer(box) { request in
      if let error { request.finishLoading(with: error) } else { request.finishLoading() }
    }
    queue.async { self.tasks[ObjectIdentifier(box.request)] = nil }
  }

  private struct Part {
    let data: Data
    let total: Int64
    let contentType: String?
    let supportsRanges: Bool
  }

  private func fetch(from start: Int64, to end: Int64) async throws -> Part {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
    AbstandCustomHeadersStore.apply(to: &request)

    var attempt = 0
    while true {
      try Task.checkCancellation()
      do {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let type = http.mimeType.flatMap { UTType(mimeType: $0) }
        let contentType = type.flatMap { $0.isDynamic ? nil : $0.identifier }
        switch http.statusCode {
        case 206:
          let total = http.value(forHTTPHeaderField: "Content-Range")?
            .split(separator: "/").last.flatMap { Int64($0) }
          return Part(
            data: data, total: total ?? start + Int64(data.count), contentType: contentType,
            supportsRanges: true)
        case 200:
          // Server ohne Teilabrufe: die Antwort ist die ganze Datei.
          return Part(
            data: Data(data.dropFirst(Int(start))), total: Int64(data.count),
            contentType: contentType, supportsRanges: false)
        case 500...599: throw URLError(.networkConnectionLost)
        default: throw URLError(.badServerResponse)
        }
      } catch let error as URLError
        where [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost]
        .contains(error.code) && attempt < Self.maxRetries
      {
        attempt += 1
        try await Task.sleep(for: .seconds(2))
      }
    }
  }
}
