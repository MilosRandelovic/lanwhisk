import Darwin
import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

private enum RouteFixture {
  static func message(
    index: UInt16 = 7, mac: [UInt8] = [0, 17, 34, 51, 170, 187], name: [UInt8] = [], selector: [UInt8] = [],
    address: [UInt8] = [192, 0, 2, 2], flags: Int32 = RTF_LLINFO, type: UInt8 = UInt8(RTM_GET), version: UInt8 = UInt8(RTM_VERSION)
  ) -> Data {
    let destination: [UInt8] = [16, UInt8(AF_INET), 0, 0] + address + Array(repeating: 0, count: 8)
    var link: [UInt8] =
      [
        UInt8(8 + name.count + mac.count + selector.count), UInt8(AF_LINK), UInt8(index & 255), UInt8(index >> 8), 6, UInt8(name.count),
        UInt8(mac.count), UInt8(selector.count),
      ] + name + mac + selector
    while link.count % 4 != 0 { link.append(0) }
    var header = rt_msghdr()
    header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + destination.count + link.count)
    header.rtm_version = version
    header.rtm_type = type
    header.rtm_index = index
    header.rtm_flags = flags
    header.rtm_addrs = RTA_DST | RTA_GATEWAY
    return withUnsafeBytes(of: &header) { Data($0) } + Data(destination + link)
  }

  static func replacingHeader(_ data: Data, mutate: (inout rt_msghdr) -> Void) -> Data {
    var header = data.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
    mutate(&header)
    return withUnsafeBytes(of: &header) { Data($0) } + data.dropFirst(MemoryLayout<rt_msghdr>.size)
  }
}

final class NativeNeighborTableTests: XCTestCase {
  func testDarwinSnapshotParsesPaddedLinkAddressAndFiltersInterface() throws {
    let data = RouteFixture.message(index: 8) + RouteFixture.message(name: Array("en7".utf8))
    XCTAssertEqual(
      try NativeNeighborTable.parse(data, interfaceIndex: 7), [Neighbor(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:AA:BB")])
    XCTAssertEqual(try NativeNeighborTable.parse(data, interfaceIndex: 9), [])
  }

  func testWideInterfaceIndexAndNumericAddressOrdering() throws {
    let data =
      RouteFixture.message(index: 0x107, address: [192, 0, 2, 10]) + RouteFixture.message(index: 7, address: [192, 0, 2, 1])
      + RouteFixture.message(index: 0x107, address: [192, 0, 2, 2])
    XCTAssertEqual(
      try NativeNeighborTable.parse(data, interfaceIndex: 0x107),
      [Neighbor(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:AA:BB"), Neighbor(address: IPv4("192.0.2.10")!, mac: "00:11:22:33:AA:BB")])
  }

  func testAdvertisedSockaddrWithoutBytesIsMalformed() {
    let data = RouteFixture.replacingHeader(RouteFixture.message()) { $0.rtm_addrs |= RTA_IFP }
    XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
    }
  }

  func testUnusedLengthOneSockaddrIsMalformed() {
    var data = RouteFixture.replacingHeader(RouteFixture.message()) {
      $0.rtm_addrs |= RTA_IFP
      $0.rtm_msglen += 4
    }
    data.append(contentsOf: [1, 0, 0, 0])
    XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
    }
  }

  func testAlignedShortDestinationIsMalformed() {
    let valid = RouteFixture.message()
    let headerSize = MemoryLayout<rt_msghdr>.size
    var data = Data(valid.prefix(headerSize)) + Data([4, UInt8(AF_INET), 0, 0]) + valid.dropFirst(headerSize + 16)
    data = RouteFixture.replacingHeader(data) { $0.rtm_msglen = UInt16(data.count) }
    XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
    }
  }

  func testAlignedShortGatewayAtMessageEndIsMalformed() {
    let valid = RouteFixture.message()
    let dataSize = MemoryLayout<rt_msghdr>.size + 16
    var data = Data(valid.prefix(dataSize)) + Data([4, UInt8(AF_LINK), 7, 0])
    data = RouteFixture.replacingHeader(data) { $0.rtm_msglen = UInt16(data.count) }
    XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
    }
  }

  func testDirectSnapshotCancellationPreventsRequests() async {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      var calls = 0
      defer { XCTAssertEqual(calls, 0) }
      return try NativeNeighborTable.readSnapshot { _, size in
        calls += 1
        size = 0
        return (0, 0)
      }
    }
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  func testDirectParseCancellation() async {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try NativeNeighborTable.parse(RouteFixture.message(), interfaceIndex: 7)
    }
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  func testIncompleteRedactedAndMulticastNeighborsAreNotDeviceIdentities() throws {
    for data in [
      RouteFixture.message(mac: []), RouteFixture.message(mac: [0, 0, 0, 0, 0, 0]), RouteFixture.message(mac: [2, 0, 0, 0, 0, 0]),
      RouteFixture.message(mac: [1, 17, 34, 51, 68, 85]), RouteFixture.message(address: [224, 0, 0, 1]),
      RouteFixture.message(address: [0, 0, 0, 0]), RouteFixture.message(flags: RTF_LLINFO | RTF_BROADCAST),
      RouteFixture.message(flags: RTF_LLINFO | RTF_MULTICAST), RouteFixture.message(flags: RTF_GATEWAY | RTF_LLINFO),
      RouteFixture.message(flags: 0), RouteFixture.message(type: UInt8(RTM_ADD)), RouteFixture.message(version: 0),
    ] { XCTAssertEqual(try NativeNeighborTable.parse(data, interfaceIndex: 7), []) }
  }

  func testMalformedLengthsFailWithoutReadingOutsideMessage() {
    let valid = RouteFixture.message()
    let headerSize = MemoryLayout<rt_msghdr>.size
    var shortSockaddr = valid
    shortSockaddr[headerSize] = 1
    var overrunSockaddr = valid
    overrunSockaddr[headerSize] = 255
    var overrunLink = valid
    overrunLink[headerSize + 16 + 5] = 255
    var shortLink = valid
    shortLink[headerSize + 16] = 4
    var shortDestination = valid
    shortDestination[headerSize] = 4
    for data in [
      Data(valid.prefix(1)), Data(valid.dropLast()), RouteFixture.replacingHeader(valid) { $0.rtm_msglen = 0 },
      RouteFixture.replacingHeader(valid) { $0.rtm_msglen = UInt16(headerSize - 1) }, shortSockaddr, overrunSockaddr, overrunLink,
      shortLink, shortDestination,
    ] {
      XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
        XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
      }
    }
  }

  func testUnknownSockaddrSlotsAndEmptyNetmaskUseDarwinFourByteAlignment() throws {
    let data = RouteFixture.message(name: [101])
    var extended = RouteFixture.replacingHeader(data) {
      $0.rtm_addrs |= RTA_NETMASK | RTA_IFP
      $0.rtm_msglen += 8
    }
    extended.append(contentsOf: [0, 0, 0, 0, 3, UInt8(AF_LINK), 1, 0])
    XCTAssertEqual(try NativeNeighborTable.parse(extended, interfaceIndex: 7).count, 1)
  }

  func testEmptyNetmaskAdvancesToMalformedFollowingSockaddr() {
    // Constructed malformed slots distinguish four-byte advancement from rereading the empty netmask.
    for slot: [UInt8] in [[1, 0, 0, 0], [8, UInt8(AF_LINK), 0, 0]] {
      var data = RouteFixture.replacingHeader(RouteFixture.message()) {
        $0.rtm_addrs |= RTA_NETMASK | RTA_IFP
        $0.rtm_msglen += 8
      }
      data.append(contentsOf: [0, 0, 0, 0] + slot)
      XCTAssertThrowsError(try NativeNeighborTable.parse(data, interfaceIndex: 7)) {
        XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
      }
    }
  }

  func testNonzeroSelectorMustFitInsideLinkSockaddr() throws {
    let valid = RouteFixture.message(selector: [9, 10])
    XCTAssertEqual(
      try NativeNeighborTable.parse(valid, interfaceIndex: 7), [Neighbor(address: IPv4("192.0.2.2")!, mac: "00:11:22:33:AA:BB")])
    var overflowing = valid
    overflowing[MemoryLayout<rt_msghdr>.size + 16 + 7] = 3
    XCTAssertThrowsError(try NativeNeighborTable.parse(overflowing, interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot)
    }
  }

  func testMissingOrForeignAddressFamiliesAreSkipped() throws {
    let data = RouteFixture.message()
    let missing = RouteFixture.replacingHeader(data) { $0.rtm_addrs = RTA_DST }
    XCTAssertEqual(try NativeNeighborTable.parse(missing, interfaceIndex: 7), [])
    for offset in [MemoryLayout<rt_msghdr>.size + 1, MemoryLayout<rt_msghdr>.size + 17] {
      var foreign = data
      foreign[offset] = UInt8(AF_UNIX)
      XCTAssertEqual(try NativeNeighborTable.parse(foreign, interfaceIndex: 7), [])
    }
  }

  func testSnapshotSizeBoundAndDuplicateAddressHandling() throws {
    XCTAssertThrowsError(try NativeNeighborTable.parse(Data(count: 8 * 1_024 * 1_024 + 1), interfaceIndex: 7)) {
      XCTAssertEqual($0 as? NeighborTableError, .oversizedSnapshot)
    }
    let data = RouteFixture.message() + RouteFixture.message(mac: [2, 3, 4, 5, 6, 171])
    XCTAssertEqual(try NativeNeighborTable.parse(data, interfaceIndex: 7).map(\.mac), ["02:03:04:05:06:AB"])
  }

  func testReaderUsesInjectedSnapshotAndInterfaceProvider() async throws {
    let snapshot = RouteFixture.message()
    let reader = NativeNeighborTable(snapshot: { snapshot }, interfaceIndex: { $0 == "fixture" ? 7 : 0 })
    let neighbors = try await reader.neighbors(interface: "fixture")
    XCTAssertEqual(neighbors.count, 1)
    do {
      _ = try await reader.neighbors(interface: "missing")
      XCTFail("Expected unavailable interface")
    } catch { XCTAssertEqual(error as? NeighborTableError, .interfaceUnavailable) }
  }

  func testEmptyAndDeniedTablesProduceDiagnosticWithoutAssumingPermissionCause() async {
    let fixtures: [(snapshot: @Sendable () throws -> Data, expected: NeighborTableError)] = [
      ({ Data() }, .noUsableEntries), ({ RouteFixture.message(mac: [0, 0, 0, 0, 0, 0]) }, .noUsableEntries),
      ({ throw NeighborTableError.systemFailure(EPERM) }, .systemFailure(EPERM)),
    ]
    for fixture in fixtures {
      let reader = NativeNeighborTable(snapshot: fixture.snapshot, interfaceIndex: { _ in 7 })
      do {
        _ = try await reader.neighbors(interface: "fixture")
        XCTFail("Expected a diagnostic")
      } catch {
        XCTAssertEqual(error as? NeighborTableError, fixture.expected)
        XCTAssertFalse(error.localizedDescription.isEmpty)
      }
    }
  }

  func testSnapshotEstimateFailurePreservesSystemError() {
    var calls = 0
    XCTAssertThrowsError(
      try NativeNeighborTable.readSnapshot { buffer, _ in
        calls += 1
        XCTAssertNil(buffer)
        return (-1, EACCES)
      }
    ) { XCTAssertEqual($0 as? NeighborTableError, .systemFailure(EACCES)) }
    XCTAssertEqual(calls, 1)
  }

  func testSnapshotZeroEstimateDoesNotRead() throws {
    var calls = 0
    let data = try NativeNeighborTable.readSnapshot { buffer, size in
      calls += 1
      XCTAssertNil(buffer)
      size = 0
      return (0, 0)
    }
    XCTAssertEqual(data, Data())
    XCTAssertEqual(calls, 1)
  }

  func testSnapshotOversizedEstimateDoesNotAllocateOrRead() {
    var calls = 0
    XCTAssertThrowsError(
      try NativeNeighborTable.readSnapshot { buffer, size in
        calls += 1
        XCTAssertNil(buffer)
        size = 8 * 1_024 * 1_024 + 1
        return (0, 0)
      }
    ) { XCTAssertEqual($0 as? NeighborTableError, .oversizedSnapshot) }
    XCTAssertEqual(calls, 1)
  }

  func testSnapshotReadUsesReturnedLengthWhenTableShrinks() throws {
    var calls = 0
    let data = try NativeNeighborTable.readSnapshot { buffer, size in
      calls += 1
      if let buffer {
        XCTAssertEqual(size, 8)
        buffer.storeBytes(of: UInt8(42), as: UInt8.self)
        size = 1
      } else {
        size = 8
      }
      return (0, 0)
    }
    XCTAssertEqual(data, Data([42]))
    XCTAssertEqual(calls, 2)
  }

  func testSnapshotReadFailureDoesNotRetryUnrelatedErrors() {
    var calls = 0
    XCTAssertThrowsError(
      try NativeNeighborTable.readSnapshot { buffer, size in
        calls += 1
        if buffer == nil {
          size = 8;
          return (0, 0)
        }
        XCTAssertEqual(size, 8)
        return (-1, EPERM)
      }
    ) { XCTAssertEqual($0 as? NeighborTableError, .systemFailure(EPERM)) }
    XCTAssertEqual(calls, 2)
  }

  func testSnapshotReestimatesAfterGrowthAndReturnsSecondRead() throws {
    var calls = 0
    let data = try NativeNeighborTable.readSnapshot { buffer, size in
      calls += 1
      switch calls {
      case 1:
        XCTAssertNil(buffer)
        size = 1
      case 2:
        XCTAssertNotNil(buffer)
        XCTAssertEqual(size, 1)
        size = 2
        return (-1, ENOMEM)
      case 3:
        XCTAssertNil(buffer)
        size = 2
      case 4:
        XCTAssertNotNil(buffer)
        XCTAssertEqual(size, 2)
        buffer?.storeBytes(of: UInt8(17), as: UInt8.self)
        buffer?.storeBytes(of: UInt8(18), toByteOffset: 1, as: UInt8.self)
      default: XCTFail("Unexpected retry")
      }
      return (0, 0)
    }
    XCTAssertEqual(data, Data([17, 18]))
    XCTAssertEqual(calls, 4)
  }

  func testSnapshotGrowthRetriesStopAfterThreeReads() {
    var queries = 0
    var reads = 0
    XCTAssertThrowsError(
      try NativeNeighborTable.readSnapshot { buffer, size in
        if buffer == nil {
          queries += 1;
          size = queries;
          return (0, 0)
        }
        reads += 1
        XCTAssertEqual(size, queries)
        return (-1, ENOMEM)
      }
    ) { XCTAssertEqual($0 as? NeighborTableError, .changingSnapshot) }
    XCTAssertEqual(queries, 3)
    XCTAssertEqual(reads, 3)
  }

  func testSnapshotSuccessfulReadCannotClaimMoreBytesThanAllocated() {
    var calls = 0
    XCTAssertThrowsError(
      try NativeNeighborTable.readSnapshot { buffer, size in
        calls += 1
        size = buffer == nil ? 1 : 2
        return (0, 0)
      }
    ) { XCTAssertEqual($0 as? NeighborTableError, .malformedSnapshot) }
    XCTAssertEqual(calls, 2)
  }

  func testCancellationPreventsReadingSnapshotAndIsCheckedAfterReading() async throws {
    let before = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await NativeNeighborTable(snapshot: { throw NeighborTableError.malformedSnapshot }, interfaceIndex: { _ in 7 }).neighbors(
        interface: "fixture")
    }
    let after = Task {
      try await NativeNeighborTable(
        snapshot: {
          withUnsafeCurrentTask { $0?.cancel() };
          return RouteFixture.message()
        }, interfaceIndex: { _ in 7 }
      ).neighbors(interface: "fixture")
    }
    let emptyAfter = Task {
      try await NativeNeighborTable(
        snapshot: {
          withUnsafeCurrentTask { $0?.cancel() };
          return Data()
        }, interfaceIndex: { _ in 7 }
      ).neighbors(interface: "fixture")
    }
    for task in [before, after, emptyAfter] {
      do {
        _ = try await task.value;
        XCTFail("Expected cancellation")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }
}
