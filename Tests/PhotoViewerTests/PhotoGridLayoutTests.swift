import XCTest
@testable import PhotoViewer

final class PhotoGridLayoutTests: XCTestCase {
    func testRowsFillAvailableWidthAtDifferentWindowSizes() {
        for width in [350.0, 700, 1_000, 1_600] {
            for target in [110.0, 170, 280] {
                let layout = PhotoGridLayout(width: width, targetSize: target)
                let occupied = Double(layout.columns) * (layout.thumbnailSize + PhotoGridLayout.cellPadding * 2)
                    + Double(layout.columns - 1) * PhotoGridLayout.spacing + PhotoGridLayout.padding * 2
                XCTAssertEqual(occupied, width, accuracy: 0.001)
                XCTAssertGreaterThanOrEqual(layout.thumbnailSize, target)
            }
        }
    }

    func testColumnBreakpointsIncludeCellPaddingAndGaps() {
        // Three 170-point thumbnails, ten points of cell padding each, two gaps and outer padding.
        let threshold = 3.0 * 180 + 2 * 12 + 32
        XCTAssertEqual(PhotoGridLayout(width: threshold - 1, targetSize: 170).columns, 2)
        let layout = PhotoGridLayout(width: threshold, targetSize: 170)
        XCTAssertEqual(layout.columns, 3)
        XCTAssertEqual(layout.thumbnailSize, 170)
        let narrow = PhotoGridLayout(width: 100, targetSize: 280)
        XCTAssertEqual(narrow.columns, 1)
        XCTAssertEqual(narrow.thumbnailSize, 58)
    }

    func testSmallResizesReuseDecodeSizeAtDisplayResolution() {
        let first = PhotoGridLayout(width: 700, targetSize: 170)
        let next = PhotoGridLayout(width: 701, targetSize: 170)
        XCTAssertEqual(first.pixelSize(displayScale: 2), next.pixelSize(displayScale: 2))
        XCTAssertGreaterThanOrEqual(Double(first.pixelSize(displayScale: 2)), first.thumbnailSize * 2)
        XCTAssertGreaterThan(first.pixelSize(displayScale: 2), first.pixelSize(displayScale: 1))
    }
}
