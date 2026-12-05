import XCTest
#if os(iOS)
import UIKit
#endif

final class ScreenshotTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    #if os(iOS)
    /// simctl cannot rotate; run this once so later `simctl launch` screenshots are landscape.
    @MainActor
    func testRotateLandscape() {
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertEqual(XCUIDevice.shared.orientation, .landscapeRight)
    }

    /// The editor shell on a generated project (UITEST_PCB_DEMO: an ASCII board of top and bottom tracks) with its PCB tab:
    /// draw, zoom, pan, widen the layer rail from the canvas capsule's Layers button and hide a layer there.
    @MainActor
    func testCapturePCB() throws {
        let app = XCUIApplication()
        app.launchArguments = ["UITEST_PCB_DEMO"]
        app.launch()
        let canvas = app.otherElements["PCB canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 30))
        reveal(canvas, in: app)
        waitForFrame(canvas, in: app)
        assertVisibleInk(canvas)
        snap("01_board", app)

        let beforeZoom = canvas.value as? String
        canvas.pinch(withScale: 2, velocity: 1)
        waitForFrame(canvas, in: app, differentFrom: beforeZoom, changedField: "scale")
        XCTAssertNotEqual(field("scale", in: canvas.value as? String), field("scale", in: beforeZoom))
        let beforePan = canvas.value as? String
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.6)))
        waitForFrame(canvas, in: app, differentFrom: beforePan, changedField: "center")
        XCTAssertNotEqual(field("center", in: canvas.value as? String), field("center", in: beforePan))
        snap("02_pan_zoom", app)

        let layers = app.buttons["capsule-layers"]
        reveal(layers, in: app)
        layers.tap()
        let top = app.buttons["layer-eye-Top Layer"]
        XCTAssertTrue(top.waitForExistence(timeout: 10))
        let beforeLayer = canvas.value as? String
        top.tap()
        waitForFrame(canvas, in: app, differentFrom: beforeLayer, changedField: "hidden")
        XCTAssertTrue((canvas.value as? String)?.contains("hidden 1") == true)
        snap("03_layer_hidden", app)
    }

    /// The coordinator supplies a generated LibraryFixture inside this simulator app's container.
    @MainActor
    func testLibraryTrackGestureAndUndo() throws {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let app = XCUIApplication()
        app.launchArguments = ["-openProject",path]
        app.launch()
        let canvas = app.otherElements["Footprint canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout:30))
        let undo = app.buttons["capsule-undo"], edited = app.buttons["Close \(URL(filePath:path).lastPathComponent), edited"]
        XCTAssertTrue(undo.waitForExistence(timeout:10))
        XCTAssertFalse(undo.isEnabled)
        app.buttons["capsule-placeMenu"].tap()
        let line = app.buttons["Line, L"]
        XCTAssertTrue(line.waitForExistence(timeout:10)); line.tap()
        // One tap per vertex, then the capsule's Done ends the track chain (editor-ux D1).
        canvas.coordinate(withNormalizedOffset:CGVector(dx:0.4,dy:0.4)).tap()
        canvas.coordinate(withNormalizedOffset:CGVector(dx:0.6,dy:0.6)).tap()
        let done = app.buttons["capsule-endObject"]
        XCTAssertTrue(done.waitForExistence(timeout:10)); done.tap()
        let enabled = NSPredicate(format:"isEnabled == true")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:enabled,object:undo)],timeout:15),.completed)
        XCTAssertTrue(edited.exists)
        // The new track is selected: the capsule's Properties puts the bar in edit mode (editor-ux F2), Done commits a second step.
        app.buttons["capsule-stopPlacing"].tap()
        app.buttons["cluster-properties"].tap()
        let width = app.textFields["library-field-Width"]
        XCTAssertTrue(width.waitForExistence(timeout:10))
        snap("library_properties",app,screen:true)
        for _ in 0..<5 where !width.isHittable { app.descendants(matching:.any)["library-properties-fields"].firstMatch.swipeUp() }
        width.tap(); width.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:12)+"8") // the whole value (now left aligned)
        snap("library_width_keyboard",app,screen:true)
        app.buttons["library-apply"].tap()
        let disabled = NSPredicate(format:"isEnabled == false")
        for _ in 0..<2 {
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:enabled,object:undo)],timeout:15),.completed)
            undo.tap()
        }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:disabled,object:undo)],timeout:15),.completed)
        XCTAssertFalse(edited.exists)
    }

    /// Editor-ux F2 through the hardware keyboard: a tap focuses the first field (iOS does not autofocus,
    /// see `LibraryEditBar.autofocuses`), Tab from a focused
    /// field applies (the bar shows the typed designator) and gives the canvas the keyboard back (its Tab enters edit mode
    /// again); Cancel drops the edits. XCUITest's Esc reaches neither the field nor the canvas here, so Esc is left to the owner. ↓/↑ between fields is not asserted: on the iPad simulator the arrows do not move keyboard focus after a tap
    /// (2026-11-07, B326; the system focus engine, not an app handler: `LibraryEditor` has no arrow handling).
    @MainActor
    func testLibraryEditModeKeyboard() throws {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let app = XCUIApplication(); app.launchArguments = ["-openProject",path,"-librarySelect","Pad","-libraryProperties","YES"]; app.launch()
        let designator = app.textFields["library-field-Designator"]
        func focused(_ field: XCUIElement) -> Bool {
            XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"hasKeyboardFocus == true"),object:field)],timeout:10) == .completed
        }
        func gone(_ element: XCUIElement) -> Bool {
            XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:element)],timeout:10) == .completed
        }
        XCTAssertTrue(designator.waitForExistence(timeout:30))
        designator.tap(); XCTAssertTrue(focused(designator))
        // A tap puts the caret in the field (no select-all since B274): the bar shows the designator with Z9 inside it.
        app.typeText("Z9")
        app.typeKey(.return,modifierFlags:[])
        XCTAssertTrue(gone(designator))
        let applied = app.staticTexts.matching(NSPredicate(format:"label CONTAINS 'Z9'")).firstMatch
        XCTAssertTrue(applied.waitForExistence(timeout:10))
        let appliedLabel = applied.label
        app.typeKey(.tab,modifierFlags:[])
        XCTAssertTrue(designator.waitForExistence(timeout:10))
        designator.tap(); XCTAssertTrue(focused(designator))
        app.typeText("X"); app.buttons["Cancel"].tap()
        XCTAssertTrue(gone(designator) && app.staticTexts[appliedLabel].exists)
        app.buttons["capsule-undo"].tap()
    }


    /// Exercise the library's nested importer through the real native folder picker, then cancel.
    @MainActor
    func testLibrarySaveFolderPickerCancel() throws {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let app = XCUIApplication()
        // The iPadOS 18 touch Commands menu (a newer OS has the menu bar) holds File > Grant Save Folder….
        app.launchArguments = ["-openProject",path,"-touchMenu","YES"]
        app.launch()
        let canvas = app.otherElements["Footprint canvas"]
        XCTAssertTrue(canvas.waitForExistence(timeout:30))
        let edited = app.buttons["Close \(URL(filePath:path).lastPathComponent), edited"]
        XCTAssertFalse(edited.exists)
        let file = app.buttons["touch-commands"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout:10)); file.tap()
        app.buttons["Grant Save Folder…"].tap()
        let cancel = app.buttons.matching(NSPredicate(format:"label IN %@ OR identifier IN %@",["Cancel","Annuler"],["Cancel","Annuler"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout:15))
        let open = app.buttons.matching(NSPredicate(format:"label IN %@",["Open","Ouvrir","Choose","Choisir"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout:10),"The native folder picker must expose its confirmation action")
        XCTAssertTrue(cancel.isHittable)
        XCTAssertFalse(canvas.isHittable,"The native document picker must be presented over the editor")
        cancel.tap()
        let returned = NSPredicate { _,_ in canvas.exists && canvas.isHittable && !cancel.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:returned,object:nil)],timeout:15),.completed)
        XCTAssertFalse(edited.exists)
        XCTAssertFalse(app.buttons["capsule-undo"].isEnabled)
    }

    /// The navigator's library rows: + adds an item (revealed through a sidebar search hiding it), a row's context menu renames
    /// and deletes it, the capsule undoes all three (the library's history, while the search field keeps the keyboard).
    /// LIBRARY_UI_ITEM names an item of the library (default: the generated fixture's "Footprint").
    @MainActor
    func testLibraryItemsAddRenameDeleteAndUndo() throws {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let app = XCUIApplication(); app.launchArguments = ["-openProject",path]; app.launch()
        XCTAssertTrue(app.otherElements["Footprint canvas"].waitForExistence(timeout:30))
        let item = ProcessInfo.processInfo.environment["LIBRARY_UI_ITEM"] ?? "Footprint"
        let add = app.buttons["library-add-item"], search = app.searchFields.firstMatch
        guard add.waitForExistence(timeout:10) else { throw XCTSkip("The navigator must be shown (iPad landscape)") }
        func waitCount(_ count: Int) {
            let predicate = NSPredicate { _,_ in add.value as? String == (count == 1 ? "1 item" : "\(count) items") }
            XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:15),.completed)
        }
        func menu(_ row: String,_ item: String) {
            let button = app.buttons[row].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout:10))
            // The iOS 27 context menu's items are not always Buttons in the accessibility tree: match any element. A press that
            // does not open the menu is retried with a longer one, then at the row's centre.
            let entry = app.descendants(matching:.any)[item].firstMatch
            let presses: [() -> Void] = [{ button.press(forDuration:1) }, { button.press(forDuration:2.5) },
                                         { button.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).press(forDuration:1.5) }]
            var opened = -1
            for (attempt,press) in presses.enumerated() { press(); if entry.waitForExistence(timeout:4) { opened = attempt; break } }
            print("MENU-PRESS \(row) \(item) opened by attempt \(opened)")
            XCTAssertTrue(opened >= 0, "context menu item \(item) missing:\n\(app.debugDescription)"); entry.tap()
        }
        // The generated fixture has one item; other libraries start from their own count.
        let loaded = NSPredicate { _,_ in (add.value as? String)?.hasSuffix(" items") == true || add.value as? String == "1 item" }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:loaded,object:nil)],timeout:15),.completed)
        let first = Int((add.value as? String)?.split(separator:" ")[0] ?? "") ?? 0
        search.tap(); search.typeText(item)
        add.tap()
        let prompt = app.alerts["Add Library Item"]
        XCTAssertTrue(prompt.waitForExistence(timeout:10)); prompt.textFields.firstMatch.typeText("QA-added"); prompt.buttons["Add"].tap()
        waitCount(first+1)
        XCTAssertTrue(app.buttons["QA-added"].firstMatch.waitForExistence(timeout:10), "Add clears a search that hides the new item")
        menu("QA-added","Rename…")
        let rename = app.alerts["Rename Library Item"]
        XCTAssertTrue(rename.waitForExistence(timeout:10))
        rename.textFields.firstMatch.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:40)+"QA-renamed")
        XCTAssertEqual(rename.textFields.firstMatch.value as? String,"QA-renamed")
        rename.buttons["Rename"].tap()
        XCTAssertTrue(app.buttons["QA-renamed"].firstMatch.waitForExistence(timeout:10)); waitCount(first+1)
        menu("QA-renamed","Delete…")
        let remove = app.buttons["Delete Item"]
        XCTAssertTrue(remove.waitForExistence(timeout:10)); remove.tap(); waitCount(first)
        let undo = app.buttons["capsule-undo"]
        search.tap(); search.typeText(item)
        undo.tap(); waitCount(first+1)
        XCTAssertEqual(search.value as? String, item, "The capsule's Undo leaves the focused search text alone")
        // The search is left alone, so it hides the restored name unless it names the library file: clear it to look.
        undo.tap(); search.tap(); search.typeText(String(repeating:XCUIKeyboardKey.delete.rawValue,count:item.count))
        XCTAssertTrue(app.buttons["QA-added"].firstMatch.waitForExistence(timeout:10))
        undo.tap(); waitCount(first)
        let clean = NSPredicate { _,_ in !undo.isEnabled && !app.buttons["Close \(URL(filePath:path).lastPathComponent), edited"].exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:clean,object:nil)],timeout:15),.completed)
    }

    /// A programmatic show (here -libraryItem, as Edit Original) expands the collapsed groups above the item's row.
    /// LIBRARY_UI_ITEM names an item of the library (default: the generated fixture's "Footprint").
    @MainActor
    func testLibraryItemRevealsThroughCollapsedGroups() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let item = env["LIBRARY_UI_ITEM"] ?? "Footprint"
        let app = XCUIApplication()
        app.launchArguments = ["-openProject",path,"-sidebarCollapsed","(\"free documents\",\"section.projects\")","-libraryItem",item]
        app.launch()
        XCTAssertTrue(app.otherElements["Footprint canvas"].waitForExistence(timeout:30))
        guard app.buttons["library-add-item"].waitForExistence(timeout:15) else { return XCTFail("The library's rows stay collapsed") }
        XCTAssertTrue(app.buttons[item].firstMatch.waitForExistence(timeout:10))
    }

    /// Every fact once (editor-ux Rules): the navigation title names the lone library's folder, not the tab; the bar shows one
    /// No Selection message; a lone library has no Nets section and the navigator no inert Filter picker.
    @MainActor
    func testLoneLibraryShowsEachFactOnce() throws {
        guard let path = ProcessInfo.processInfo.environment["LIBRARY_UI_FILE"] else { throw XCTSkip("LIBRARY_UI_FILE must name a generated PcbLib in the app container") }
        let app = XCUIApplication(); app.launchArguments = ["-openProject",path]; app.launch()
        XCTAssertTrue(app.otherElements["Footprint canvas"].waitForExistence(timeout:30))
        let url = URL(filePath:path)
        XCTAssertTrue(app.navigationBars[url.deletingLastPathComponent().lastPathComponent].waitForExistence(timeout:10))
        XCTAssertFalse(app.navigationBars[url.lastPathComponent].exists)
        XCTAssertTrue(app.staticTexts["No Selection"].waitForExistence(timeout:10))
        XCTAssertFalse(app.staticTexts["Select an object to see its properties."].exists)
        XCTAssertFalse(app.staticTexts["Nets"].exists)
        XCTAssertFalse(app.staticTexts["No schematic found in this project."].exists)
        XCTAssertFalse(app.buttons["Filter"].exists)
        snap("lone_library",app,screen:true)
    }

    /// Net Probe from the sidebar: long-press a power net and capture its context menu. Needs TEST_RUNNER_PROBE_PROJECT
    /// (a .PrjPcb path) and writes TEST_RUNNER_SCREENSHOT_DIR/step5-sidebar.png; skipped without them.
    @MainActor
    func testProbeSidebarMenu() throws {
        let env = ProcessInfo.processInfo.environment
        guard let project = env["PROBE_PROJECT"], let directory = env["SCREENSHOT_DIR"] else { throw XCTSkip("PROBE_PROJECT and SCREENSHOT_DIR not set") }
        let net = env["PROBE_NET"] ?? "+3V3"
        let app = XCUIApplication()
        app.launchArguments = ["-openProject", project, "-sidebarCollapsed", "(section.projects,nets.Buses)"]
        app.launch()
        let row = app.buttons[net].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        // The row enables once the project is compiled.
        let enabled = NSPredicate(format: "isEnabled == true")
        wait(for: [expectation(for: enabled, evaluatedWith: row)], timeout: 60)
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Probe Net"].waitForExistence(timeout: 10))
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("step5-sidebar.png"))
    }

    /// Editor-ux F11: the layer rail's set picker open, then (SHOT_SET) that set applied, as SCREENSHOT_DIR/layer-sets-open.png and
    /// layer-sets-applied.png. SHOT_ARGS: the launch arguments, one per line (a PCB or PcbLib tab); skipped without them.
    @MainActor
    func testLayerSetPicker() throws {
        let env = ProcessInfo.processInfo.environment
        guard let args = env["SHOT_ARGS"], let directory = env["SCREENSHOT_DIR"] else { throw XCTSkip("SHOT_ARGS and SCREENSHOT_DIR not set") }
        let app = XCUIApplication()
        app.launchArguments = args.components(separatedBy: "\n")
        app.launch()
        let picker = app.buttons["layer-sets"]
        XCTAssertTrue(picker.waitForExistence(timeout: 120))
        picker.tap()
        XCTAssertTrue(app.buttons["Save Layer Set…"].waitForExistence(timeout: 10))
        let folder = URL(fileURLWithPath: directory)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("layer-sets-open.png"))
        guard let name = env["SHOT_SET"] else { return }
        app.buttons[name].firstMatch.tap()
        XCTAssertTrue(app.buttons["Layer Set, \(name)"].waitForExistence(timeout: 10))
        sleep(2) // the canvas redraws
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appendingPathComponent("layer-sets-applied.png"))
    }

    /// Editor-ux G1, G2: a library tab's canvas zoomed (SHOT_ZOOM, a pinch scale, optional), then a menu of the selection bar
    /// open (SHOT_TAP, a field key such as Layer) or, without it, the bar scrolled to its end, as SCREENSHOT_DIR/bar.png.
    /// SHOT_ARGS: the launch arguments, one per line (a library tab with a selection); skipped without them.
    @MainActor
    func testLibraryBar() throws {
        let env = ProcessInfo.processInfo.environment
        guard let args = env["SHOT_ARGS"], let directory = env["SCREENSHOT_DIR"] else { throw XCTSkip("SHOT_ARGS and SCREENSHOT_DIR not set") }
        let app = XCUIApplication()
        app.launchArguments = args.components(separatedBy: "\n")
        app.launch()
        let kind = app.staticTexts["Kind"].firstMatch
        XCTAssertTrue(kind.waitForExistence(timeout: 120))
        if let scale = env["SHOT_ZOOM"].flatMap(Double.init) { app.descendants(matching: .any)["Footprint canvas"].firstMatch.pinch(withScale: scale, velocity: 4) }
        if let key = env["SHOT_TAP"] { app.buttons["library-field-" + key].tap() } else {
            // A drag, not a swipe: a swipe on selectable text selects it.
            let start = kind.coordinate(withNormalizedOffset: .zero)
            start.withOffset(CGVector(dx: 400, dy: 0)).press(forDuration: 0.1, thenDragTo: start)
        }
        sleep(2) // the menu opens, the canvas redraws
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("bar.png"))
    }

    /// Rule editor net finder: tick two nets, then tap Insert where it is drawn (a real touch, not an accessibility press);
    /// the query takes both names. `RULE_UI_PROJECT` names a disposable project copy in the app container whose first rule
    /// opens in the editor.
    @MainActor
    func testRuleFinderMultiInsert() throws {
        guard let path = ProcessInfo.processInfo.environment["RULE_UI_PROJECT"] else { throw XCTSkip("RULE_UI_PROJECT must name a project copy in the app container") }
        let app = XCUIApplication()
        app.launchArguments = ["-openProject", path, "-openDocument", "Design Rules", "-constraintsPage", "By Rule", "-select", ProcessInfo.processInfo.environment["RULE_UI_SELECT"] ?? "rule:*",
                               "-editRule", "YES", "-accessPrompt", "NO", "-ruleMenu", "netFinder"]
        app.launch()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'rule-finder-row-'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 180))
        let names = (0..<2).map { String(rows.element(boundBy: $0).identifier.dropFirst("rule-finder-row-".count)) }
        for i in 0..<2 { rows.element(boundBy: i).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let insert = app.buttons["rule-finder-insert"]
        XCTAssertTrue(insert.waitForExistence(timeout: 5) && insert.isEnabled)
        snap("rule_finder_picked", app, screen: true)
        insert.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let inserted = NSPredicate { _, _ in
            app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'rule-query-text-'")).allElementsBoundByIndex
                .contains { element in names.allSatisfy { element.label.contains("'\($0)'") } }
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: inserted, object: nil)], timeout: 10), .completed, "Insert did not add \(names)")
        XCTAssertFalse(app.otherElements["rule-finder-panel"].exists)
    }

    private func field(_ name: String, in value: String?) -> String? {
        value?.components(separatedBy: "; ").first { $0.hasPrefix(name + " ") }
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<8 where !element.isHittable { scroll.swipeUp() }
        for _ in 0..<8 where !element.isHittable { scroll.swipeDown() }
        XCTAssertTrue(element.isHittable, "Control is outside the viewport: \(element)")
    }

    @MainActor private func waitForFrame(_ canvas: XCUIElement, in app: XCUIApplication, differentFrom old: String? = nil, changedField: String? = nil) {
        let ready = NSPredicate { _, _ in
            guard let value = canvas.value as? String else { return false }
            guard value.hasPrefix("Rendered frame "), value != old else { return false }
            if let changedField {
                let prefix = changedField + " "
                return value.components(separatedBy: "; ").first { $0.hasPrefix(prefix) }
                    != old?.components(separatedBy: "; ").first { $0.hasPrefix(prefix) }
            }
            return true
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 15), .completed,
                       "No successful GPU frame for the requested view")
        XCTAssertFalse(app.staticTexts["render-error"].exists)
        XCTAssertTrue(canvas.frame.width > 100 && canvas.frame.height > 100)
    }

    @MainActor private func assertVisibleInk(_ canvas: XCUIElement) {
        let image = canvas.screenshot().image
        let width = 64, height = 64
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let cgImage = image.cgImage else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(rendered)
        let colorful = stride(from: 0, to: pixels.count, by: 4).filter { offset in
            let rgb = Array(pixels[offset..<(offset + 3)])
            return Int(rgb.max()!) - Int(rgb.min()!) > 30
        }.count
        XCTAssertGreaterThan(colorful, width * height / 100, "Canvas contains no visible colored PCB geometry")
    }

    @MainActor private func snap(_ name: String, _ app: XCUIApplication,screen: Bool = false) {
        XCTAssertFalse(app.staticTexts["render-error"].exists)
        let attachment = XCTAttachment(screenshot:screen ? XCUIScreen.main.screenshot() : app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif
}
