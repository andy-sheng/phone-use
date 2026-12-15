import PhoneUseRemote
import XCTest

final class RemoteGridTests: XCTestCase {
    /// A phone's picture, 2.16 times as tall as wide.
    private let phone = 2.16

    func testPortraitIPhoneStacksPhonesInTheFewestColumnsThatKeepThemLargest() {
        // The space under the device bar on a 393 × 852 iPhone.
        let (width, height) = (385.0, 700.0)
        XCTAssertEqual(grid(1, width, height), RemoteGrid(columns: 1, rows: 1))
        XCTAssertEqual(grid(2, width, height), RemoteGrid(columns: 2, rows: 1))
        XCTAssertEqual(grid(4, width, height), RemoteGrid(columns: 2, rows: 2))
        XCTAssertEqual(grid(6, width, height), RemoteGrid(columns: 3, rows: 2))
        XCTAssertEqual(grid(9, width, height), RemoteGrid(columns: 3, rows: 3))
        XCTAssertEqual(grid(12, width, height), RemoteGrid(columns: 4, rows: 3))
    }

    func testLandscapeIPhoneLinesPhonesUpInOneRowWhileTheyFit() {
        let (width, height) = (800.0, 370.0)
        XCTAssertEqual(grid(4, width, height), RemoteGrid(columns: 4, rows: 1))
        XCTAssertEqual(grid(5, width, height), RemoteGrid(columns: 5, rows: 1))
        XCTAssertEqual(grid(16, width, height).rows, 2, "Sixteen phones share two rows")
    }

    func testEveryDeviceGetsACellAndNoRowStaysEmpty() {
        for count in 1...40 {
            for (width, height) in [(385.0, 700.0), (800.0, 370.0), (1.0, 1.0)] {
                let grid = grid(count, width, height)
                XCTAssertGreaterThanOrEqual(grid.columns * grid.rows, count, "\(count) in \(width)×\(height)")
                XCTAssertLessThan(grid.columns * (grid.rows - 1), count, "\(count) in \(width)×\(height)")
                let cell = grid.cell(width: width, height: height, spacing: 4, aspect: phone)
                XCTAssertGreaterThanOrEqual(cell.width, 0)
                XCTAssertEqual(cell.height, cell.width * phone, accuracy: 1e-9)
            }
        }
    }

    func testCellsAndSpacingFitTheArea() {
        let grid = RemoteGrid(columns: 3, rows: 2)
        let cell = grid.cell(width: 385, height: 700, spacing: 4, aspect: phone)
        XCTAssertLessThanOrEqual(3 * cell.width + 2 * 4, 385 + 1e-9)
        XCTAssertLessThanOrEqual(2 * cell.height + 4, 700 + 1e-9)
        // Width limits three phones across here.
        XCTAssertEqual(cell.width, (385 - 8) / 3, accuracy: 1e-9)
    }

    func testTabletsAndUnknownShapesStillFit() {
        XCTAssertEqual(RemoteGrid.fitting(4, aspect: 0.75, width: 800, height: 600), RemoteGrid(columns: 2, rows: 2))
        XCTAssertEqual(RemoteGrid.fitting(3, aspect: .nan, width: 300, height: 100), RemoteGrid(columns: 3, rows: 1))
        XCTAssertEqual(RemoteGrid.fitting(0, aspect: phone, width: 100, height: 100), RemoteGrid(columns: 1, rows: 1))
        XCTAssertEqual(RemoteGrid.fitting(2, aspect: phone, width: 0, height: 0), RemoteGrid(columns: 1, rows: 2))
    }

    func testPagesHoldEveryDeviceTheScreenCanShowLargeEnoughToTouch() {
        let (width, height) = (385.0, 700.0)
        func capacity(_ count: Int, _ width: Double = 385, _ height: Double = 700) -> Int {
            RemoteGrid.pageCapacity(count, aspect: phone, width: width, height: height, spacing: 4, minimumWidth: 64)
        }
        // Twelve phones fit at once; more go onto pages, each as full as the minimum size allows.
        XCTAssertEqual(capacity(1), 1)
        XCTAssertEqual(capacity(4), 4)
        XCTAssertEqual(capacity(12), 12)
        let full = capacity(255)
        XCTAssertLessThan(full, 255)
        let page = grid(full, width, height).cell(width: width, height: height, spacing: 4, aspect: phone)
        XCTAssertGreaterThanOrEqual(page.width, 64)
        let more = grid(full + 1, width, height).cell(width: width, height: height, spacing: 4, aspect: phone)
        XCTAssertLessThan(more.width, 64, "One more device would make every cell too small")
        for count in [10, 12, 40, 255] {
            XCTAssertEqual(capacity(count), min(count, full), "\(count) devices")
        }
        // A space too small for any cell still shows one device per page.
        XCTAssertEqual(capacity(40, 30, 30), 1)
    }

    private func grid(_ count: Int, _ width: Double, _ height: Double) -> RemoteGrid {
        RemoteGrid.fitting(count, aspect: phone, width: width, height: height, spacing: 4)
    }
}
