import XCTest

@MainActor final class SuspensionTestSupportTests: XCTestCase {
  func testSuspensionFixtureBlocksReleasesAndStaysOpen() async {
    let gate = Suspension()
    var completed = false
    let task = Task {
      await gate.wait()
      completed = true
    }
    for _ in 0..<10000 {
      if await gate.calls > 0 { break };
      await Task.yield()
    }
    let calls = await gate.calls
    let waiting = await gate.waitingCount
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(waiting, 1)
    XCTAssertFalse(completed)
    await gate.release()
    await task.value
    XCTAssertTrue(completed)
    await gate.wait()
    let finalCalls = await gate.calls
    let finalWaiting = await gate.waitingCount
    XCTAssertEqual(finalCalls, 2)
    XCTAssertEqual(finalWaiting, 0)
  }
}
