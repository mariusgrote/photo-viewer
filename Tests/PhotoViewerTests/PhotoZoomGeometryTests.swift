import AppKit
import XCTest
@testable import PhotoViewer

final class PhotoZoomGeometryTests: XCTestCase {
    func testZoomKeepsImagePointUnderCursor() {
        let cursor = CGPoint(x: 320, y: 180)
        let oldOrigin = CGPoint(x: -400, y: -250)
        let oldScale: CGFloat = 0.5
        let newScale: CGFloat = 1.25
        let imagePoint = CGPoint(x: (cursor.x - oldOrigin.x) / oldScale,
                                 y: (cursor.y - oldOrigin.y) / oldScale)

        let newOrigin = PhotoZoomGeometry.originAfterZoom(oldOrigin, from: oldScale,
                                                            to: newScale, around: cursor)

        XCTAssertEqual(newOrigin.x + imagePoint.x * newScale, cursor.x)
        XCTAssertEqual(newOrigin.y + imagePoint.y * newScale, cursor.y)
    }
}
