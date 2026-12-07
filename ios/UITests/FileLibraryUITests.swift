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

    func testGalleryBatchDeletionCanBeCancelledAndPreservesUnselectedFiles() {
        let app = launchGallery()
        defer { app.terminate() }

        app.buttons["filePhotoSelection"].tap()
        let sample = app.buttons["viewFileImage.sample.png"]
        let portrait = app.buttons["viewFileImage.portrait.png"]
        reveal(sample, in: app)
        sample.tap()
        reveal(portrait, in: app)
        portrait.tap()
        assertSelectedCount(2, in: app)

        let delete = app.buttons["deleteSelectedFileImages"]
        XCTAssertTrue(delete.isEnabled, app.debugDescription)
        delete.tap()
        let confirm = app.buttons["删除本地图片（2 张）"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        let cancel = app.buttons.matching(NSPredicate(
            format: "label IN %@ AND identifier != %@", ["取消", "Cancel"], "filePhotoSelection"
        )).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), app.debugDescription)
        cancel.tap()
        waitForAbsence(confirm)
        assertSelectedCount(2, in: app)
        XCTAssertTrue(sample.exists)
        XCTAssertTrue(portrait.exists)

        delete.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        waitForAbsence(sample)
        waitForAbsence(portrait)

        let landscape = app.buttons["viewFileImage.landscape.png"]
        reveal(landscape, in: app)
        XCTAssertTrue(landscape.exists, "The unselected image must remain.\n" + app.debugDescription)
        let document = app.buttons["deleteLocalFile.notes.txt"]
        reveal(document, in: app)
        XCTAssertTrue(document.exists, "Image selection must not delete ordinary files.\n" + app.debugDescription)
    }

    func testGallerySelectAllUsesSearchResultsAndDropsHiddenSelection() {
        let app = launchGallery()
        defer { app.terminate() }

        app.buttons["filePhotoSelection"].tap()
        let sample = app.buttons["viewFileImage.sample.png"]
        reveal(sample, in: app)
        sample.tap()
        assertSelectedCount(1, in: app)

        let search = app.searchFields.firstMatch
        reveal(search, in: app, swipingUp: false)
        search.tap()
        search.typeText("portrait\n")
        waitForAbsence(sample)
        assertSelectedCount(0, in: app)

        let selectAll = app.buttons["filePhotoSelectAll"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 5), app.debugDescription)
        selectAll.tap()
        assertSelectedCount(1, in: app)
        app.buttons["deleteSelectedFileImages"].tap()
        let confirm = app.buttons["删除本地图片（1 张）"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        waitForAbsence(app.buttons["viewFileImage.portrait.png"])

        reveal(search, in: app, swipingUp: false)
        search.tap()
        let clear = search.buttons.firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5), app.debugDescription)
        clear.tap()
        search.typeText("\n")
        reveal(sample, in: app)
        XCTAssertTrue(sample.exists, "A formerly selected image hidden by search must be kept.\n" + app.debugDescription)
        let landscape = app.buttons["viewFileImage.landscape.png"]
        reveal(landscape, in: app)
        XCTAssertTrue(landscape.exists)
        XCTAssertFalse(app.buttons["viewFileImage.portrait.png"].exists)
        let document = app.buttons["deleteLocalFile.notes.txt"]
        reveal(document, in: app)
        XCTAssertTrue(document.exists)
    }

    func testGalleryPreviewDeletesCurrentPageAndKeepsPagingRemainingImages() {
        let app = launchGallery()
        defer { app.terminate() }

        let sample = app.buttons["viewFileImage.sample.png"]
        reveal(sample, in: app)
        sample.tap()
        let position = app.staticTexts["filePhotoPreviewPosition"]
        waitFor(NSPredicate(format: "exists == true AND label == %@ AND value == %@", "sample.png", "1 / 3"), on: position)
        XCTAssertTrue(app.images["localImagePreview"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        app.swipeLeft()
        waitFor(NSPredicate(format: "exists == true AND label == %@ AND value == %@", "portrait.png", "2 / 3"), on: position)

        app.buttons["deletePreviewImage"].tap()
        let confirm = app.buttons["删除本地文件"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        waitFor(NSPredicate(format: "exists == true AND label IN %@ AND value ENDSWITH %@", ["sample.png", "landscape.png"], " / 2"), on: position)

        let remainingName = position.label
        if remainingName == "sample.png" { app.swipeLeft() }
        else { app.swipeRight() }
        let neighbor = remainingName == "sample.png" ? "landscape.png" : "sample.png"
        waitFor(NSPredicate(format: "exists == true AND label == %@ AND value ENDSWITH %@", neighbor, " / 2"), on: position)

        app.buttons["closeFileImage"].tap()
        waitForAbsence(position)
        XCTAssertFalse(app.buttons["viewFileImage.portrait.png"].exists)
        reveal(sample, in: app, swipingUp: false)
        XCTAssertTrue(sample.exists)
        let landscape = app.buttons["viewFileImage.landscape.png"]
        reveal(landscape, in: app)
        XCTAssertTrue(landscape.exists)
        let document = app.buttons["deleteLocalFile.notes.txt"]
        reveal(document, in: app)
        XCTAssertTrue(document.exists)
    }

    private func launchGallery() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-file-library", "--ui-test-file-gallery-many"]
        app.launch()
        XCTAssertTrue(app.buttons["filePhotoSelection"].waitForExistence(timeout: 10), app.debugDescription)
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication, swipingUp: Bool = true,
                        file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<6 {
            if element.isHittable { return }
            if swipingUp { app.swipeUp() } else { app.swipeDown() }
        }
        XCTAssertTrue(element.isHittable, app.debugDescription, file: file, line: line)
    }

    private func assertSelectedCount(_ count: Int, in app: XCUIApplication,
                                     file: StaticString = #filePath, line: UInt = #line) {
        waitFor(NSPredicate(format: "exists == true AND label CONTAINS %@", "\(count)"),
                on: app.staticTexts["filePhotoSelectionCount"], file: file, line: line)
    }

    private func waitForAbsence(_ element: XCUIElement,
                               file: StaticString = #filePath, line: UInt = #line) {
        waitFor(NSPredicate(format: "exists == false"), on: element, file: file, line: line)
    }

    private func waitFor(_ predicate: NSPredicate, on element: XCUIElement,
                         file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed,
                       element.debugDescription, file: file, line: line)
    }
}
