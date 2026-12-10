import XCTest

/// Records what the build machine can do. A skip here explains every later
/// skip in the tests that write video or read text.
final class RunnerCapabilityTests: XCTestCase {

    func testThisMachineCanEncodeAShortClip() async throws {
        try await RunnerCapability.requireVideoEncoding()
    }

    func testThisMachineCanRecogniseText() throws {
        let result = RunnerCapability.textRecognition()
        if let failure = result.failure {
            throw XCTSkip("Text recognition is unavailable on this machine: \(failure)")
        }
        print("Recognised text: \(result.text ?? "")")
        XCTAssertFalse((result.text ?? "").isEmpty)
    }
}
