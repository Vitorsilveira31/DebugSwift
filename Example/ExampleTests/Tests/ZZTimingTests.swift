import XCTest
import DebugSwiftCore
@testable import DebugSwift

final class ZZTimingTests: XCTestCase {
    private func run(_ label: String) {
        HttpDatasource.shared.removeAll()
        let start = Date()
        for index in 0 ..< 10_000 {
            let model = HttpModel()
            model.url = URL(string: "https://api.example.com/v1/orders/\(index)")!
            model.requestId = "timing-\(label)-\(index)"
            _ = HttpDatasource.shared.addHttpRequest(model)
        }
        print("TIMING \(label): \(Date().timeIntervalSince(start))s agent=\(AgentDebugLog.shared.enabled) history=\(NetworkSessionHistory.shared.isEnabled)")
    }

    func testTiming() {
        run("as-configured")
        AgentDebugLog.shared.disable()
        run("no-agent-log")
        NetworkSessionHistory.shared.configure(isEnabled: false)
        run("no-agent-no-history")
        HttpDatasource.shared.removeAll()
    }
}
