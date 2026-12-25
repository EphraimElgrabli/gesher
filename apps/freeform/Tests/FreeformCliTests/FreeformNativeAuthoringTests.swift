import Foundation
@testable import FreeformCore
import GesherKit
import GesherPlatform
import XCTest

@testable import FreeformCli

/// End-to-end native authoring and lifecycle tests against an isolated temporary Freeform store.
/// Never touches the user's real group container or personal boards.
final class FreeformNativeAuthoringTests: XCTestCase {
    private var tempHome: URL!
    private var restoreContainerLookup: (() -> Void)?

    override func setUpWithError() throws {
        guard FreeformNativeBridge.status().isAvailable else {
            throw XCTSkip("Native Freeform authoring is not available on this Freeform build.")
        }
        tempHome = FileManager.default.temporaryDirectory.appendingPathComponent(
            "QA-gesher-native-\(UUID().uuidString)", isDirectory: true)
        let boardsDir = tempHome.appendingPathComponent(
            "Library/Group Containers/group.com.apple.freeform/Boards", isDirectory: true)
        try FileManager.default.createDirectory(at: boardsDir, withIntermediateDirectories: true)
        try redirectSideStore(to: boardsDir.deletingLastPathComponent())
        // Bootstrap an empty native boards.db in the isolated directory using Freeform's own store.
        let bridge = try FreeformNativeBridge.load()
        try bridge.withStore(at: boardsDir) { _ in }
    }

    private func redirectSideStore(to container: URL) throws {
        let selector = #selector(FileManager.containerURL(forSecurityApplicationGroupIdentifier:))
        let method = try XCTUnwrap(class_getInstanceMethod(FileManager.self, selector))
        let original = method_getImplementation(method)
        typealias Lookup = @convention(c) (FileManager, Selector, NSString) -> NSURL?
        let lookup = unsafeBitCast(original, to: Lookup.self)
        let fixture: @convention(block) (FileManager, NSString) -> NSURL? = { manager, identifier in
            if identifier == "group.com.apple.freeform" { return container as NSURL }
            return lookup(manager, selector, identifier)
        }
        let replacement = imp_implementationWithBlock(fixture)
        method_setImplementation(method, replacement)
        restoreContainerLookup = {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
    }

    override func tearDownWithError() throws {
        restoreContainerLookup?()
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
    }

    private func makeContext(
        appRunning: Bool = false, hasVisibleWindows: Bool? = nil, isAppActive: Bool = false,
        liveRefreshEnabled: Bool = false, terminateApp: @escaping () -> Bool = { true },
        reopenApp: @escaping (String?, Bool) -> Void = { _, _ in }
    ) -> FreeformContext {
        let visible = hasVisibleWindows ?? appRunning
        let store = FreeformStore(home: tempHome)
        let writer = FreeformWriter(
            store: store, isAppRunning: { appRunning }, hasVisibleWindows: { visible },
            isAppActive: { isAppActive }, liveRefreshEnabled: { liveRefreshEnabled },
            terminateApp: terminateApp, reopenApp: reopenApp)
        return FreeformContext(
            store: store,
            writer: writer,
            authoringAvailable: {
                (!appRunning || !visible || liveRefreshEnabled) && FreeformNativeBridge.status().isAvailable
            },
            launchApp: {},
            importTimeout: 1)
    }

    private func run(
        _ args: [String], appRunning: Bool = false, hasVisibleWindows: Bool? = nil, isAppActive: Bool = false,
        liveRefreshEnabled: Bool = false, terminateApp: @escaping () -> Bool = { true },
        reopenApp: @escaping (String?, Bool) -> Void = { _, _ in }
    ) -> (Int32, JSONValue?, String) {
        let context = makeContext(
            appRunning: appRunning, hasVisibleWindows: hasVisibleWindows, isAppActive: isAppActive,
            liveRefreshEnabled: liveRefreshEnabled, terminateApp: terminateApp, reopenApp: reopenApp)
        var out = ""
        let code = FreeformApp.make(context: { context }).run(args, stdout: { out = $0 }, stderr: { _ in })
        return (code, try? JSONDecoder().decode(JSONValue.self, from: Data(out.utf8)), out)
    }

    func testTableImageRejectsInvalidTargetsWithoutChangingBoard() throws {
        let (_, created, _) = run(["boards", "create", "QA-gesher-table-image"])
        let board = try XCTUnwrap(created?["board"]?["id"]?.stringValue)
        let (_, added, _) = run(["items", "add-table", board, "--cells", #"[["Model","Photo"],["First",""]]"#])
        let table = try XCTUnwrap(added?["item"]?["id"]?.stringValue)
        let (_, shape, _) = run(["items", "add-shape", board, "--text", "Shape", "--x", "50", "--y", "100"])
        let shapeID = try XCTUnwrap(shape?["item"]?["id"]?.stringValue)
        let revision = try XCTUnwrap(shape?["revision"]?.stringValue)
        let command = ["items", "table-attach-image", board, "--item", table, "--row", "1", "--column", "1", "--image"]
        XCTAssertEqual(run(command + [table]).0, 64)
        XCTAssertEqual(run(command + [shapeID]).0, 64)
        XCTAssertEqual(run(command + [shapeID, "--if-revision", "stale"]).1?["error"]?["code"], "revision_mismatch")
        let invalid = ["items", "table-attach-image", board, "--item", table, "--row", "2", "--column", "0", "--image"]
        XCTAssertEqual(run(invalid + [UUID().uuidString]).0, 64)
        let (_, result, _) = run(["items", "table-get", board, "--item", table])
        XCTAssertEqual(result?["revision"]?.stringValue, revision)
        XCTAssertEqual(result?["table"]?["images"], .array([]))
        XCTAssertEqual(result?["table"]?["cells"], .array([.array(["Model", "Photo"]), .array(["First", ""])]))
    }

    func testAddTableRowPreservesExistingRowsAndAllowsEditingBlankCells() throws {
        if try FreeformNativeBridge.load().offsets.tableRow == nil {
            throw XCTSkip("Table row insertion is not verified for this Freeform build.")
        }
        let (createCode, created, createOutput) = run(["boards", "create", "QA-gesher-table-row"])
        XCTAssertEqual(createCode, 0, createOutput)
        let board = try XCTUnwrap(created?["board"]?["id"]?.stringValue)
        let (addCode, added, addOutput) = run([
            "items", "add-table", board, "--cells", #"[["Model","Status"],["First","Open"]]"#,
        ])
        XCTAssertEqual(addCode, 0, addOutput)
        let table = try XCTUnwrap(added?["item"]?["id"]?.stringValue)
        let command = ["items", "table-add-row", board, "--item", table]
        let revision = try XCTUnwrap(added?["revision"]?.stringValue)
        let (appendCode, appended, appendOutput) = run(command + ["--cell", "Last", "--if-revision", revision])
        XCTAssertEqual(appendCode, 0, appendOutput)
        XCTAssertEqual(appended?["table"]?["id"], .string(table))
        XCTAssertNotEqual(appended?["revision"]?.stringValue, revision)
        let (staleCode, staleJSON, _) = run(command + ["--if-revision", revision])
        XCTAssertEqual(staleCode, 1)
        XCTAssertEqual(staleJSON?["error"]?["code"], "revision_mismatch")
        XCTAssertEqual(
            appended?["table"]?["cells"],
            .array([.array(["Model", "Status"]), .array(["First", "Open"]), .array(["Last", ""])]))

        let (insertCode, _, insertOutput) = run(command + ["--row", "1"])
        XCTAssertEqual(insertCode, 0, insertOutput)
        let (editCode, _, editOutput) = run([
            "items", "table-set-cell", board, "--item", table, "--row", "1", "--column", "1", "--text", "Ready",
        ])
        XCTAssertEqual(editCode, 0, editOutput)
        let (invalidIndexCode, _, _) = run(command + ["--row", "5"])
        XCTAssertEqual(invalidIndexCode, 64)
        let (tooManyCellsCode, _, _) = run(command + ["--cell", "one", "--cell", "two", "--cell", "three"])
        XCTAssertEqual(tooManyCellsCode, 64)
        let (readCode, saved, readOutput) = run(["items", "table-get", board, "--item", table])
        XCTAssertEqual(readCode, 0, readOutput)
        XCTAssertEqual(
            saved?["table"]?["cells"],
            .array([
                .array(["Model", "Status"]), .array(["", "Ready"]), .array(["First", "Open"]), .array(["Last", ""]),
            ]))
    }

    /// Issue #1 Acceptance Criterion 1: create a board with 5 separately editable nodes at requested
    /// coordinates and 4 bound connectors, read back exact values, edit one node's text/color/position,
    /// delete one node with documented connector behavior, and confirm unrelated items are unchanged.
    func testFiveNodesFourBoundConnectorsEditAndDeleteLifecycle() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-ac1"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        // 1. Add 5 separately editable nodes (including Hebrew RTL text) at explicit coordinates.
        let (n1Code, n1JSON, n1Out) = run([
            "items", "add-text", boardID, "--text", "כותרת בעברית", "--x", "100", "--y", "80", "--width", "240",
            "--height", "60",
        ])
        XCTAssertEqual(n1Code, 0, n1Out)
        let n1 = try XCTUnwrap(n1JSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(n1JSON?["item"]?["type"], "text")
        XCTAssertEqual(n1JSON?["item"]?["text"], "כותרת בעברית")
        XCTAssertEqual(n1JSON?["item"]?["x"], 100)
        XCTAssertEqual(n1JSON?["item"]?["y"], 80)

        let (n2Code, n2JSON, n2Out) = run([
            "items", "add-shape", boardID, "--shape", "rounded_rectangle", "--text", "Service A", "--x", "100", "--y",
            "220", "--width", "220", "--height", "120", "--fill", "#3B82F6",
        ])
        XCTAssertEqual(n2Code, 0, n2Out)
        let n2 = try XCTUnwrap(n2JSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(n2JSON?["item"]?["type"], "shape")
        XCTAssertEqual(n2JSON?["item"]?["text"], "Service A")
        XCTAssertEqual(n2JSON?["item"]?["fill"], "#3B82F6")

        let (n3Code, n3JSON, n3Out) = run([
            "items", "add-shape", boardID, "--shape", "diamond", "--text", "Valid?", "--x", "420", "--y", "220",
            "--width", "180", "--height", "120", "--fill", "orange",
        ])
        XCTAssertEqual(n3Code, 0, n3Out)
        let n3 = try XCTUnwrap(n3JSON?["item"]?["id"]?.stringValue)

        let (n4Code, n4JSON, n4Out) = run([
            "items", "add-sticky", boardID, "--text", "פתקית עברית", "--x", "700", "--y", "100", "--fill", "yellow",
        ])
        XCTAssertEqual(n4Code, 0, n4Out)
        let n4 = try XCTUnwrap(n4JSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(n4JSON?["item"]?["type"], "sticky")
        XCTAssertEqual(n4JSON?["item"]?["text"], "פתקית עברית")

        let (n5Code, n5JSON, n5Out) = run([
            "items", "add-shape", boardID, "--shape", "circle", "--text", "Done", "--x", "700", "--y", "340", "--width",
            "140", "--height", "140", "--fill", "green",
        ])
        XCTAssertEqual(n5Code, 0, n5Out)
        let n5 = try XCTUnwrap(n5JSON?["item"]?["id"]?.stringValue)

        // 2. Add 4 bound connectors.
        var connectorIDs: [String] = []
        for (from, to) in [(n1, n2), (n2, n3), (n3, n4), (n3, n5)] {
            let (cCode, cJSON, cOut) = run(["items", "connect", boardID, "--from", from, "--to", to])
            XCTAssertEqual(cCode, 0, cOut)
            XCTAssertEqual(cJSON?["item"]?["type"], "connector")
            XCTAssertEqual(cJSON?["item"]?["from"]?.stringValue, from)
            XCTAssertEqual(cJSON?["item"]?["to"]?.stringValue, to)
            connectorIDs.append(try XCTUnwrap(cJSON?["item"]?["id"]?.stringValue))
        }

        // 3. Read back all 9 items via items list and check pagination.
        let (listCode, listJSON, listOut) = run(["items", "list", boardID])
        XCTAssertEqual(listCode, 0, listOut)
        XCTAssertEqual(listJSON?["total"], 9)
        XCTAssertEqual(listJSON?["items"]?.arrayValue?.count, 9)
        let revisionBeforeEdit = try XCTUnwrap(listJSON?["revision"]?.stringValue)

        let (pageCode, pageJSON, pageOut) = run(["items", "list", boardID, "--limit", "4", "--offset", "2"])
        XCTAssertEqual(pageCode, 0, pageOut)
        XCTAssertEqual(pageJSON?["total"], 9)
        XCTAssertEqual(pageJSON?["offset"], 2)
        XCTAssertEqual(pageJSON?["more"], 3)
        XCTAssertEqual(pageJSON?["items"]?.arrayValue?.count, 4)

        // 4. Update node 2's text, fill color and position with optimistic concurrency check.
        let (updCode, updJSON, updOut) = run([
            "items", "update", boardID, "--item", n2, "--text", "API Gateway", "--fill", "#EF4444", "--x", "150",
            "--y", "260", "--if-revision", revisionBeforeEdit,
        ])
        XCTAssertEqual(updCode, 0, updOut)
        XCTAssertEqual(updJSON?["item"]?["text"], "API Gateway")
        XCTAssertEqual(updJSON?["item"]?["fill"], "#EF4444")
        XCTAssertEqual(updJSON?["item"]?["x"], 150)
        XCTAssertEqual(updJSON?["item"]?["y"], 260)

        // Stale revision must fail cleanly with revision_mismatch.
        let (staleCode, staleJSON, staleOut) = run([
            "items", "update", boardID, "--item", n2, "--x", "999", "--if-revision", revisionBeforeEdit,
        ])
        XCTAssertEqual(staleCode, 1, staleOut)
        XCTAssertEqual(staleJSON?["error"]?["code"], "revision_mismatch")

        // 5. Delete node 4 and verify unrelated items remain intact.
        let (delCode, delJSON, delOut) = run(["items", "delete", boardID, "--item", n4])
        XCTAssertEqual(delCode, 0, delOut)
        XCTAssertEqual(delJSON?["deleted"]?.arrayValue?.first?.stringValue, n4)

        let (afterCode, afterJSON, afterOut) = run(["items", "list", boardID])
        XCTAssertEqual(afterCode, 0, afterOut)
        let remaining = afterJSON?["items"]?.arrayValue ?? []
        XCTAssertFalse(remaining.contains { $0["id"]?.stringValue == n4 })
        let remainingN1 = try XCTUnwrap(remaining.first { $0["id"]?.stringValue == n1 })
        XCTAssertEqual(remainingN1["text"], "כותרת בעברית")
        XCTAssertEqual(remainingN1["x"], 100)
        let remainingN2 = try XCTUnwrap(remaining.first { $0["id"]?.stringValue == n2 })
        XCTAssertEqual(remainingN2["text"], "API Gateway")
        XCTAssertEqual(remainingN2["fill"], "#EF4444")
        let remainingN5 = try XCTUnwrap(remaining.first { $0["id"]?.stringValue == n5 })
        XCTAssertEqual(remainingN5["text"], "Done")
    }

    func testBatchDiagramAutoLayoutAndExplicitCoordinates() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-diagram"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        let spec =
            #"{"direction":"left-right","nodes":[{"key":"root","type":"shape","shape":"rounded_rectangle","text":"Start","fill":"blue"},{"key":"a","type":"shape","shape":"diamond","text":"Branch A","fill":"orange"},{"key":"b","type":"sticky","text":"Note B","fill":"yellow"},{"key":"c","type":"text","text":"End"}],"edges":[{"from":"root","to":"a"},{"from":"root","to":"b"},{"from":"a","to":"c"}]}"#
        let (code, json, out) = run(["diagram", "create", boardID, "--spec", spec])
        XCTAssertEqual(code, 0, out)
        let nodes = try XCTUnwrap(json?["nodes"]?.objectValue)
        XCTAssertEqual(nodes.count, 4)
        let edges = try XCTUnwrap(json?["edges"]?.arrayValue)
        XCTAssertEqual(edges.count, 3)

        // Verify left-to-right layered auto-layout placed layer 1 to the right of root (layer 0), and layer 2 to the right of layer 1.
        let rootX = try XCTUnwrap(nodes["root"]?["x"]?.doubleValue)
        let aX = try XCTUnwrap(nodes["a"]?["x"]?.doubleValue)
        let cX = try XCTUnwrap(nodes["c"]?["x"]?.doubleValue)
        XCTAssertLessThan(rootX, aX)
        XCTAssertLessThan(aX, cX)

        // Verify edges are actually bound to the created node IDs.
        let rootID = try XCTUnwrap(nodes["root"]?["id"]?.stringValue)
        let aID = try XCTUnwrap(nodes["a"]?["id"]?.stringValue)
        XCTAssertTrue(edges.contains { $0["from"]?.stringValue == rootID && $0["to"]?.stringValue == aID })
    }

    func testBoardLifecycleRenameFavoriteDeleteRestore() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-life"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        let (renCode, renJSON, renOut) = run(["boards", "rename", boardID, "--title", "QA-gesher-renamed"])
        XCTAssertEqual(renCode, 0, renOut)
        XCTAssertEqual(renJSON?["board"]?["title"], "QA-gesher-renamed")

        let (favCode, favJSON, favOut) = run(["boards", "favorite", boardID])
        XCTAssertEqual(favCode, 0, favOut)
        XCTAssertEqual(favJSON?["board"]?["favorite"], true)

        let (unfavCode, unfavJSON, unfavOut) = run(["boards", "favorite", boardID, "--off"])
        XCTAssertEqual(unfavCode, 0, unfavOut)
        XCTAssertEqual(unfavJSON?["board"]?["favorite"], false)

        let (delCode, delJSON, delOut) = run(["boards", "delete", "QA-gesher-renamed"])
        XCTAssertEqual(delCode, 0, delOut)
        XCTAssertEqual(delJSON?["board"]?["deleted"], true)

        let (listActiveCode, listActiveJSON, _) = run(["boards", "list"])
        XCTAssertEqual(listActiveCode, 0)
        XCTAssertFalse((listActiveJSON?["boards"]?.arrayValue ?? []).contains { $0["id"]?.stringValue == boardID })

        let (restCode, restJSON, restOut) = run(["boards", "restore", boardID])
        XCTAssertEqual(restCode, 0, restOut)
        XCTAssertNil(restJSON?["board"]?["deleted"])
    }

    func testLockedProtectionDuplicateGroupUngroupAlignAndAppRunningGuard() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-ops"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        let (_, s1JSON, _) = run(["items", "add-shape", boardID, "--text", "One", "--x", "50", "--y", "100"])
        let (_, s2JSON, _) = run(["items", "add-shape", boardID, "--text", "Two", "--x", "350", "--y", "260"])
        let s1 = try XCTUnwrap(s1JSON?["item"]?["id"]?.stringValue)
        let s2 = try XCTUnwrap(s2JSON?["item"]?["id"]?.stringValue)

        // Lock item 1 -> subsequent update or delete must be refused with item_locked until unlocked.
        let (lockCode, lockJSON, lockOut) = run(["items", "update", boardID, "--item", s1, "--locked", "true"])
        XCTAssertEqual(lockCode, 0, lockOut)
        XCTAssertEqual(lockJSON?["item"]?["locked"], true)

        let (blockedUpdCode, blockedUpdJSON, _) = run(["items", "update", boardID, "--item", s1, "--x", "99"])
        XCTAssertEqual(blockedUpdCode, 1)
        XCTAssertEqual(blockedUpdJSON?["error"]?["code"], "item_locked")

        let (blockedDelCode, blockedDelJSON, _) = run(["items", "delete", boardID, "--item", s1])
        XCTAssertEqual(blockedDelCode, 1)
        XCTAssertEqual(blockedDelJSON?["error"]?["code"], "item_locked")

        let (unlockCode, unlockJSON, _) = run(["items", "update", boardID, "--item", s1, "--locked", "false"])
        XCTAssertEqual(unlockCode, 0)
        XCTAssertNil(unlockJSON?["item"]?["locked"])

        // Align top: both items share y == 100.
        let (alignCode, alignJSON, alignOut) = run([
            "items", "align", boardID, "--item", s1, "--item", s2, "--mode", "top",
        ])
        XCTAssertEqual(alignCode, 0, alignOut)
        for item in alignJSON?["items"]?.arrayValue ?? [] {
            XCTAssertEqual(item["y"], 100)
        }

        // Duplicate item 1 with offset.
        let (dupCode, dupJSON, dupOut) = run([
            "items", "duplicate", boardID, "--item", s1, "--dx", "40", "--dy", "60",
        ])
        XCTAssertEqual(dupCode, 0, dupOut)
        XCTAssertEqual(dupJSON?["items"]?.arrayValue?.count, 1)
        XCTAssertEqual(dupJSON?["items"]?.arrayValue?.first?["x"], 90)
        XCTAssertEqual(dupJSON?["items"]?.arrayValue?.first?["y"], 160)

        // Group and ungroup items 1 & 2.
        let (grpCode, grpJSON, grpOut) = run(["items", "group", boardID, "--item", s1, "--item", s2])
        XCTAssertEqual(grpCode, 0, grpOut)
        let groupID = try XCTUnwrap(grpJSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(grpJSON?["item"]?["type"], "group")

        let (ungrpCode, ungrpJSON, ungrpOut) = run(["items", "ungroup", boardID, "--group", groupID])
        XCTAssertEqual(ungrpCode, 0, ungrpOut)
        XCTAssertEqual(ungrpJSON?["items"]?.arrayValue?.count, 2)

        // Writes while Freeform.app is running must fail cleanly with app_running.
        let (runCode, runJSON, _) = run(
            ["items", "add-text", boardID, "--text", "Blocked"], appRunning: true)
        XCTAssertEqual(runCode, 1)
        XCTAssertEqual(runJSON?["error"]?["code"], "app_running")
    }

    func testTablesDescriptionsReplaceShapeScenesFoldersAndExport() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-p1"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        // 1. Add native table (with RTL)
        let (tCode, tJSON, tOut) = run([
            "items", "add-table", boardID, "--rows", "3", "--columns", "4", "--x", "100", "--y", "100", "--rtl",
        ])
        XCTAssertEqual(tCode, 0, tOut)
        XCTAssertEqual(tJSON?["item"]?["type"], "table")

        // 2. Add shape, then replace shape kind & set accessibility description
        let (_, sJSON, _) = run([
            "items", "add-shape", boardID, "--shape", "rectangle", "--text", "Component", "--x", "100", "--y", "380",
            "--fill", "blue",
        ])
        let shapeID = try XCTUnwrap(sJSON?["item"]?["id"]?.stringValue)
        let (updCode, updJSON, updOut) = run([
            "items", "update", boardID, "--item", shapeID, "--shape", "star", "--description", "Core service node",
        ])
        XCTAssertEqual(updCode, 0, updOut)
        XCTAssertEqual(updJSON?["item"]?["description"], "Core service node")

        // 3. Scenes CRUD: create, list, update, delete
        let (scCreateCode, scCreateJSON, scCreateOut) = run([
            "scenes", "create", boardID, "--name", "Overview", "--x", "0", "--y", "0", "--width", "1000", "--height",
            "700",
        ])
        XCTAssertEqual(scCreateCode, 0, scCreateOut)
        let sceneID = try XCTUnwrap(scCreateJSON?["scene"]?["id"]?.stringValue)
        XCTAssertEqual(scCreateJSON?["scene"]?["name"], "Overview")

        let (scListCode, scListJSON, scListOut) = run(["scenes", "list", boardID])
        XCTAssertEqual(scListCode, 0, scListOut)
        XCTAssertEqual(scListJSON?["scenes"]?.arrayValue?.count, 1)

        let (scUpdCode, scUpdJSON, scUpdOut) = run([
            "scenes", "update", boardID, "--scene", sceneID, "--name", "Architecture", "--width", "1400",
        ])
        XCTAssertEqual(scUpdCode, 0, scUpdOut)
        XCTAssertEqual(scUpdJSON?["scene"]?["name"], "Architecture")
        XCTAssertEqual(scUpdJSON?["scene"]?["width"], 1400)

        let (scDelCode, scDelJSON, scDelOut) = run(["scenes", "delete", boardID, "--scene", sceneID])
        XCTAssertEqual(scDelCode, 0, scDelOut)
        XCTAssertEqual(scDelJSON?["deletedScene"]?.stringValue, sceneID)
        let (_, scAfterJSON, _) = run(["scenes", "list", boardID])
        XCTAssertEqual(scAfterJSON?["scenes"]?.arrayValue?.count, 0)

        // 4. Native PDF & PNG export via CRLCanvasImager (works even when appRunning == true!)
        let pdfPath = tempHome.appendingPathComponent("out.pdf").path
        let pngPath = tempHome.appendingPathComponent("out.png").path
        let (pdfCode, pdfJSON, pdfOut) = run(
            ["boards", "export", boardID, "--output", pdfPath, "--kind", "pdf"], appRunning: true)
        XCTAssertEqual(pdfCode, 0, pdfOut)
        XCTAssertGreaterThan(pdfJSON?["bytes"]?.doubleValue ?? 0, 100)
        let pdfBytes = try Data(contentsOf: URL(fileURLWithPath: pdfPath))
        XCTAssertTrue(pdfBytes.starts(with: Array("%PDF-".utf8)))

        let (pngCode, pngJSON, pngOut) = run(
            ["boards", "export", boardID, "--output", pngPath, "--kind", "png"], appRunning: true)
        XCTAssertEqual(pngCode, 0, pngOut)
        XCTAssertGreaterThan(pngJSON?["bytes"]?.doubleValue ?? 0, 100)
        let pngBytes = try Data(contentsOf: URL(fileURLWithPath: pngPath))
        XCTAssertTrue(pngBytes.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        // 5. Folders list returns valid JSON array
        let (fCode, fJSON, fOut) = run(["folders", "list"])
        XCTAssertEqual(fCode, 0, fOut)
        XCTAssertNotNil(fJSON?["folders"]?.arrayValue)
    }

    /// Populated table creation with Hebrew RTL cells, readback via items table-get (even while Freeform is open),
    /// and in-place single-cell editing preserving the exact table UUID.
    func testPopulatedTableReadAndInPlaceCellEditing() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-tables"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        let cellsArg = #"[["משימה","סטטוס"],["אימות","בתהליך"],["עיצוב","פתוח"]]"#
        let (addCode, addJSON, addOut) = run([
            "items", "add-table", boardID, "--cells", cellsArg, "--x", "120", "--y", "140", "--rtl",
        ])
        XCTAssertEqual(addCode, 0, addOut)
        let tableID = try XCTUnwrap(addJSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(addJSON?["item"]?["type"], "table")

        // Read table cells even when Freeform is open (read-only snapshot copy).
        let (getCode, getJSON, getOut) = run(["items", "table-get", boardID, "--item", tableID], appRunning: true)
        XCTAssertEqual(getCode, 0, getOut)
        XCTAssertEqual(getJSON?["table"]?["id"]?.stringValue, tableID)
        XCTAssertEqual(getJSON?["table"]?["rows"], 3)
        XCTAssertEqual(getJSON?["table"]?["columns"], 2)
        XCTAssertNotNil(getJSON?["table"]?["rtl"])
        XCTAssertEqual(
            getJSON?["table"]?["cells"],
            .array([
                .array(["משימה", "סטטוס"]),
                .array(["אימות", "בתהליך"]),
                .array(["עיצוב", "פתוח"]),
            ]))

        // Edit cell (1, 1) in place and verify table UUID and sibling cells stay intact.
        let (setCode, setJSON, setOut) = run([
            "items", "table-set-cell", boardID, "--item", tableID, "--row", "1", "--column", "1", "--text", "הושלם",
        ])
        XCTAssertEqual(setCode, 0, setOut)
        XCTAssertEqual(setJSON?["table"]?["id"]?.stringValue, tableID)
        XCTAssertEqual(
            setJSON?["table"]?["cells"],
            .array([
                .array(["משימה", "סטטוס"]),
                .array(["אימות", "הושלם"]),
                .array(["עיצוב", "פתוח"]),
            ]))

        // Read back freshly from disk to verify persistence.
        let (afterCode, afterJSON, afterOut) = run(["items", "table-get", boardID, "--item", tableID])
        XCTAssertEqual(afterCode, 0, afterOut)
        XCTAssertEqual(afterJSON?["table"]?["cells"]?.arrayValue?[1].arrayValue?[1], "הושלם")

        // Out-of-bounds cell index returns invalid argument (64).
        let (oobCode, _, _) = run([
            "items", "table-set-cell", boardID, "--item", tableID, "--row", "9", "--column", "0", "--text", "bad",
        ])
        XCTAssertEqual(oobCode, 64)
    }

    /// Rich text styling on text boxes and sticky notes, plus persistent board appearance toggles.
    func testRichTextStylingAndBoardAppearance() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-style"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        let (tCode, tJSON, tOut) = run([
            "items", "add-text", boardID, "--text", "כותרת ראשית", "--x", "100", "--y", "100", "--font-size", "28",
            "--bold", "--italic", "--underline", "--text-color", "#2563EB", "--align", "right",
        ])
        XCTAssertEqual(tCode, 0, tOut)
        XCTAssertEqual(tJSON?["item"]?["text"], "כותרת ראשית")

        let (sCode, sJSON, sOut) = run([
            "items", "add-sticky", boardID, "--text", "פתק מודגש", "--x", "420", "--y", "100", "--fill", "yellow",
            "--font-size", "20", "--bold", "--text-color", "black",
        ])
        XCTAssertEqual(sCode, 0, sOut)
        XCTAssertEqual(sJSON?["item"]?["text"], "פתק מודגש")

        let (ap1Code, ap1JSON, ap1Out) = run([
            "boards", "appearance", boardID, "--dot-grid", "false", "--connector-mode", "true",
        ])
        XCTAssertEqual(ap1Code, 0, ap1Out)
        XCTAssertEqual(ap1JSON?["board"]?["dotGrid"], false)
        XCTAssertEqual(ap1JSON?["board"]?["connectorMode"], true)

        // Toggling only dot-grid preserves connectorMode.
        let (ap2Code, ap2JSON, ap2Out) = run(["boards", "appearance", boardID, "--dot-grid", "true"])
        XCTAssertEqual(ap2Code, 0, ap2Out)
        XCTAssertEqual(ap2JSON?["board"]?["dotGrid"], true)
        XCTAssertEqual(ap2JSON?["board"]?["connectorMode"], true)
    }

    /// Background-idle Freeform (running with no visible windows) is closed cleanly before writing,
    /// while an open visible window is never interrupted.
    func testIdleBackgroundAutoCloseVsVisibleWindow() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-idle"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        var terminatedCount = 0
        let (idleCode, _, idleOut) = run(
            ["items", "add-text", boardID, "--text", "Auto-closed idle"],
            appRunning: true, hasVisibleWindows: false,
            terminateApp: {
                terminatedCount += 1
                return true
            })
        XCTAssertEqual(idleCode, 0, idleOut)
        XCTAssertEqual(terminatedCount, 1)

        var blockedTerminatedCount = 0
        let (visCode, visJSON, visOut) = run(
            ["items", "add-text", boardID, "--text", "Blocked by window"],
            appRunning: true, hasVisibleWindows: true,
            terminateApp: {
                blockedTerminatedCount += 1
                return true
            })
        XCTAssertEqual(visCode, 1, visOut)
        XCTAssertEqual(visJSON?["error"]?["code"], "app_running")
        XCTAssertEqual(blockedTerminatedCount, 0)
    }

    /// Verifies that the cross-generational Mach-O structural anchor scanner locates the exact same
    /// function offsets as the verified build table on this Mac's Freeform binary.
    func testGenerationalAnchorDiscoveryMatchesVerifiedBuild() throws {
        let bridge = try FreeformNativeBridge.load()
        XCTAssertEqual(bridge.resolutionMode, .verifiedBuild)
        let discovered = try XCTUnwrap(FreeformNativeBridge.discoverAnchors(imageBase: bridge.base))
        XCTAssertEqual(discovered.fetchBoards, bridge.offsets.fetchBoards)
        XCTAssertEqual(discovered.setFavorite, bridge.offsets.setFavorite)
        XCTAssertEqual(discovered.setCanvasDotGrid, bridge.offsets.setCanvasDotGrid)
        XCTAssertEqual(discovered.setConnectorMode, bridge.offsets.setConnectorMode)
        XCTAssertEqual(discovered.deleteBoard, bridge.offsets.deleteBoard)
        XCTAssertEqual(discovered.undeleteBoard, bridge.offsets.undeleteBoard)
        XCTAssertEqual(discovered.appendPendingChanges, bridge.offsets.appendPendingChanges)
    }

    /// Quick Refresh closes a visible Freeform window, applies the native write, and reopens directly
    /// to the edited/created board without stealing focus (and recovers the window on mid-write errors).
    func testQuickRefreshLifecycleFocusRecoveryAndConfig() throws {
        // 1. Create a board while Freeform is visibly open (not frontmost) -> reopens to the new board ID.
        var terminated = 0
        var reopened: [(String?, Bool)] = []
        let (cCode, cJSON, cOut) = run(
            ["boards", "create", "QA-gesher-refresh"],
            appRunning: true, hasVisibleWindows: true, isAppActive: false, liveRefreshEnabled: true,
            terminateApp: {
                terminated += 1; return true
            },
            reopenApp: { reopened.append(($0, $1)) })
        XCTAssertEqual(cCode, 0, cOut)
        let boardID = try XCTUnwrap(cJSON?["board"]?["id"]?.stringValue)
        XCTAssertEqual(cJSON?["sync"], "live_refreshed")
        XCTAssertEqual(terminated, 1)
        XCTAssertEqual(reopened.count, 1)
        XCTAssertEqual(reopened[0].0, boardID)
        XCTAssertEqual(reopened[0].1, false)

        // 2. Edit while Freeform is frontmost -> reopens with activate: true.
        reopened.removeAll()
        let (tCode, tJSON, tOut) = run(
            ["items", "add-text", boardID, "--text", "Live update"],
            appRunning: true, hasVisibleWindows: true, isAppActive: true, liveRefreshEnabled: true,
            terminateApp: {
                terminated += 1; return true
            },
            reopenApp: { reopened.append(($0, $1)) })
        XCTAssertEqual(tCode, 0, tOut)
        let itemID = try XCTUnwrap(tJSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(tJSON?["sync"], "live_refreshed")
        XCTAssertEqual(reopened.last?.0, boardID)
        XCTAssertEqual(reopened.last?.1, true)

        // 3. Precheck failure (wrong board or stale revision) must NOT close or flicker Freeform.
        let termBefore = terminated
        reopened.removeAll()
        let (staleCode, staleJSON, _) = run(
            ["items", "add-text", boardID, "--text", "Stale", "--if-revision", "wrong-rev"],
            appRunning: true, hasVisibleWindows: true, liveRefreshEnabled: true,
            terminateApp: {
                terminated += 1; return true
            },
            reopenApp: { reopened.append(($0, $1)) })
        XCTAssertEqual(staleCode, 1)
        XCTAssertEqual(staleJSON?["error"]?["code"], "revision_mismatch")
        XCTAssertEqual(terminated, termBefore)
        XCTAssertTrue(reopened.isEmpty)

        // 4. Mid-write error after closing Freeform (locked item) still reopens the window via defer.
        _ = run(["items", "update", boardID, "--item", itemID, "--locked", "true"])
        reopened.removeAll()
        let (lockCode, lockJSON, _) = run(
            ["items", "update", boardID, "--item", itemID, "--text", "Blocked"],
            appRunning: true, hasVisibleWindows: true, liveRefreshEnabled: true,
            terminateApp: {
                terminated += 1; return true
            },
            reopenApp: { reopened.append(($0, $1)) })
        XCTAssertEqual(lockCode, 1)
        XCTAssertEqual(lockJSON?["error"]?["code"], "item_locked")
        XCTAssertEqual(reopened.count, 1)
        XCTAssertEqual(reopened[0].0, boardID)

        // 5. Deleting a board reopens Freeform with nil boardID (board library, not the deleted board).
        reopened.removeAll()
        let (delCode, delJSON, delOut) = run(
            ["boards", "delete", "QA-gesher-refresh"],
            appRunning: true, hasVisibleWindows: true, liveRefreshEnabled: true,
            terminateApp: {
                terminated += 1; return true
            },
            reopenApp: { reopened.append(($0, $1)) })
        XCTAssertEqual(delCode, 0, delOut)
        XCTAssertEqual(delJSON?["sync"], "live_refreshed")
        XCTAssertEqual(reopened.count, 1)
        XCTAssertNil(reopened[0].0)

        // 6. Environment & config resolution defaults to true and respects overrides.
        XCTAssertTrue(FreeformImporter.liveRefreshEnabled(environment: [:]))
        XCTAssertFalse(FreeformImporter.liveRefreshEnabled(environment: ["GESHER_FREEFORM_LIVE_REFRESH": "0"]))
        XCTAssertTrue(FreeformImporter.liveRefreshEnabled(environment: ["GESHER_FREEFORM_LIVE_REFRESH": "1"]))
    }

    /// Verifies the 150x150 text box fix across add-text, duplicate, update, align, diagram create,
    /// add-shape and add-sticky, plus `--json` as a boolean flag on freeform-cli commands.
    func testDynamicAndFixedTextBoxGeometryPathSourceSyncAndJSONFlag() throws {
        let (createCode, createJSON, createOut) = run(["boards", "create", "QA-gesher-textbox-sizing"])
        XCTAssertEqual(createCode, 0, createOut)
        let boardID = try XCTUnwrap(createJSON?["board"]?["id"]?.stringValue)

        // 1. Dynamic text box (no width/height): width/height omitted in JSON, widthValid=false, heightValid=false.
        let (dynCode, dynJSON, dynOut) = run([
            "items", "add-text", boardID, "--text", "Dynamic label", "--x", "100", "--y", "80",
        ])
        XCTAssertEqual(dynCode, 0, dynOut)
        let dynID = try XCTUnwrap(dynJSON?["item"]?["id"]?.stringValue)
        XCTAssertNil(dynJSON?["item"]?["width"])
        XCTAssertNil(dynJSON?["item"]?["height"])

        // 2. Styled dynamic text box (attributed string, no width/height): stays dynamic.
        let (styledCode, styledJSON, styledOut) = run([
            "items", "add-text", boardID, "--text", "Styled dynamic", "--x", "100", "--y", "140",
            "--font-size", "22", "--bold",
        ])
        XCTAssertEqual(styledCode, 0, styledOut)
        let styledID = try XCTUnwrap(styledJSON?["item"]?["id"]?.stringValue)
        XCTAssertNil(styledJSON?["item"]?["width"])
        XCTAssertNil(styledJSON?["item"]?["height"])

        // 3. Width-only text box (wraps at 120pt, dynamic height): width present, height omitted.
        let (wrapCode, wrapJSON, wrapOut) = run([
            "items", "add-text", boardID, "--text", "Wrapped paragraph", "--x", "100", "--y", "200", "--width", "120",
        ])
        XCTAssertEqual(wrapCode, 0, wrapOut)
        let wrapID = try XCTUnwrap(wrapJSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(wrapJSON?["item"]?["width"], 120)
        XCTAssertNil(wrapJSON?["item"]?["height"])

        // 4. Small fixed text box (64x28): pathSource.naturalSize and bezierPath.bounds must be 64x28, not 150x150.
        let (fixCode, fixJSON, fixOut) = run([
            "items", "add-text", boardID, "--text", "Tiny", "--x", "100", "--y", "280", "--width", "64", "--height",
            "28",
        ])
        XCTAssertEqual(fixCode, 0, fixOut)
        let fixID = try XCTUnwrap(fixJSON?["item"]?["id"]?.stringValue)
        XCTAssertEqual(fixJSON?["item"]?["width"], 64)
        XCTAssertEqual(fixJSON?["item"]?["height"], 28)

        // 5. Duplicate, move and align dynamic text boxes without losing dynamic autosizing.
        let (dupCode, dupJSON, dupOut) = run([
            "items", "duplicate", boardID, "--item", dynID, "--dx", "50", "--dy", "40",
        ])
        XCTAssertEqual(dupCode, 0, dupOut)
        let dupItem = try XCTUnwrap(dupJSON?["items"]?.arrayValue?.first)
        let dupID = try XCTUnwrap(dupItem["id"]?.stringValue)
        XCTAssertEqual(dupItem["x"], 150)
        XCTAssertEqual(dupItem["y"], 120)
        XCTAssertNil(dupItem["width"])
        XCTAssertNil(dupItem["height"])

        let (moveCode, moveJSON, moveOut) = run([
            "items", "update", boardID, "--item", dynID, "--x", "240", "--y", "90",
        ])
        XCTAssertEqual(moveCode, 0, moveOut)
        XCTAssertEqual(moveJSON?["item"]?["x"], 240)
        XCTAssertEqual(moveJSON?["item"]?["y"], 90)
        XCTAssertNil(moveJSON?["item"]?["width"])
        XCTAssertNil(moveJSON?["item"]?["height"])

        let (alignCode, alignJSON, alignOut) = run([
            "items", "align", boardID, "--item", dynID, "--item", dupID, "--mode", "top",
        ])
        XCTAssertEqual(alignCode, 0, alignOut)
        for item in alignJSON?["items"]?.arrayValue ?? [] {
            XCTAssertEqual(item["y"], 90)
            XCTAssertNil(item["width"])
            XCTAssertNil(item["height"])
        }

        // 6. Shape (80x40), sticky (180x110) and resized fixed text box (95x36) sync pathSource.naturalSize.
        let (_, shapeJSON, _) = run([
            "items", "add-shape", boardID, "--shape", "rounded_rectangle", "--x", "400", "--y", "80",
            "--width", "80", "--height", "40", "--fill", "blue",
        ])
        let shapeID = try XCTUnwrap(shapeJSON?["item"]?["id"]?.stringValue)
        let (_, stickyJSON, _) = run([
            "items", "add-sticky", boardID, "--text", "Small sticky", "--x", "400", "--y", "160",
            "--width", "180", "--height", "110", "--fill", "yellow",
        ])
        let stickyID = try XCTUnwrap(stickyJSON?["item"]?["id"]?.stringValue)
        let (resizeCode, resizeJSON, resizeOut) = run([
            "items", "update", boardID, "--item", fixID, "--width", "95", "--height", "36",
        ])
        XCTAssertEqual(resizeCode, 0, resizeOut)
        XCTAssertEqual(resizeJSON?["item"]?["width"], 95)
        XCTAssertEqual(resizeJSON?["item"]?["height"], 36)

        // 7. Diagram create with dynamic text node (no width/height) and fixed small text node (72x30).
        let diagSpec =
            #"{"nodes":[{"key":"t_dyn","type":"text","text":"Flow title","x":40,"y":400},{"key":"t_fix","type":"text","text":"Badge","x":260,"y":400,"width":72,"height":30}]}"#
        let (diagCode, diagJSON, diagOut) = run(["diagram", "create", boardID, "--spec", diagSpec])
        XCTAssertEqual(diagCode, 0, diagOut)
        let diagDyn = try XCTUnwrap(diagJSON?["nodes"]?["t_dyn"])
        let diagFix = try XCTUnwrap(diagJSON?["nodes"]?["t_fix"])
        let diagDynID = try XCTUnwrap(diagDyn["id"]?.stringValue)
        let diagFixID = try XCTUnwrap(diagFix["id"]?.stringValue)
        XCTAssertNil(diagDyn["width"])
        XCTAssertNil(diagDyn["height"])
        XCTAssertEqual(diagFix["width"], 72)
        XCTAssertEqual(diagFix["height"], 30)

        // 8. Inspect native CRLCanvasInfoGeometry flags and CRLPathSource.naturalSize directly in the saved store.
        let bridge = try FreeformNativeBridge.load()
        let boardsDir = tempHome.appendingPathComponent(
            "Library/Group Containers/group.com.apple.freeform/Boards", isDirectory: true)
        try bridge.withStore(at: boardsDir) { nativeStore in
            let board = try bridge.loadBoard(in: nativeStore, id: try XCTUnwrap(UUID(uuidString: boardID)))
            func inspect(_ id: String) throws -> (FreeformNativeBridge.NativeItemGeometry, CGSize, CGRect) {
                let item = try XCTUnwrap(
                    bridge.getObjectArg(board, "getBoardItemForUUID:", try XCTUnwrap(UUID(uuidString: id)) as NSUUID))
                let geom = try XCTUnwrap(bridge.itemGeometry(item))
                let ps = try XCTUnwrap(bridge.getObject(item, "pathSource"))
                let ns = bridge.getCGSize(ps, "naturalSize")
                let bp = try XCTUnwrap(bridge.getObject(ps, "bezierPath"))
                let bounds = bridge.getCGRect(bp, "bounds")
                return (geom, ns, bounds)
            }

            for id in [dynID, styledID, dupID, diagDynID] {
                let (g, _, _) = try inspect(id)
                XCTAssertFalse(g.widthValid, "Expected widthValid=false for dynamic text box \(id)")
                XCTAssertFalse(g.heightValid, "Expected heightValid=false for dynamic text box \(id)")
                XCTAssertEqual(g.width, 0, accuracy: 0.01)
                XCTAssertEqual(g.height, 0, accuracy: 0.01)
            }

            let (wrapG, _, _) = try inspect(wrapID)
            XCTAssertTrue(wrapG.widthValid)
            XCTAssertFalse(wrapG.heightValid)
            XCTAssertEqual(wrapG.width, 120, accuracy: 0.01)
            XCTAssertEqual(wrapG.height, 0, accuracy: 0.01)

            for (id, expectedW, expectedH) in [
                (fixID, 95.0, 36.0), (diagFixID, 72.0, 30.0), (shapeID, 80.0, 40.0), (stickyID, 180.0, 110.0),
            ] {
                let (g, ns, bounds) = try inspect(id)
                XCTAssertTrue(g.widthValid)
                XCTAssertTrue(g.heightValid)
                XCTAssertEqual(g.width, expectedW, accuracy: 0.1)
                XCTAssertEqual(g.height, expectedH, accuracy: 0.1)
                XCTAssertEqual(ns.width, expectedW, accuracy: 0.1, "pathSource.naturalSize.width mismatch for \(id)")
                XCTAssertEqual(ns.height, expectedH, accuracy: 0.1, "pathSource.naturalSize.height mismatch for \(id)")
                XCTAssertEqual(bounds.size.width, expectedW, accuracy: 0.5, "bezierPath width mismatch for \(id)")
                XCTAssertEqual(bounds.size.height, expectedH, accuracy: 0.5, "bezierPath height mismatch for \(id)")
            }
        }

        // 9. `--json` works as a boolean flag on freeform-cli commands.
        let (listJSONCode, listJSONVal, listJSONOut) = run(["items", "list", boardID, "--json"])
        XCTAssertEqual(listJSONCode, 0, listJSONOut)
        XCTAssertEqual(listJSONVal?["board"]?.stringValue, boardID)
        let (listFilteredCode, listFilteredVal, listFilteredOut) = run([
            "items", "list", boardID, "--type", "text", "--json",
        ])
        XCTAssertEqual(listFilteredCode, 0, listFilteredOut)
        XCTAssertEqual(listFilteredVal?["total"], 7)
    }
}

private extension JSONValue {
    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }
}
