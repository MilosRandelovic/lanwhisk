import Darwin
import Foundation
import LanWhiskCore
import XCTest

@testable import LanWhiskSystem

private actor RetryFixture {
  var events: [String] = []
  var failures: [SSDPSocketFailure]
  init(_ failures: [SSDPSocketFailure] = []) { self.failures = failures }
  func attempt() throws -> [SSDPPacket] {
    events.append("attempt")
    if !failures.isEmpty { throw failures.removeFirst() }
    return [SSDPPacket(address: IPv4("192.0.2.2")!, data: Data([42]))]
  }
  func pause(_ duration: Duration) {
    XCTAssertEqual(duration, .milliseconds(500))
    events.append("pause")
  }
  func reportRetry() { events.append("report") }
}

final class SSDPRetryTests: XCTestCase {
  func testSuccessDoesNotRetryAndTransientSendRecoversOnce() async throws {
    for transient in [false, true] {
      let fixture = RetryFixture(transient ? [.init(operation: .send, code: EHOSTUNREACH)] : [])
      let packets = try await SSDPDiscovery.exchangeWithRetry(
        attempt: { try await fixture.attempt() }, pause: { await fixture.pause($0) }, reportRetry: { await fixture.reportRetry() })
      XCTAssertEqual(packets.count, 1)
      XCTAssertEqual(packets.first?.address, IPv4("192.0.2.2"))
      XCTAssertEqual(packets.first?.data, Data([42]))
      let events = await fixture.events
      XCTAssertEqual(events, transient ? ["attempt", "report", "pause", "attempt"] : ["attempt"])
    }
  }

  func testSecondFailurePropagatesWithoutThirdAttempt() async {
    for code in [EHOSTUNREACH, EPERM] {
      let fixture = RetryFixture([.init(operation: .send, code: EHOSTUNREACH), .init(operation: .send, code: code)])
      do {
        _ = try await SSDPDiscovery.exchangeWithRetry(
          attempt: { try await fixture.attempt() }, pause: { await fixture.pause($0) }, reportRetry: { await fixture.reportRetry() })
        XCTFail("Persistent failure must propagate")
      } catch {
        XCTAssertEqual((error as? SSDPSocketFailure)?.operation, .send)
        XCTAssertEqual((error as? SSDPSocketFailure)?.code, code)
      }
      let events = await fixture.events
      XCTAssertEqual(events, ["attempt", "report", "pause", "attempt"])
    }
  }

  func testOtherStagesAndErrorsAreNeverRetried() async {
    let failures: [SSDPSocketFailure] = [
      .init(operation: .open, code: EHOSTUNREACH), .init(operation: .bind, code: EHOSTUNREACH),
      .init(operation: .interface, code: EHOSTUNREACH), .init(operation: .ttl, code: EHOSTUNREACH),
      .init(operation: .poll, code: EHOSTUNREACH), .init(operation: .send, code: EPERM), .init(operation: .send, code: EACCES),
      .init(operation: .send, code: ENETUNREACH), .init(operation: .send, code: EIO),
    ]
    for failure in failures {
      let fixture = RetryFixture([failure])
      do {
        _ = try await SSDPDiscovery.exchangeWithRetry(
          attempt: { try await fixture.attempt() }, pause: { await fixture.pause($0) }, reportRetry: { await fixture.reportRetry() })
        XCTFail("Unrelated failure must propagate")
      } catch {
        XCTAssertEqual((error as? SSDPSocketFailure)?.operation, failure.operation)
        XCTAssertEqual((error as? SSDPSocketFailure)?.code, failure.code)
      }
      let events = await fixture.events
      XCTAssertEqual(events, ["attempt"])
    }
    do {
      _ = try await SSDPDiscovery.exchangeWithRetry(
        attempt: { throw POSIXError(.EHOSTUNREACH) }, pause: { _ in XCTFail("Unknown errors must not retry") },
        reportRetry: { XCTFail("Unknown errors must not report a retry") })
      XCTFail("Unknown error must propagate")
    } catch { XCTAssertEqual((error as? POSIXError)?.code, .EHOSTUNREACH) }
  }

  func testCancellationBeforeAttemptBeforePauseAndAfterPause() async {
    for phase in ["before", "attempt", "report", "pause", "sleepThrows"] {
      let fixture = RetryFixture([.init(operation: .send, code: EHOSTUNREACH)])
      let task = Task {
        if phase == "before" { withUnsafeCurrentTask { $0?.cancel() } }
        do {
          _ = try await SSDPDiscovery.exchangeWithRetry(
            attempt: {
              if phase == "attempt" { withUnsafeCurrentTask { $0?.cancel() } }
              return try await fixture.attempt()
            },
            pause: { duration in
              await fixture.pause(duration)
              if phase == "sleepThrows" { throw CancellationError() }
              withUnsafeCurrentTask { $0?.cancel() }
            },
            reportRetry: {
              await fixture.reportRetry()
              if phase == "report" { withUnsafeCurrentTask { $0?.cancel() } }
            })
          XCTFail("Cancellation must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
      }
      await task.value
      let events = await fixture.events
      let expected =
        phase == "before"
        ? [] : phase == "attempt" ? ["attempt"] : phase == "report" ? ["attempt", "report"] : ["attempt", "report", "pause"]
      XCTAssertEqual(events, expected)
    }
  }
}

private enum ExchangeEvent: Equatable {
  case makeSocket(Int32), open(Int32), bind(Int32, IPv4), send(Int32), close(Int32), receive(Int32)
  case report, pause(Duration)
}

// NSLock protects every access to mutable state; each socket keeps only immutable fixture references and its own identifier.
private final class RetryExchangeFixture: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [ExchangeEvent] = []
  private var nextIdentifier: Int32 = 0
  private var elapsed: Duration = .zero
  private var polls = 0
  private let failures: [SSDPSocketFailure]
  init(failures: [SSDPSocketFailure]) { self.failures = failures }
  var events: [ExchangeEvent] { lock.withLock { recorded } }
  func record(_ event: ExchangeEvent) { lock.withLock { recorded.append(event) } }
  func now() -> Duration { lock.withLock { elapsed } }
  func makeSocket() -> any SSDPSocketOperations {
    lock.withLock {
      nextIdentifier += 1
      recorded.append(.makeSocket(nextIdentifier))
      return RetrySocket(fixture: self, identifier: nextIdentifier)
    }
  }
  func send(_ identifier: Int32) throws {
    record(.send(identifier))
    if Int(identifier) <= failures.count { throw failures[Int(identifier) - 1] }
  }
  func ready() throws -> Bool {
    try lock.withLock {
      polls += 1
      guard polls <= 300 else { throw POSIXError(.ETIMEDOUT) }
      elapsed += .seconds(3)
      return true
    }
  }
}

private struct RetrySocket: SSDPSocketOperations {
  let fixture: RetryExchangeFixture
  let identifier: Int32
  func open() -> Int32 {
    fixture.record(.open(identifier));
    return identifier
  }
  func close(_ descriptor: Int32) { fixture.record(.close(descriptor)) }
  func bind(_ descriptor: Int32, source: IPv4) throws { fixture.record(.bind(descriptor, source)) }
  func sendSearch(_ descriptor: Int32) throws { try fixture.send(descriptor) }
  func ready(_ descriptor: Int32) throws -> Bool { try fixture.ready() }
  func receive(_ descriptor: Int32) -> (count: Int, family: UInt8, address: IPv4, data: Data) {
    fixture.record(.receive(descriptor))
    return (1, UInt8(AF_INET), IPv4("192.0.2.2")!, Data([42]))
  }
}

extension SSDPRetryTests {
  func testProductionCompositionClosesReportsAndPausesBeforeFreshSocket() async throws {
    let source = IPv4("192.0.2.9")!
    for transient in [false, true] {
      let fixture = RetryExchangeFixture(failures: transient ? [.init(operation: .send, code: EHOSTUNREACH)] : [])
      let packets = try await SSDPDiscovery.exchange(
        source: source, makeSocket: { fixture.makeSocket() }, now: { fixture.now() }, pause: { fixture.record(.pause($0)) },
        reportRetry: { fixture.record(.report) })
      XCTAssertEqual(packets.count, 1)
      XCTAssertEqual(packets.first?.address, IPv4("192.0.2.2"))
      XCTAssertEqual(packets.first?.data, Data([42]))
      let first: [ExchangeEvent] = [.makeSocket(1), .open(1), .bind(1, source), .send(1)]
      XCTAssertEqual(
        fixture.events,
        transient
          ? first + [
            .close(1), .report, .pause(.milliseconds(500)), .makeSocket(2), .open(2), .bind(2, source), .send(2), .receive(2), .close(2),
          ] : first + [.receive(1), .close(1)])
    }
  }

  func testProductionCompositionClosesFailedRetryWithoutReportingAgain() async {
    let source = IPv4("192.0.2.9")!
    let fixture = RetryExchangeFixture(failures: [.init(operation: .send, code: EHOSTUNREACH), .init(operation: .send, code: EHOSTUNREACH)])
    do {
      _ = try await SSDPDiscovery.exchange(
        source: source, makeSocket: { fixture.makeSocket() }, now: { fixture.now() }, pause: { fixture.record(.pause($0)) },
        reportRetry: { fixture.record(.report) })
      XCTFail("The second send failure must propagate")
    } catch {
      XCTAssertEqual((error as? SSDPSocketFailure)?.operation, .send)
      XCTAssertEqual((error as? SSDPSocketFailure)?.code, EHOSTUNREACH)
    }
    XCTAssertEqual(
      fixture.events,
      [
        .makeSocket(1), .open(1), .bind(1, source), .send(1), .close(1), .report, .pause(.milliseconds(500)), .makeSocket(2), .open(2),
        .bind(2, source), .send(2), .close(2),
      ])
  }

  func testRetryExchangeFixtureBoundsARegressedReceiveLoop() throws {
    let fixture = RetryExchangeFixture(failures: [])
    for _ in 0..<300 { XCTAssertTrue(try fixture.ready()) }
    XCTAssertEqual(fixture.now(), .seconds(900))
    XCTAssertThrowsError(try fixture.ready()) { error in XCTAssertEqual((error as? POSIXError)?.code, .ETIMEDOUT) }
  }
}
