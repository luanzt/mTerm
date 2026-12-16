import XCTest
@testable import MTermSessionHost

final class FrameCodecTests: XCTestCase {
    func testPartialFramesWaitAndOversizedFramesAreRejected() throws {
        let frame = FrameCodec.frame(kind: .data, payload: [1, 2, 3])
        var offset = 0
        XCTAssertNil(try FrameCodec.nextFrame(in: Array(frame.prefix(6)), offset: &offset))
        XCTAssertEqual(offset, 0)
        let parsed = try XCTUnwrap(try FrameCodec.nextFrame(in: frame + frame, offset: &offset))
        XCTAssertEqual(parsed.0, .data)
        XCTAssertEqual(Array(parsed.1), [1, 2, 3])
        XCTAssertEqual(offset, frame.count)

        var badOffset = 0
        let oversized = FrameCodec.header(kind: .control, length: SessionHostProtocol.maxFrameLength + 1)
        XCTAssertThrowsError(try FrameCodec.nextFrame(in: oversized, offset: &badOffset))
        XCTAssertThrowsError(try FrameCodec.nextFrame(in: [9, 0, 0, 0, 0], offset: &badOffset))
    }
}
