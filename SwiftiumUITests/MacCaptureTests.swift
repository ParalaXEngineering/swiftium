import XCTest

#if os(macOS)
/// Website screenshots of the real Mac app (tools/capture-mac.sh). One launch per shot, on the open-hardware
/// LimeSDR-USB 1v4 copy (or the SWIFTIUM_CAPTURE_PROJECT board) in SWIFTIUM_CAPTURE_DIR (the script passes it as TEST_RUNNER_SWIFTIUM_CAPTURE_DIR).
final class MacCaptureTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testCaptureMacShots() throws {
        let dir = ProcessInfo.processInfo.environment["SWIFTIUM_CAPTURE_DIR"]
            ?? NSTemporaryDirectory() + "swiftium-mac-check"
        let env = ProcessInfo.processInfo.environment
        let design = dir + "/limesdr-usb-1v4/design"
        // Another board for the project shots: SWIFTIUM_CAPTURE_PROJECT (.PrjPcb path), _SHEET, _BOARD, _OUTJOB (document names).
        let project = env["SWIFTIUM_CAPTURE_PROJECT"] ?? design + "/LimeSDR-USB_1v4.PrjPcb"
        guard FileManager.default.fileExists(atPath: project) else { throw XCTSkip("No project at \(project)") }

        let sheet = env["SWIFTIUM_CAPTURE_SHEET"] ?? "02_PowerDiagram.SchDoc", board = env["SWIFTIUM_CAPTURE_BOARD"] ?? "LimeSDR-USB_1v4.PcbDoc"
        let outJob = env["SWIFTIUM_CAPTURE_OUTJOB"] ?? "ExportGerbers.OutJob"
        shot("01-start-page", args: [])
        shot("02-schematic", args: ["-openProject", project, "-openDocument", quoted(sheet)])
        shot("03-pcb-2d", args: ["-openProject", project, "-openDocument", board], canvas: "PCB canvas")
        shot("04-pcb-3d", args: ["-openProject", project, "-openDocument", board, "-show3D", "YES"], canvas: "Zoom 3D in")
        shot("05-library", args: ["-openProject", design + "/Libraries/LimeMicroAltiumLib_pcbLib.PcbLib"], canvas: "Footprint canvas")

        // The user help (docs/user/img): the shot names are the image file names.
        shot("getting-started-1", args: [])
        shot("index-1", args: ["-openProject", project, "-openDocument", quoted(sheet)])
        shot("schematic-1", args: ["-openProject", project, "-openDocument", quoted(sheet), "-select", "part:*", "-properties", "YES"]) { app in
            // The selection waits for the project compile; the modal follows it.
            _ = app.sheets.firstMatch.waitForExistence(timeout: 120)
        }
        shot("pcb-1", args: ["-openProject", project, "-openDocument", board, "-showLayers", "YES"], canvas: "PCB canvas")
        shot("pcb-2", args: ["-openProject", project, "-openDocument", board], canvas: "PCB canvas") { app in
            // The status bar's violation count opens the sidebar (groups start collapsed); open the first group, then its
            // first row focuses a violation (the strip). Rows are numbered from 0.
            let count = app.descendants(matching: .any)["drc-count-capsule"]
            XCTAssertTrue(count.waitForExistence(timeout: 90)); count.click()
            let group = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'drc-group-'")).firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 120), "pcb-2: no violation group"); group.click()
            let row = app.descendants(matching: .any)["drc-row-0"]
            XCTAssertTrue(row.waitForExistence(timeout: 120), "pcb-2: no violation row"); row.click()
        }
        shot("workspace-and-commands-1", args: ["-openProject", project, "-openDocument", "(\"\(board)\",\"\(sheet)\")", "-select", "part:*"])
        shot("workspace-and-commands-2", args: ["-openProject", project, "-openDocument", quoted(sheet), "-openSequence", "P"])
        shot("outputs-1", args: ["-openProject", project, "-openDocument", outJob]) { app in
            let run = app.descendants(matching: .any)["outputs-generate-all"]
            XCTAssertTrue(run.waitForExistence(timeout: 60)); run.click()
            Thread.sleep(forTimeInterval: 5)
            let busy = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Generating'")).firstMatch
            for _ in 0..<240 { if !busy.exists { break }; Thread.sleep(forTimeInterval: 1) }
            // Select the Gerber output: the inspector shows its preview.
            // The row, not the "Gerber Files" text: the inspector's folder tree shows that text too.
            let gerber = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'output-row-'"))
                .containing(NSPredicate(format: "label == 'Gerber Files'")).firstMatch
            if gerber.waitForExistence(timeout: 10) { gerber.click(); Thread.sleep(forTimeInterval: 3) }
        }
        // A generated catalog (tools/capture-mac.sh prepares nothing: the capture folder holds catalog/catalog.sqlite and Starter.PrjTpl).
        shot("libraries-and-catalogs-1", args: ["-openCatalog", dir + "/catalog/catalog.sqlite"])
        shot("projects-and-templates-1", args: ["-openTemplate", dir + "/Starter.PrjTpl", "-templateCreate", "1", "-templateCreateLocation", dir + "/projects"])
    }

    /// A document name as an argument-domain string: a bare "[1] POWER.SchDoc" is not read as a plist string.
    private func quoted(_ name: String) -> String { "\"\(name)\"" }

    @MainActor
    private func shot(_ name: String, args: [String], canvas: String? = nil, act: ((XCUIApplication) -> Void)? = nil) {
        // SWIFTIUM_CAPTURE_ONLY=outputs-1,pcb-2 takes only those shots.
        if let only = ProcessInfo.processInfo.environment["SWIFTIUM_CAPTURE_ONLY"], !only.split(separator: ",").contains(Substring(name)) { return }
        let app = XCUIApplication()
        // An empty recent list (argument domain, old-style plist empty data): the owner's own projects never show. No
        // recovery offer either.
        app.launchArguments = args + ["-recentDocuments", "<>", "-skipRecovery", "YES"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30), "\(name): no window")
        // The 2D canvases are other elements; the 3D pane is found by its zoom button.
        if let canvas { XCTAssertTrue(app.descendants(matching: .any)[canvas].waitForExistence(timeout: 60), "\(name): no \(canvas)") }
        // ponytail: fixed settle time for the Metal frame and the project compile; poll the canvas value if it proves flaky.
        Thread.sleep(forTimeInterval: args.isEmpty ? 3 : 12)
        app.activate()
        if let act { act(app); Thread.sleep(forTimeInterval: 3) }
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }
}
#endif
