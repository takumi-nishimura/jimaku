import Foundation
import XCTest
@testable import JimakuApp

final class OverlaySettingsTests: XCTestCase {
    func testLegacySettingsPreserveValuesAndDefaultToCenter() throws {
        let data = Data("""
        {
            "placements": {
                "display": {"centerXRatio": 0.25, "bottomYRatio": 0.125, "width": 600}
            },
            "showOriginal": false,
            "fontScale": 1.2,
            "lastScreenKey": "display"
        }
        """.utf8)

        let settings = try JSONDecoder().decode(OverlaySettings.self, from: data)

        XCTAssertEqual(settings.placements["display"], ScreenPlacement(
            centerXRatio: 0.25, bottomYRatio: 0.125, width: 600
        ))
        XCTAssertFalse(settings.showOriginal)
        XCTAssertEqual(settings.fontScale, 1.2)
        XCTAssertEqual(settings.lastScreenKey, "display")
        XCTAssertEqual(settings.textAlignment, .center)
    }

    func testAlignmentIsSavedAndRestored() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = OverlaySettings.resolveFileURL(stateDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        var settings = OverlaySettings.load(from: url)
        XCTAssertEqual(settings.textAlignment, .center)

        for (alignment, storedValue) in [(OverlayTextAlignment.left, "left"), (.center, "center")] {
            settings.textAlignment = alignment
            settings.save(to: url)

            let data = try Data(contentsOf: url)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["textAlignment"] as? String, storedValue)
            XCTAssertEqual(OverlaySettings.load(from: url), settings)
        }
    }
}
