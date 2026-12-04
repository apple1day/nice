import XCTest

@MainActor final class FileLibraryUITests: XCTestCase {
    func testImagesPreviewOrdinaryFilesDoNotAndDeletionNeedsConfirmation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-file-library"]
        app.launch()
        defer { app.terminate() }

        let imageButton = app.buttons["viewFileImage.sample.png"]
        XCTAssertTrue(imageButton.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["viewFileImage.notes.txt"].exists)
        imageButton.tap()
        XCTAssertTrue(app.images["localImagePreview"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["closeFileImage"].tap()
        XCTAssertTrue(imageButton.waitForExistence(timeout: 5))

        let deleteText = app.buttons["deleteLocalFile.notes.txt"]
        if !deleteText.isHittable { app.swipeUp() }
        XCTAssertTrue(deleteText.isHittable, app.debugDescription)
        deleteText.tap()
        let confirm = app.buttons["删除本地文件"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch.tap()
        let cancelled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: confirm)
        XCTAssertEqual(XCTWaiter.wait(for: [cancelled], timeout: 5), .completed)
        XCTAssertTrue(deleteText.exists)
        deleteText.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: deleteText)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed)
        XCTAssertTrue(imageButton.exists)
        if !imageButton.isHittable { app.swipeDown() }
        imageButton.tap()
        XCTAssertTrue(app.images["localImagePreview"].waitForExistence(timeout: 5))
        app.buttons["deletePreviewImage"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let imageRemoved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: imageButton)
        XCTAssertEqual(XCTWaiter.wait(for: [imageRemoved], timeout: 5), .completed)
        XCTAssertTrue(app.staticTexts["还没有本地文件"].waitForExistence(timeout: 5), app.debugDescription)
    }
}
