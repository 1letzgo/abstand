import Foundation
import Network
import Security

/// Nachricht des Cast-Protokolls (CASTV2): ein kleines Protobuf mit JSON-Text darin. Nur die Felder,
/// die der Standard-Empfänger braucht, deshalb ohne fremde Bibliothek.
nonisolated struct CastMessage: Equatable, Sendable {
  var source: String
  var destination: String
  var namespace: String
  var payload: String

  func encoded() -> Data {
    var body = Data([0x08, 0x00])  // protocol_version = CASTV2_1_0
    Self.append(field: 2, text: source, to: &body)
    Self.append(field: 3, text: destination, to: &body)
    Self.append(field: 4, text: namespace, to: &body)
    body.append(contentsOf: [0x28, 0x00])  // payload_type = STRING
    Self.append(field: 6, text: payload, to: &body)
    return body
  }

  init(source: String, destination: String, namespace: String, payload: String) {
    self.source = source
    self.destination = destination
    self.namespace = namespace
    self.payload = payload
  }

  init?(encoded data: Data) {
    var fields: [Int: String] = [:]
    let bytes = [UInt8](data)
    var i = 0
    while i < bytes.count {
      guard let tag = Self.readVarint(bytes, &i) else { return nil }
      switch tag & 7 {
      case 0:
        guard Self.readVarint(bytes, &i) != nil else { return nil }
      case 2:
        guard let raw = Self.readVarint(bytes, &i), raw <= UInt64(bytes.count - i) else { return nil }
        let length = Int(raw)
        fields[Int(tag >> 3)] = String(decoding: bytes[i..<(i + length)], as: UTF8.self)
        i += length
      default:
        return nil
      }
    }
    guard let namespace = fields[4] else { return nil }
    self.init(
      source: fields[2] ?? "", destination: fields[3] ?? "", namespace: namespace,
      payload: fields[6] ?? "")
  }

  private static func append(field: UInt8, text: String, to data: inout Data) {
    let utf8 = Data(text.utf8)
    data.append(field << 3 | 2)
    var length = utf8.count
    while length > 0x7F {
      data.append(UInt8(length & 0x7F) | 0x80)
      length >>= 7
    }
    data.append(UInt8(length))
    data.append(utf8)
  }

  private static func readVarint(_ bytes: [UInt8], _ i: inout Int) -> UInt64? {
    var value: UInt64 = 0
    var shift: UInt64 = 0
    while i < bytes.count, shift < 64 {
      let byte = bytes[i]
      i += 1
      value |= UInt64(byte & 0x7F) << shift
      if byte & 0x80 == 0 { return value }
      shift += 7
    }
    return nil
  }
}

/// Verschlüsselte Leitung zu einem Cast-Gerät: verschickt und liest `CastMessage`s, beantwortet Pings.
@MainActor
final class CastChannel {
  enum Namespace {
    static let connection = "urn:x-cast:com.google.cast.tp.connection"
    static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let receiver = "urn:x-cast:com.google.cast.receiver"
    static let media = "urn:x-cast:com.google.cast.media"
  }

  static let sender = "sender-abstand"
  static let platform = "receiver-0"
  /// Obergrenze des Protokolls; alles darüber ist kein gültiges Cast-Gerät.
  private static let maxMessageBytes = 1 << 20

  var onReady: (() -> Void)?
  var onMessage: ((CastMessage, [String: Any]) -> Void)?
  var onClosed: (() -> Void)?
  private(set) var lastMessageAt = Date.distantPast

  private let connection: NWConnection
  private var isClosed = false

  init(endpoint: NWEndpoint) {
    let tls = NWProtocolTLS.Options()
    // Cast-Geräte weisen sich immer mit einem selbst ausgestellten Zertifikat aus, so sieht es das
    // Protokoll vor. Über die Leitung gehen nur Steuerbefehle und die Stream-Adresse, nie ein Token.
    sec_protocol_options_set_verify_block(
      tls.securityProtocolOptions, { _, _, done in done(true) }, .main)
    let parameters = NWParameters(tls: tls)
    parameters.prohibitedInterfaceTypes = [.cellular]
    connection = NWConnection(to: endpoint, using: parameters)
  }

  func start() {
    connection.stateUpdateHandler = { [weak self] state in
      MainActor.assumeIsolated {
        guard let self, !self.isClosed else { return }
        switch state {
        case .ready:
          self.lastMessageAt = Date()
          self.receiveLength()
          self.onReady?()
        case .failed, .cancelled:
          self.close(notify: true)
        default:
          break
        }
      }
    }
    connection.start(queue: .main)
  }

  func close(notify: Bool = false) {
    guard !isClosed else { return }
    isClosed = true
    connection.cancel()
    if notify { onClosed?() }
    onReady = nil
    onMessage = nil
    onClosed = nil
  }

  func send(_ body: [String: Any], namespace: String, to destination: String) {
    guard !isClosed, let json = try? JSONSerialization.data(withJSONObject: body) else { return }
    let message = CastMessage(
      source: Self.sender, destination: destination, namespace: namespace,
      payload: String(decoding: json, as: UTF8.self)
    ).encoded()
    var length = UInt32(message.count).bigEndian
    var frame = Data(bytes: &length, count: 4)
    frame.append(message)
    connection.send(content: frame, completion: .idempotent)
  }

  func ping() {
    send(["type": "PING"], namespace: Namespace.heartbeat, to: Self.platform)
  }

  private func receiveLength() {
    connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
      MainActor.assumeIsolated {
        guard let self, !self.isClosed else { return }
        guard error == nil, let data, data.count == 4 else { return self.close(notify: true) }
        let length = data.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= Self.maxMessageBytes else { return self.close(notify: true) }
        self.receiveBody(length)
      }
    }
  }

  private func receiveBody(_ length: Int) {
    connection.receive(minimumIncompleteLength: length, maximumLength: length) {
      [weak self] data, _, _, error in
      MainActor.assumeIsolated {
        guard let self, !self.isClosed else { return }
        guard error == nil, let data, data.count == length else { return self.close(notify: true) }
        self.lastMessageAt = Date()
        if let message = CastMessage(encoded: data) { self.handle(message) }
        guard !self.isClosed else { return }
        self.receiveLength()
      }
    }
  }

  private func handle(_ message: CastMessage) {
    guard
      let body = (try? JSONSerialization.jsonObject(with: Data(message.payload.utf8))) as? [String: Any]
    else { return }
    if message.namespace == Namespace.heartbeat {
      if body["type"] as? String == "PING" {
        send(["type": "PONG"], namespace: Namespace.heartbeat, to: message.source)
      }
      return
    }
    onMessage?(message, body)
  }
}
