import Foundation
import LanWhiskCore

public actor FingerbankClient: FingerbankIdentifying {
  private let http: any HTTPRequesting
  private let now: @Sendable () -> Date
  private var cache: [FingerbankEvidence: (Date, FingerbankRecognition?)] = [:]
  private var keyIdentity: String?
  private var requests: [Date] = []
  private var generation = 0
  public init(http: any HTTPRequesting, now: @escaping @Sendable () -> Date) {
    self.http = http;
    self.now = now
  }
  public func clearCache() {
    cache = [:];
    keyIdentity = nil;
    generation += 1
  }

  public func identify(_ evidence: FingerbankEvidence, key: String) async throws -> FingerbankRecognition? {
    try Task.checkCancellation()
    guard !evidence.isEmpty else { return nil }
    guard EvidenceText.bounded(key, limit: 512) == key, !key.isEmpty, key.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline })
    else { throw FingerbankError.invalidKey }
    if keyIdentity != key {
      clearCache();
      keyIdentity = key
    }
    let generation = self.generation
    let time = now()
    if let entry = cache[evidence], time.timeIntervalSince(entry.0) < 900 { return entry.1 }
    requests.removeAll { time.timeIntervalSince($0) >= 3600 }
    guard requests.count < 500, requests.filter({ time.timeIntervalSince($0) < 60 }).count < 100 else { throw FingerbankError.rateLimited }
    requests.append(time)
    var request = URLRequest(url: URL(string: "https://api.fingerbank.org/api/v2/combinations/interrogate")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 8
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = try JSONEncoder().encode(evidence)
    let response: HTTPResult
    do { response = try await http.send(request, limit: 128 * 1024) } catch {
      try Task.checkCancellation();
      throw FingerbankError.unavailable
    }
    try Task.checkCancellation()
    guard generation == self.generation else { throw CancellationError() }
    let recognition: FingerbankRecognition?
    switch response.status {
    case 200: do { recognition = try FingerbankRecognition.decode(response.data) } catch { throw FingerbankError.invalidResponse }
    case 404: recognition = nil
    case 401: throw FingerbankError.invalidKey
    case 403: throw FingerbankError.forbidden
    case 429: throw FingerbankError.rateLimited
    default: throw FingerbankError.unavailable
    }
    if cache.count >= 512 { cache = [:] }
    cache[evidence] = (time, recognition)
    return recognition
  }
}
