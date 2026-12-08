import Foundation
import XCTest

@testable import LanWhiskSystem

private final class OfflineURLProtocol: URLProtocol, @unchecked Sendable {
  static let lock = NSLock()
  nonisolated(unsafe) static var action: (@Sendable (_ transport: OfflineURLProtocol) -> Void)?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lock.lock();
    let action = Self.action;
    Self.lock.unlock()
    guard let action else {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet));
      return
    }
    action(self)
  }
  override func stopLoading() {}
  func respond(length: Int?, chunks: [Data]) {
    let headers = length.map { ["Content-Length": String($0)] } ?? [:]
    client?.urlProtocol(
      self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!,
      cacheStoragePolicy: .notAllowed)
    for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
    client?.urlProtocolDidFinishLoading(self)
  }
}

final class BoundedHTTPTests: XCTestCase {
  private func session(_ action: @escaping @Sendable (_ transport: OfflineURLProtocol) -> Void) -> URLSession {
    OfflineURLProtocol.lock.lock();
    OfflineURLProtocol.action = action;
    OfflineURLProtocol.lock.unlock()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OfflineURLProtocol.self];
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
  }
  override func tearDown() {
    OfflineURLProtocol.lock.lock();
    OfflineURLProtocol.action = nil;
    OfflineURLProtocol.lock.unlock()
    super.tearDown()
  }
  func testStreamingBodyBoundAndDeclaredLengthBound() async throws {
    for declared in [nil, 1000] as [Int?] {
      let session = session {
        $0.respond(
          length: declared,
          chunks: declared == nil ? [Data(repeating: 1, count: 8), Data(repeating: 2, count: 8)] : [Data(repeating: 1, count: 8)])
      }
      defer { session.invalidateAndCancel() }
      do {
        _ = try await BoundedHTTP(session: session).send(URLRequest(url: URL(string: "https://fixture.invalid/")!), limit: 12)
        XCTFail("Oversized body must fail")
      } catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
    }
  }
  func testResponseAndCancellationUseInjectedSession() async throws {
    let session = session { $0.respond(length: nil, chunks: [Data("fixture".utf8)]) }
    defer { session.invalidateAndCancel() }
    let result = try await BoundedHTTP(session: session).send(URLRequest(url: URL(string: "https://fixture.invalid/")!), limit: 7)
    XCTAssertEqual(result.status, 200);
    XCTAssertEqual(result.data, Data("fixture".utf8))
    let started = expectation(description: "request started")
    let hanging = self.session { _ in started.fulfill() }
    defer { hanging.invalidateAndCancel() }
    let task = Task { try await BoundedHTTP(session: hanging).send(URLRequest(url: URL(string: "https://fixture.invalid/")!), limit: 10) }
    await fulfillment(of: [started], timeout: 2)
    task.cancel()
    do {
      _ = try await task.value;
      XCTFail("Expected cancellation")
    } catch { XCTAssertTrue(error is CancellationError) }
  }
  private func assertKeepsNoState(_ session: URLSession, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNil(session.configuration.urlCache, file: file, line: line)
    XCTAssertNil(session.configuration.httpCookieStorage, file: file, line: line)
    XCTAssertNil(session.configuration.urlCredentialStorage, file: file, line: line)
  }

  func testLiveSessionDoesNotPersistHTTPState() {
    // Neither value is one a caller passes, so a session that ignored its arguments could not match them.
    let session = BoundedHTTP.ephemeralSession(requestTimeout: 7, resourceTimeout: 11)
    defer { session.invalidateAndCancel() }
    assertKeepsNoState(session)
    XCTAssertEqual(session.configuration.timeoutIntervalForRequest, 7)
    XCTAssertEqual(session.configuration.timeoutIntervalForResource, 11)
  }

  /// The session the app scans with, read as the app gets it.
  func testScanSessionKeepsNoStateAndHasItsTimeouts() {
    let session = BoundedHTTP.scanSession()
    defer { session.invalidateAndCancel() }
    assertKeepsNoState(session)
    XCTAssertEqual(session.configuration.timeoutIntervalForRequest, 5)
    XCTAssertEqual(session.configuration.timeoutIntervalForResource, 8)
  }
}

extension BoundedHTTPTests {
  func testRedirectDelegateRefusesDestination() {
    let session = session { _ in XCTFail("Redirect destination must not be requested") }
    defer { session.invalidateAndCancel() }
    let original = URLRequest(url: URL(string: "http://192.0.2.2/description")!)
    let redirected = URLRequest(url: URL(string: "http://outside.invalid/")!)
    let transfer = HTTPTransfer(limit: 10)
    transfer.urlSession(
      session, task: session.dataTask(with: original),
      willPerformHTTPRedirection: HTTPURLResponse(url: original.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!,
      newRequest: redirected
    ) { request in XCTAssertNil(request) }
  }
  func testNonHTTPResponseAndCancellationBeforeStart() async throws {
    let session = session { transport in
      transport.client?.urlProtocol(
        transport, didReceive: URLResponse(url: transport.request.url!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil),
        cacheStoragePolicy: .notAllowed)
      transport.client?.urlProtocolDidFinishLoading(transport)
    }
    defer { session.invalidateAndCancel() }
    let request = URLRequest(url: URL(string: "https://fixture.invalid/")!)
    do {
      _ = try await BoundedHTTP(session: session).send(request, limit: 10);
      XCTFail()
    } catch { XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum) }
    let cancelledSession = self.session { transport in transport.respond(length: 0, chunks: []) }
    defer { cancelledSession.invalidateAndCancel() }
    let transfer = HTTPTransfer(limit: 10);
    transfer.cancel()
    do {
      let _: HTTPResult = try await withCheckedThrowingContinuation { continuation in
        transfer.start(session: cancelledSession, request: request, continuation: continuation)
      }
      XCTFail("A transfer cancelled before start must fail")
    } catch { XCTAssertTrue(error is CancellationError) }
  }
}
