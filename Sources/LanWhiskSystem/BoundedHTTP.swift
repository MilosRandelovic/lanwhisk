import Foundation

public struct HTTPResult: Sendable {
  public let status: Int
  public let data: Data
}

public protocol HTTPRequesting: Sendable { func send(_ request: URLRequest, limit: Int) async throws -> HTTPResult }

public struct BoundedHTTP: HTTPRequesting {
  private let session: URLSession
  public init(session: URLSession) { self.session = session }
  /// The session a scan's requests use. Each goes to a device on the LAN or to Fingerbank for one small answer, so a
  /// request waits five seconds for data and takes eight in all.
  public static func scanSession() -> URLSession { ephemeralSession(requestTimeout: 5, resourceTimeout: 8) }

  /// A session that keeps no cache, cookies or credentials. Each caller states its own timeouts, in seconds.
  public static func ephemeralSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = requestTimeout
    configuration.timeoutIntervalForResource = resourceTimeout
    return URLSession(configuration: configuration)
  }
  public func send(_ request: URLRequest, limit: Int) async throws -> HTTPResult {
    let transfer = HTTPTransfer(limit: limit)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        transfer.start(session: session, request: request, continuation: continuation)
      }
    } onCancel: {
      transfer.cancel()
    }
  }
}

// Mutable transfer state is protected by lock; delegate callbacks may arrive on different queues.
final class HTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private let limit: Int
  private var body = Data()
  private var status = 0
  private var task: URLSessionDataTask?
  private var continuation: CheckedContinuation<HTTPResult, any Error>?
  private var finished = false
  init(limit: Int) { self.limit = limit }

  func start(session: URLSession, request: URLRequest, continuation: CheckedContinuation<HTTPResult, any Error>) {
    lock.lock()
    guard !finished else {
      lock.unlock();
      continuation.resume(throwing: CancellationError());
      return
    }
    self.continuation = continuation
    let task = session.dataTask(with: request)
    task.delegate = self
    self.task = task
    task.resume()
    lock.unlock()
  }
  func cancel() { finish(.failure(CancellationError())) }
  private func finish(_ result: Result<HTTPResult, any Error>) {
    lock.lock()
    guard !finished else {
      lock.unlock();
      return
    }
    finished = true
    let continuation = self.continuation
    let task = self.task
    self.continuation = nil;
    self.task = nil
    lock.unlock()
    task?.cancel()
    continuation?.resume(with: result)
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (_ request: URLRequest?) -> Void
  ) { completionHandler(nil) }
  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (_ disposition: URLSession.ResponseDisposition) -> Void
  ) {
    guard let response = response as? HTTPURLResponse, response.expectedContentLength <= Int64(limit) else {
      completionHandler(.cancel);
      finish(.failure(URLError(.dataLengthExceedsMaximum)));
      return
    }
    lock.lock();
    status = response.statusCode;
    lock.unlock()
    completionHandler(.allow)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    guard !finished else {
      lock.unlock();
      return
    }
    guard data.count <= limit - body.count else {
      lock.unlock();
      finish(.failure(URLError(.dataLengthExceedsMaximum)));
      return
    }
    body.append(data);
    lock.unlock()
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    lock.lock();
    let result = HTTPResult(status: status, data: body);
    lock.unlock()
    if let error { finish(.failure(error)) } else { finish(.success(result)) }
  }
}
