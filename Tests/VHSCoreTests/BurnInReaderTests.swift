import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import VHSCore

final class BurnInReaderTests: XCTestCase {

    /// A real tape's segment hands the reader dozens of frames at once.
    /// Vision blocks the thread that calls it, so if every frame occupies a
    /// thread of Swift's shared pool, Vision waits on work that can never be
    /// scheduled and the run hangs with no CPU in use. This was seen on the
    /// first real tape the reader was given.
    ///
    /// Not an async test: the wait runs on the main thread, outside the
    /// shared pool, so a hang fails here instead of stalling the test run.
    func testReadingManyFramesAtOnceFinishes() throws {
        let image = try XCTUnwrap(Self.stampImage(lines: ["PM12:17", "APR. 5 1992"]))
        let frames = (0..<64).map { OCRFrame(time: Double($0), image: image) }
        let reader = BurnInReader()
        let result = ResultBox()

        let finished = expectation(description: "every frame read")
        Task.detached {
            result.observations = await reader.read(frames: frames)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 120)

        // Every frame is the same picture; what matters is that the run ends,
        // reads the stamp, and keeps tape order.
        let times = try XCTUnwrap(result.observations).map(\.time)
        XCTAssertFalse(times.isEmpty, "the stamp was not read from any frame")
        XCTAssertEqual(times, times.sorted())
    }

    private final class ResultBox: @unchecked Sendable {
        var observations: [StampObservation]?
    }

    /// White text on black, the shape of a camcorder stamp in the bottom strip.
    private static func stampImage(lines: [String]) -> CGImage? {
        let width = 640
        let height = 120
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 36, nil)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        for (index, line) in lines.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
            ]
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes))
            context.textPosition = CGPoint(x: 20, y: height - 48 - index * 48)
            CTLineDraw(text, context)
        }
        return context.makeImage()
    }
}
