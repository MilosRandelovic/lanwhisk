import Darwin
import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

private final class SocketFixture: SSDPSocketOperations {
  var opened = 0
  var closed: [Int32] = []
  var sources: [IPv4] = []
  var sent = 0
  var received = 0
  var failBind = false
  var elapsed: Duration = .zero
  var step: Duration = .zero
  var packetCount = 1
  var family = UInt8(AF_INET)
  func open() -> Int32 {
    opened += 1;
    return 42
  }
  func close(_ descriptor: Int32) { closed.append(descriptor) }
  func bind(_ descriptor: Int32, source: IPv4) throws {
    XCTAssertEqual(descriptor, 42);
    sources.append(source)
    if failBind { throw POSIXError(.ENETDOWN) }
  }
  func sendSearch(_ descriptor: Int32) throws {
    XCTAssertEqual(descriptor, 42);
    sent += 1
  }
  func ready(_ descriptor: Int32) throws -> Bool {
    XCTAssertEqual(descriptor, 42);
    elapsed += step;
    if received > 300 { throw POSIXError(.ENETDOWN) };
    return true
  }
  func receive(_ descriptor: Int32) -> (count: Int, family: UInt8, address: IPv4, data: Data) {
    received += 1
    return (packetCount, family, IPv4("192.0.2.2")!, Data(repeating: 1, count: max(0, packetCount)))
  }
}

final class SSDPExchangeTests: XCTestCase {
  func testSocketFixtureStopsUnboundedMutation() {
    let socket = SocketFixture();
    socket.received = 300
    XCTAssertNoThrow(try socket.ready(42))
    socket.received = 301
    XCTAssertThrowsError(try socket.ready(42))
  }

  func testSourceOwnershipPacketCapDeadlineAndInvalidDatagrams() throws {
    let source = IPv4("192.0.2.1")!
    let socket = SocketFixture()
    let packets = try SSDPDiscovery.exchangeBlocking(source: source, operations: socket, now: { socket.elapsed })
    XCTAssertEqual(socket.sources, [source]);
    XCTAssertEqual(socket.opened, 1);
    XCTAssertEqual(socket.sent, 1)
    XCTAssertEqual(socket.closed, [42]);
    XCTAssertEqual(socket.received, 256);
    XCTAssertEqual(packets.count, 256)
    let deadline = SocketFixture();
    deadline.step = .seconds(1)
    let bounded = try SSDPDiscovery.exchangeBlocking(source: source, operations: deadline, now: { deadline.elapsed })
    XCTAssertEqual(bounded.count, 3);
    XCTAssertEqual(deadline.closed, [42])
    for (count, family) in [(0, UInt8(AF_INET)), (8193, UInt8(AF_INET)), (1, UInt8(AF_INET6))] {
      let invalid = SocketFixture();
      invalid.packetCount = count;
      invalid.family = family
      let result = try SSDPDiscovery.exchangeBlocking(source: source, operations: invalid, now: { invalid.elapsed })
      XCTAssertTrue(result.isEmpty);
      XCTAssertEqual(invalid.received, 256)
    }
    let failed = SocketFixture();
    failed.failBind = true
    XCTAssertThrowsError(try SSDPDiscovery.exchangeBlocking(source: source, operations: failed, now: { .zero }))
    XCTAssertEqual(failed.sent, 0);
    XCTAssertEqual(failed.closed, [42])
  }
  func testCancellationBeforeSocketAndDuringReceive() async throws {
    for during in [false, true] {
      let task = Task {
        let socket = SocketFixture()
        if !during { withUnsafeCurrentTask { $0?.cancel() } }
        do {
          _ = try SSDPDiscovery.exchangeBlocking(
            source: IPv4("192.0.2.1")!, operations: socket,
            now: {
              if during && socket.received == 1 { withUnsafeCurrentTask { $0?.cancel() } }
              return .zero
            })
          XCTFail("Cancelled exchange must throw")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(socket.opened, during ? 1 : 0)
        XCTAssertEqual(socket.received, during ? 1 : 0)
        XCTAssertEqual(socket.closed, during ? [42] : [])
      }
      await task.value
    }
  }
}

extension SSDPExchangeTests {
  func testNativeBindPinsSourceInterfaceTTLAndFailures() throws {
    for failure in ["none", "bind", "interface", "ttl"] {
      var options: [Int32] = []
      let socket = NativeSSDPSocket(
        openCall: { _, _, _ in
          XCTFail();
          return -1
        },
        bindCall: { descriptor, pointer, length in
          XCTAssertEqual(descriptor, 42);
          XCTAssertEqual(length, socklen_t(MemoryLayout<sockaddr_in>.size))
          let address = pointer!.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
          XCTAssertEqual(address.sin_family, UInt8(AF_INET));
          XCTAssertEqual(address.sin_len, 16);
          XCTAssertEqual(address.sin_port, 0)
          XCTAssertEqual(withUnsafeBytes(of: address.sin_addr) { Array($0) }, [192, 0, 2, 9])
          return failure == "bind" ? -1 : 0
        },
        optionCall: { descriptor, level, option, value, length in
          XCTAssertEqual(descriptor, 42);
          XCTAssertEqual(level, IPPROTO_IP);
          options.append(option)
          if option == IP_MULTICAST_IF {
            XCTAssertEqual(length, 4);
            XCTAssertEqual(Array(UnsafeRawBufferPointer(start: value, count: Int(length))), [192, 0, 2, 9])
            return failure == "interface" ? -1 : 0
          }
          XCTAssertEqual(option, IP_MULTICAST_TTL);
          XCTAssertEqual(length, 1)
          XCTAssertEqual(value!.load(as: UInt8.self), 2)
          return failure == "ttl" ? -1 : 0
        },
        sendCall: { _, _, _, _, _, _ in
          XCTFail();
          return -1
        },
        pollCall: { _, _, _ in
          XCTFail();
          return -1
        }, errorCode: { EADDRNOTAVAIL })
      if failure == "none" {
        XCTAssertNoThrow(try socket.bind(42, source: IPv4("192.0.2.9")!))
      } else {
        XCTAssertThrowsError(try socket.bind(42, source: IPv4("192.0.2.9")!)) { error in
          let error = error as? SSDPSocketFailure
          XCTAssertEqual(error?.operation, failure == "bind" ? .bind : failure == "interface" ? .interface : .ttl)
          XCTAssertEqual(error?.code, EADDRNOTAVAIL)
        }
      }
      XCTAssertEqual(options, failure == "bind" ? [] : failure == "interface" ? [IP_MULTICAST_IF] : [IP_MULTICAST_IF, IP_MULTICAST_TTL])
    }
  }
  func testNativeSearchPinsDestinationMessageAndPartialSendFailures() throws {
    for sent in [-1, 0, 1] {
      var calls = 0
      let socket = NativeSSDPSocket(
        openCall: { _, _, _ in
          XCTFail();
          return -1
        },
        bindCall: { _, _, _ in
          XCTFail();
          return -1
        },
        optionCall: { _, _, _, _, _ in
          XCTFail();
          return -1
        },
        sendCall: { descriptor, bytes, count, flags, pointer, length in
          calls += 1;
          XCTAssertEqual(descriptor, 42);
          XCTAssertEqual(flags, 0)
          XCTAssertEqual(length, socklen_t(MemoryLayout<sockaddr_in>.size))
          let destination = pointer!.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
          XCTAssertEqual(destination.sin_len, 16);
          XCTAssertEqual(destination.sin_family, UInt8(AF_INET))
          XCTAssertEqual(UInt16(bigEndian: destination.sin_port), 1900)
          XCTAssertEqual(withUnsafeBytes(of: destination.sin_addr) { Array($0) }, [239, 255, 255, 250])
          XCTAssertEqual(
            Data(bytes: bytes!, count: count),
            Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n".utf8))
          return sent == 1 ? count : sent == 0 ? count - 1 : -1
        },
        pollCall: { _, _, _ in
          XCTFail();
          return -1
        }, errorCode: { EACCES })
      if sent == 1 {
        XCTAssertNoThrow(try socket.sendSearch(42))
      } else {
        XCTAssertThrowsError(try socket.sendSearch(42)) { error in
          let error = error as? SSDPSocketFailure
          XCTAssertEqual(error?.operation, .send);
          XCTAssertEqual(error?.code, sent < 0 ? EACCES : EIO)
        }
      }
      XCTAssertEqual(calls, 1)
    }
  }
  func testNativePollReadinessTimeoutInterruptAndErrors() throws {
    for (result, events, code, expected, expectedError) in [
      (Int32(0), Int16(0), Int32(0), false, nil), (-1, 0, EINTR, false, nil), (-1, 0, EACCES, nil, EACCES),
      (1, Int16(POLLERR), 0, nil, EIO), (1, Int16(POLLIN), 0, true, nil),
    ] as [(Int32, Int16, Int32, Bool?, Int32?)] {
      var calls = 0
      let socket = NativeSSDPSocket(
        openCall: { _, _, _ in
          XCTFail();
          return -1
        },
        bindCall: { _, _, _ in
          XCTFail();
          return -1
        },
        optionCall: { _, _, _, _, _ in
          XCTFail();
          return -1
        },
        sendCall: { _, _, _, _, _, _ in
          XCTFail();
          return -1
        },
        pollCall: { pointer, count, timeout in
          calls += 1;
          XCTAssertEqual(count, 1);
          XCTAssertEqual(timeout, 100)
          XCTAssertEqual(pointer!.pointee.fd, 42);
          XCTAssertEqual(pointer!.pointee.events, Int16(POLLIN))
          pointer!.pointee.revents = events;
          return result
        }, errorCode: { code })
      if let expected {
        XCTAssertEqual(try socket.ready(42), expected)
      } else {
        XCTAssertThrowsError(try socket.ready(42)) { error in
          let error = error as? SSDPSocketFailure
          XCTAssertEqual(error?.operation, .poll);
          XCTAssertEqual(error?.code, expectedError)
        }
      }
      XCTAssertEqual(calls, 1)
    }
  }
}

private struct NoSSDPHTTP: HTTPRequesting {
  func send(_ request: URLRequest, limit: Int) async throws -> HTTPResult {
    XCTFail("Failed UDP exchange must not fetch descriptions")
    throw POSIXError(.EIO)
  }
}

extension SSDPExchangeTests {
  func testSocketCreationPreservesFailureAndDoesNotReachNetwork() throws {
    for result: Int32 in [-1, 42] {
      let socket = NativeSSDPSocket(
        openCall: { domain, type, protocolNumber in
          XCTAssertEqual(domain, AF_INET);
          XCTAssertEqual(type, SOCK_DGRAM);
          XCTAssertEqual(protocolNumber, IPPROTO_UDP)
          return result
        },
        bindCall: { _, _, _ in
          XCTFail();
          return -1
        },
        optionCall: { _, _, _, _, _ in
          XCTFail();
          return -1
        },
        sendCall: { _, _, _, _, _, _ in
          XCTFail();
          return -1
        },
        pollCall: { _, _, _ in
          XCTFail();
          return -1
        }, errorCode: { EMFILE })
      if result >= 0 {
        XCTAssertEqual(try socket.open(), result)
      } else {
        XCTAssertThrowsError(try socket.open()) { error in
          let error = error as? SSDPSocketFailure
          XCTAssertEqual(error?.operation, .open);
          XCTAssertEqual(error?.code, EMFILE)
        }
      }
    }
  }

  func testDiscoverySurfacesSocketStageAndRecoveryWithoutFetchingDescriptions() async throws {
    for (code, recovery) in [
      (EACCES, "Allow LanWhisk"), (EPERM, "Allow LanWhisk"), (EADDRNOTAVAIL, "Refresh interfaces"), (ENXIO, "Refresh interfaces"),
      (ENODEV, "Refresh interfaces"), (ENETDOWN, "Check the selected connection"), (ENETUNREACH, "Check the selected connection"),
      (EHOSTUNREACH, "Check the selected connection"), (EIO, "Try another scan"),
    ] {
      let failure = SSDPSocketFailure(operation: .send, code: code)
      let discovery = SSDPDiscovery(exchange: { _ in throw failure }, http: NoSSDPHTTP())
      let result = try await discovery.discover(source: IPv4("192.0.2.9")!, range: IPv4Subnet("192.0.2.0/24"))
      XCTAssertTrue(result.observations.isEmpty)
      XCTAssertEqual(result.diagnostics.count, 1)
      XCTAssertTrue(result.diagnostics[0].contains("sending the discovery request"))
      XCTAssertTrue(result.diagnostics[0].contains("errno \(code)"))
      XCTAssertTrue(result.diagnostics[0].contains(recovery))
    }
    let unknown = SSDPDiscovery(exchange: { _ in throw POSIXError(.EIO) }, http: NoSSDPHTTP())
    let result = try await unknown.discover(source: IPv4("192.0.2.9")!, range: IPv4Subnet("192.0.2.0/24"))
    XCTAssertEqual(result.diagnostics, ["SSDP discovery was unavailable on this interface."])
  }

  func testDiscoveryRendersEachSocketOperationContext() async throws {
    for (operation, context) in [
      (.open, "opening the discovery socket"), (.bind, "binding to the selected address"),
      (.interface, "selecting the multicast interface"), (.ttl, "setting the multicast hop limit"),
      (.send, "sending the discovery request"), (.poll, "waiting for discovery replies"),
    ] as [(SSDPSocketFailure.Operation, String)] {
      let failure = SSDPSocketFailure(operation: operation, code: EACCES)
      let discovery = SSDPDiscovery(exchange: { _ in throw failure }, http: NoSSDPHTTP())
      let result = try await discovery.discover(source: IPv4("192.0.2.9")!, range: IPv4Subnet("192.0.2.0/24"))
      XCTAssertTrue(result.observations.isEmpty)
      XCTAssertEqual(result.diagnostics.count, 1)
      XCTAssertTrue(result.diagnostics[0].contains("SSDP discovery failed while \(context) (errno \(EACCES):"))
    }
  }

  func testDiscoveryDistinguishesKnownPOSIXReasonFromUnknownErrorCode() async throws {
    for (code, reason) in [(EACCES, POSIXError(.EACCES).localizedDescription), (Int32.max, "Unknown OS error")] {
      let failure = SSDPSocketFailure(operation: .send, code: code)
      let discovery = SSDPDiscovery(exchange: { _ in throw failure }, http: NoSSDPHTTP())
      let result = try await discovery.discover(source: IPv4("192.0.2.9")!, range: IPv4Subnet("192.0.2.0/24"))
      XCTAssertTrue(result.observations.isEmpty)
      XCTAssertEqual(result.diagnostics.count, 1)
      XCTAssertTrue(result.diagnostics[0].contains("(errno \(code): \(reason))."))
    }
  }
}
