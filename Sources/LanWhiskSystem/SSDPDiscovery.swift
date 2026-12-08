import Darwin
import Foundation
import LanWhiskCore
import OSLog

public struct SSDPPacket: Sendable {
  public let address: IPv4
  public let data: Data
  public init(address: IPv4, data: Data) {
    self.address = address;
    self.data = data
  }
}

public struct SSDPResult: Sendable {
  public var observations: [IPv4: [UPnPEvidence]]
  public var diagnostics: [String]
  public init(observations: [IPv4: [UPnPEvidence]] = [:], diagnostics: [String] = []) {
    self.observations = observations;
    self.diagnostics = diagnostics
  }
}

public protocol SSDPDiscovering: Sendable { func discover(source: IPv4, range: IPv4Subnet) async throws -> SSDPResult }

struct SSDPSocketFailure: Error {
  enum Operation: String {
    case open = "opening the discovery socket"
    case bind = "binding to the selected address"
    case interface = "selecting the multicast interface"
    case ttl = "setting the multicast hop limit"
    case send = "sending the discovery request"
    case poll = "waiting for discovery replies"
  }
  let operation: Operation
  let code: Int32

  var diagnostic: String {
    let reason = POSIXErrorCode(rawValue: code).map { POSIXError($0).localizedDescription } ?? "Unknown OS error"
    let guidance: String
    switch code {
    case EACCES, EPERM: guidance = "Allow LanWhisk in System Settings → Privacy & Security → Local Network, then scan again."
    case EADDRNOTAVAIL, ENXIO, ENODEV: guidance = "Refresh interfaces, select your current connection, and scan again."
    case ENETDOWN, ENETUNREACH, EHOSTUNREACH:
      guidance = "Check the selected connection and LanWhisk’s Local Network permission, then scan again."
    default: guidance = "Try another scan; other local discovery results remain available."
    }
    return "SSDP discovery failed while \(operation.rawValue) (errno \(code): \(reason)). \(guidance)"
  }
}

public struct SSDPDiscovery: SSDPDiscovering {
  private let exchange: @Sendable (_ source: IPv4) async throws -> [SSDPPacket]
  private let http: any HTTPRequesting
  public init(exchange: @escaping @Sendable (_ source: IPv4) async throws -> [SSDPPacket], http: any HTTPRequesting) {
    self.exchange = exchange;
    self.http = http
  }
  public func discover(source: IPv4, range: IPv4Subnet) async throws -> SSDPResult {
    var result = SSDPResult()
    let packets: [SSDPPacket]
    do { packets = try await exchange(source) } catch {
      try Task.checkCancellation()
      return SSDPResult(diagnostics: [(error as? SSDPSocketFailure)?.diagnostic ?? "SSDP discovery was unavailable on this interface."])
    }
    if packets.count >= 256 { result.diagnostics.append("SSDP reply limit reached; some devices may be omitted.") }
    var responses: [IPv4: SSDPResponse] = [:]
    for packet in packets.prefix(256) {
      if let response = SSDPResponse(data: packet.data, address: packet.address, range: range) {
        if responses[packet.address] == nil || (responses[packet.address]?.location == nil && response.location != nil) {
          responses[packet.address] = response
        }
        let evidence = UPnPEvidence(server: response.server)
        if !(result.observations[packet.address] ?? []).contains(evidence) {
          result.observations[packet.address, default: []].append(evidence)
        }
      }
    }
    // Limit descriptions independently of discovery and keep no persistent HTTP cache.
    let descriptions = responses.values.sorted { $0.address < $1.address }.filter { $0.location != nil }
    if descriptions.count > 32 { result.diagnostics.append("SSDP description limit reached; some model details were omitted.") }
    var failed = false
    try await withThrowingTaskGroup(of: (IPv4, UPnPEvidence?).self) { group in
      var iterator = descriptions.prefix(32).makeIterator()
      func enqueue() {
        guard let response = iterator.next(), let location = response.location else { return }
        group.addTask {
          var request = URLRequest(url: location);
          request.timeoutInterval = 3
          do {
            let body = try await http.send(request, limit: 65536)
            try Task.checkCancellation()
            return (response.address, body.status == 200 ? UPnPDescription.parse(body.data) : nil)
          } catch {
            try Task.checkCancellation();
            return (response.address, nil)
          }
        }
      }
      for _ in 0..<4 { enqueue() }
      for try await (address, evidence) in group {
        try Task.checkCancellation()
        if let evidence { result.observations[address, default: []].append(evidence) } else { failed = true }
        enqueue()
      }
    }
    if failed { result.diagnostics.append("Some UPnP descriptions were unavailable or invalid; SSDP server evidence was retained.") }
    return result
  }

  public static func exchange(source: IPv4) async throws -> [SSDPPacket] {
    let start = ContinuousClock.now
    return try await exchange(
      source: source,
      makeSocket: {
        NativeSSDPSocket(
          openCall: socket, bindCall: Darwin.bind, optionCall: setsockopt, sendCall: sendto, pollCall: poll, errorCode: { errno })
      }, now: { start.duration(to: ContinuousClock.now) }, pause: { duration in try await Task.sleep(for: duration) },
      reportRetry: {
        Logger(subsystem: "com.milosrandelovic.lanwhisk", category: "SSDP").notice(
          "Retrying an unsent SSDP request after send/EHOSTUNREACH.")
      })
  }

  static func exchange(
    source: IPv4, makeSocket: @escaping @Sendable () -> any SSDPSocketOperations, now: @escaping @Sendable () -> Duration,
    pause: @Sendable (_ duration: Duration) async throws -> Void, reportRetry: @Sendable () async -> Void
  ) async throws -> [SSDPPacket] {
    try await exchangeWithRetry(
      attempt: { try await exchangeOnce(source: source, makeSocket: makeSocket, now: now) }, pause: pause, reportRetry: reportRetry)
  }

  static func exchangeWithRetry(
    attempt: @Sendable () async throws -> [SSDPPacket], pause: @Sendable (_ duration: Duration) async throws -> Void,
    reportRetry: @Sendable () async -> Void
  ) async throws -> [SSDPPacket] {
    try Task.checkCancellation()
    do { return try await attempt() } catch let failure as SSDPSocketFailure
      where failure.operation == .send && failure.code == EHOSTUNREACH
    {
      // macOS can transiently reject the first multicast send. Retry only an unsent request, once.
      try Task.checkCancellation()
      await reportRetry()
      try Task.checkCancellation()
      try await pause(.milliseconds(500))
      try Task.checkCancellation()
      return try await attempt()
    }
  }

  private static func exchangeOnce(
    source: IPv4, makeSocket: @escaping @Sendable () -> any SSDPSocketOperations, now: @escaping @Sendable () -> Duration
  ) async throws -> [SSDPPacket] {
    let worker = Task.detached { try exchangeBlocking(source: source, operations: makeSocket(), now: now) }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: {
      worker.cancel()
    }
  }
  static func exchangeBlocking(source: IPv4, operations: any SSDPSocketOperations, now: () -> Duration) throws -> [SSDPPacket] {
    try Task.checkCancellation()
    let descriptor = try operations.open()
    guard descriptor >= 0 else { throw POSIXError(.ENETDOWN) }
    defer { operations.close(descriptor) }
    try operations.bind(descriptor, source: source)
    try operations.sendSearch(descriptor)
    let deadline = now() + .seconds(3)
    var packets: [SSDPPacket] = []
    var received = 0
    while now() < deadline && received < 256 {
      try Task.checkCancellation()
      guard try operations.ready(descriptor) else { continue }
      let packet = operations.receive(descriptor)
      received += 1
      guard packet.count > 0, packet.count <= 8192, packet.family == UInt8(AF_INET) else { continue }
      packets.append(SSDPPacket(address: packet.address, data: packet.data))
    }
    return packets
  }
}

protocol SSDPSocketOperations {
  func open() throws -> Int32
  func close(_ descriptor: Int32)
  func bind(_ descriptor: Int32, source: IPv4) throws
  func sendSearch(_ descriptor: Int32) throws
  func ready(_ descriptor: Int32) throws -> Bool
  func receive(_ descriptor: Int32) -> (count: Int, family: UInt8, address: IPv4, data: Data)
}

struct NativeSSDPSocket: SSDPSocketOperations {
  let openCall: (_ domain: Int32, _ type: Int32, _ protocolNumber: Int32) -> Int32
  let bindCall: (_ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32
  let optionCall: (_ descriptor: Int32, _ level: Int32, _ option: Int32, _ value: UnsafeRawPointer?, _ length: socklen_t) -> Int32
  let sendCall:
    (
      _ descriptor: Int32, _ bytes: UnsafeRawPointer?, _ count: Int, _ flags: Int32, _ destination: UnsafePointer<sockaddr>?,
      _ length: socklen_t
    ) -> Int
  let pollCall: (_ descriptors: UnsafeMutablePointer<pollfd>?, _ count: nfds_t, _ timeout: Int32) -> Int32
  let errorCode: () -> Int32
  func open() throws -> Int32 {
    let descriptor = openCall(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard descriptor >= 0 else { throw SSDPSocketFailure(operation: .open, code: errorCode()) }
    return descriptor
  }
  func close(_ descriptor: Int32) { Darwin.close(descriptor) }
  func bind(_ descriptor: Int32, source: IPv4) throws {
    var local = sockaddr_in();
    local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size);
    local.sin_family = UInt8(AF_INET)
    local.sin_addr.s_addr = source.value.bigEndian
    let bound = withUnsafePointer(to: &local) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bindCall(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0 else { throw SSDPSocketFailure(operation: .bind, code: errorCode()) }
    guard optionCall(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &local.sin_addr, socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
      throw SSDPSocketFailure(operation: .interface, code: errorCode())
    }
    var ttl: UInt8 = 2
    guard optionCall(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1) == 0 else {
      throw SSDPSocketFailure(operation: .ttl, code: errorCode())
    }
  }
  func sendSearch(_ descriptor: Int32) throws {
    var destination = sockaddr_in();
    destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size);
    destination.sin_family = UInt8(AF_INET)
    destination.sin_port = UInt16(1900).bigEndian;
    destination.sin_addr.s_addr = IPv4("239.255.255.250")!.value.bigEndian
    let message = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n".utf8)
    let sent = message.withUnsafeBytes { bytes in
      withUnsafePointer(to: &destination) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          sendCall(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
    guard sent == message.count else { throw SSDPSocketFailure(operation: .send, code: sent < 0 ? errorCode() : EIO) }
  }
  func ready(_ descriptor: Int32) throws -> Bool {
    var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    let ready = pollCall(&poller, 1, 100)
    if ready < 0 {
      let code = errorCode()
      if code == EINTR { return false }
      throw SSDPSocketFailure(operation: .poll, code: code)
    }
    guard ready > 0 else { return false }
    guard poller.revents & Int16(POLLIN) != 0 else { throw SSDPSocketFailure(operation: .poll, code: EIO) }
    return true
  }
  func receive(_ descriptor: Int32) -> (count: Int, family: UInt8, address: IPv4, data: Data) {
    var sender = sockaddr_in();
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    var buffer = [UInt8](repeating: 0, count: 8193)
    let count = withUnsafeMutablePointer(to: &sender) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length) }
    }
    return (count, sender.sin_family, IPv4(value: UInt32(bigEndian: sender.sin_addr.s_addr)), Data(buffer.prefix(max(0, count))))
  }
}
