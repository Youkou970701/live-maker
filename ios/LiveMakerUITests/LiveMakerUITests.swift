import XCTest

final class LiveMakerUITests: XCTestCase {
    @MainActor func testGenerateAndSave() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-video"]
        app.launch()
        let generate = app.buttons["生成"]
        guard generate.waitForExistence(timeout: 30) else { XCTFail(app.debugDescription); return }
        let ready = expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: generate)
        wait(for: [ready], timeout: 30)
        // Six-second input starts at 3–6 seconds. Move the 3-second window
        // to the middle, then pull its right edge inward by one second.
        let move = app.otherElements["segmentMove"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 10), app.debugDescription)
        let left = app.otherElements["segmentLeft"].firstMatch
        let right = app.otherElements["segmentRight"].firstMatch
        let stripWidth = (right.frame.midX - left.frame.midX) * 2
        print("SEGMENT FRAMES move=\(move.frame) left=\(left.frame) right=\(right.frame)")
        let middle = left.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: stripWidth / 4, dy: 0))
        middle.press(forDuration: 0.5, thenDragTo: middle.withOffset(CGVector(dx: -stripWidth / 6, dy: 0)))
        let movedLabel = app.staticTexts["segmentMessage"].label
        let movedStart = Double(movedLabel.replacingOccurrences(of: "原视频 ", with: "").components(separatedBy: "–")[0])
        XCTAssertEqual(movedStart ?? -1, 2, accuracy: 0.1, movedLabel)
        let edge = right.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        edge.press(forDuration: 0.5, thenDragTo: edge.withOffset(CGVector(dx: -stripWidth / 6, dy: 0)))
        XCTAssertTrue(app.staticTexts["segmentMessage"].label.contains("2.0 秒"), app.debugDescription)
        let timeline = app.sliders["coverTimeline"]
        XCTAssertTrue(timeline.exists)
        for position in [0.1, 0.9, 0.35, 0.8] { timeline.adjust(toNormalizedSliderPosition: position) }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "封面 ")).firstMatch.exists)
        generate.tap()
        let save = app.buttons["存到相册"]
        guard save.waitForExistence(timeout: 60) else { XCTFail(app.debugDescription); return }
        app.swipeUp()
        save.tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let predicate = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@", "Full Access", "访问", "Allow")
        let appAllow = app.buttons.matching(predicate).firstMatch
        let systemAllow = springboard.buttons.matching(predicate).firstMatch
        if appAllow.waitForExistence(timeout: 5) { appAllow.tap() }
        else if systemAllow.waitForExistence(timeout: 5) { systemAllow.tap() }
        XCTAssertTrue(app.staticTexts["已存为实况 ✓"].waitForExistence(timeout: 30))
        XCTAssertEqual(app.state, .runningForeground)
    }
}
