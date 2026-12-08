actor Suspension {
  private var continuations: [CheckedContinuation<Void, Never>] = []
  private var open = false
  var waitingCount: Int { continuations.count }
  private(set) var calls = 0
  func wait() async {
    calls += 1
    if open { return }
    await withCheckedContinuation { continuations.append($0) }
  }
  func release() {
    open = true
    let pending = continuations
    continuations = []
    pending.forEach { $0.resume() }
  }
}
