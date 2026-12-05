import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// `swiftium eco-scratch <PrjPcb> [--work <dir>] [--json]` (owner 2026-11-30, "the only way to get a sync working"): the
/// project's folder copied into `--work` (a new temporary folder when absent; APFS clones it), a new board as the app's New PCB
/// writes it (`BoardGenerator`, 100 x 80 mm) added to the copy's PrjPcb, Update PCB applied with the writer check, saved as a new
/// file, reopened and compared with the project's own board (`ProjectSession.mainPCB`): designators, footprint per designator,
/// pad nets (`U1.3 -> net`, pads of components on both boards), component and net classes. One line per project: PASS or the
/// differences by cause; `--json` the whole `EcoScratchResult` (tools/eco_scratch.py ranks the causes over the corpus).
/// Its generated board gets Altium's built-in records.
func ecoScratch(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--work"])
    let start = ContinuousClock.now
    let source = a.file.standardizedFileURL
    let work = a.options["--work"].map { URL(filePath: $0).standardizedFileURL }
        ?? FileManager.default.temporaryDirectory.appending(path: "eco-scratch-" + UUID().uuidString)
    var result = EcoScratchResult(project: source.lastPathComponent)
    do {
        // The copy holds the project folder and every document it names (the deepest folder above them all).
        let references = try await checkedProject(source).resolveDocuments(relativeTo: source.deletingLastPathComponent())
        let found = Set(references.filter { $0.status == .found }.map(\.kind))
        guard found.contains("schdoc"), found.contains("pcbdoc") else {
            result.skipped = "the project has no " + (found.contains("schdoc") ? "PcbDoc" : "schematic")
            result.totalMS = CompiledProject.ms(since: start)
            return print(a.json ? try jsonLine(result) : result.line)
        }
        var root = source.deletingLastPathComponent().pathComponents
        for path in references.flatMap(\.candidates) {
            let parts = URL(filePath: path).deletingLastPathComponent().standardizedFileURL.pathComponents
            root = Array(zip(root, parts).prefix { $0 == $1 }.map(\.0))
        }
        let rootURL = URL(filePath: NSString.path(withComponents: root))
        let copy = work.appending(path: rootURL.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: copy.path) else { throw CommandError.invalidArgument("\(copy.path) exists: --work names a new or empty folder") }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rootURL, to: copy)
        let prj = copy.appending(path: String(source.path.dropFirst(rootURL.path.count)))
        let scratch = prj.deletingLastPathComponent().appending(path: "ECO-SCRATCH.PcbDoc")
        try await BoardGenerator.write(BoardGenerator.Options(width: 100, height: 80), to: scratch)
        var document = try await ProjectFile.add(scratch, to: prj, document: checkedProject(prj))
        // The footprint source of the copy: every PcbLib in the project folder, also those the PrjPcb does not list (Altium finds
        // them installed; the CLI has no installed library). ponytail: the folder's libraries only, a library path list when needed.
        let listed = Set(references.flatMap(\.candidates).map { URL(filePath: $0).lastPathComponent.lowercased() })
        let libraries = (FileManager.default.enumerator(at: prj.deletingLastPathComponent(), includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension.lowercased() == "pcblib" && !listed.contains($0.lastPathComponent.lowercased()) }.sorted { $0.path < $1.path }
        for library in libraries { document = try await ProjectFile.add(library, to: prj, document: document) }
        result.librariesAdded = libraries.map(\.lastPathComponent)
        result.copyMS = CompiledProject.ms(since: start)

        let project = try await ProjectSession.open(prj)
        do {
            guard let main = project.mainPCB, main.standardizedFileURL.path != scratch.standardizedFileURL.path else {
                throw CommandError.invalidArgument("the project names no PcbDoc of its own")
            }
            result.board = String(main.standardizedFileURL.path.dropFirst(copy.path.count + 1))
            var clock = ContinuousClock.now
            result.originalLines = try await project.ecoDiff(pcb: main.path).changes.filter { !$0.kind.isInfo }.count
            // The project's libraries first; the names they lack come from the original board (footprints cut back to the origin),
            // counted apart so a real "not found" stays visible.
            let original = try await PcbDocument(contentsOf: main)
            let cut = EcoScratchResult.boardFootprints(original)
            result.footprintsFromBoard = cut.found.count; result.footprintVariants = cut.variants; result.footprintsUncut = cut.uncut
            // The names the compile's footprint check found in the project's (and the folder's) PcbLibs; nil: no library.
            let inLibraries = try await project.compiled().footprintNames ?? []
            let placements = try await project.ecoDiff(pcb: scratch.path).changes.filter {
                ($0.kind == .componentAdded || $0.kind == .footprintChanged) && !inLibraries.contains($0.after.uppercased())
            }
            result.libraryFootprints = inLibraries.count
            result.notInLibraries = placements.count
            result.notInLibrariesNames = Set(placements.map(\.after)).sorted(by: CompiledProject.natural)
            let plan = try await project.ecoEvaluate(pcb: scratch.path, writerCheck: true, extraFootprints: cut.found)
            result.evaluateMS = CompiledProject.ms(since: clock)
            result.lines = plan.lines.filter { !$0.kind.isInfo }.count
            result.applied = Dictionary(uniqueKeysWithValues: plan.applied.map { ($0.key.rawValue, $0.value) })
            result.refused = EcoScratchResult.refusals(plan.problems)
            clock = .now
            let saved = work.appending(path: "ECO-SCRATCH-updated.PcbDoc")
            if !plan.delta.isEmpty {
                let editor = try await project.pcbEditor(at: plan.pcb)
                let lease = try await editor.acquireControl(client: "swiftium eco-scratch")
                do {
                    _ = try await project.ecoApply(plan, as: lease)
                    try await editor.save(to: saved, as: lease)
                    try await editor.releaseControl(lease)
                } catch { try? await editor.releaseControl(lease); throw error }
            }
            result.applyMS = CompiledProject.ms(since: clock)
            await project.close()
            // The reopen: the saved file (the generated board itself when nothing applied) against the project's board.
            let after = try await PcbDocument(contentsOf: plan.delta.isEmpty ? scratch : saved)
            result.compare(original: original, updated: after)
        } catch { await project.close(); throw error }
    } catch { result.error = "\(error)" }
    result.totalMS = CompiledProject.ms(since: start)
    if a.options["--work"] == nil { try? FileManager.default.removeItem(at: work) }
    print(a.json ? try jsonLine(result) : result.line)
}

/// One project's from-scratch ECO check (`swiftium eco-scratch`).
struct EcoScratchResult: Codable {
    /// Refused ECO lines of one kind with one message (the line's subject and values replaced by `<X>`, `<old>`, `<new>`).
    struct Refusal: Codable { var kind: String; var reason: String; var count: Int; var examples: [String] }
    /// Original net to the updated board's net of its pads, with the pad count.
    struct NetMove: Codable { var original: String; var updated: String; var pads: Int }
    var project: String
    var board = ""
    var error: String?
    /// Why the project is not checked (no schematic or no PcbDoc of its own).
    var skipped: String?
    /// PcbLibs of the project folder the PrjPcb does not list, added to the copy.
    var librariesAdded: [String] = []
    /// Footprint names cut from the original board (`boardFootprints`), names whose components' rows differ (the first taken), and
    /// the components of names no component could give (`SOT23 (U1): reason`).
    var footprintsFromBoard = 0, footprintVariants = 0
    var footprintsUncut: [String] = []
    /// Placement lines (and their footprint names) no project or folder PcbLib has: placed from the board's footprints.
    var notInLibraries = 0
    /// Footprint names the project's and folder's PcbLibs hold (0: the project ships none).
    var libraryFootprints = 0
    var notInLibrariesNames: [String] = []
    /// Non-info ECO lines of the project's own board (0: the original is in sync with its schematic).
    var originalLines = 0
    var lines = 0
    var applied: [String: Int] = [:]
    var refused: [Refusal] = []
    var componentsOriginal = 0, componentsUpdated = 0
    var missingComponents: [String] = [], extraComponents: [String] = []
    /// `U1: SOT23 -> SOT-23` (original -> updated).
    var footprintDifferences: [String] = []
    var padsCompared = 0
    var netDifferences: [NetMove] = []
    /// `component X: missing`, `net Y: members differ (-A +B)`.
    var classDifferences: [String] = []
    var copyMS = 0.0, evaluateMS = 0.0, applyMS = 0.0, totalMS = 0.0

    var passed: Bool {
        error == nil && skipped == nil && missingComponents.isEmpty && extraComponents.isEmpty && footprintDifferences.isEmpty && netDifferences.isEmpty
            && classDifferences.isEmpty && refused.isEmpty
    }

    static func refusals(_ problems: [EcoChange]) -> [Refusal] {
        var groups: [String: Refusal] = [:], order: [String] = []
        for c in problems {
            var reason = c.reason ?? ""
            // Whole words only, longest first, so a designator inside a footprint name stays.
            for (value, tag) in [(c.subject, "<X>"), (c.before, "<old>"), (c.after, "<new>")].filter({ !$0.0.isEmpty }).sorted(by: { $0.0.count > $1.0.count }) {
                let word = "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: value) + "(?![A-Za-z0-9_])"
                reason = reason.replacingOccurrences(of: word, with: tag, options: .regularExpression)
            }
            let key = c.kind.rawValue + "\u{1F}" + reason
            if groups[key] == nil { order.append(key); groups[key] = .init(kind: c.kind.rawValue, reason: reason, count: 0, examples: []) }
            groups[key]!.count += 1
            if groups[key]!.examples.count < 3 { groups[key]!.examples.append(c.subject) }
        }
        return order.map { groups[$0]! }.sorted { $0.count > $1.count }
    }

    /// Each component's rows of `document` (tracks, arcs, pads, vias, fills, texts but its designator and comment, regions; no bodies)
    /// moved back to the origin, unturned, unflipped, as a footprint board, keyed by the upper-cased footprint name: the first
    /// component of a name wins, `variants` counts the names whose other components' rows differ (pad stacks aside).
    static func boardFootprints(_ document: PcbDocument) -> (found: [String: (name: String, board: Board)], variants: Int, uncut: [String]) {
        let board = document.board
        var owned: [UInt32: [PrimitiveRef]] = [:]
        let texts = board.texts.columns, padIDs = Dictionary(uniqueKeysWithValues: board.pads.ids.map { ($0.slot, $0) })
        for kind in [PrimitiveKind.tracks, .arcs, .pads, .vias, .fills, .texts, .regions] {
            let table = board.primitiveTables[Int(kind.rawValue)].table, header = table.header
            for s in 0..<table.slotCount where table.isLive(s) && header.component[s] != .max {
                if kind == .texts, texts.isDesignator[s] || texts.isComment[s] { continue }
                owned[header.component[s], default: []].append(PrimitiveRef(kind, UInt32(s)))
            }
        }
        var found: [String: (name: String, board: Board)] = [:], signatures: [String: [LibraryPrimitive]] = [:], varied = Set<String>(), uncut: [(String, String)] = []
        for id in board.components.ids {
            guard let c = board.components[id], !c.pattern.isEmpty else { continue }
            let key = c.pattern.uppercased()
            do {
                // Placed = o + R(r)(p) on the top, o + R(r)(M p) on the bottom: back is R(-r)(q - o), or R(r)(M(q - o)) (M R(-r) = R(r) M).
                let bottom = c.layer == PcbLayer(0x0100_FFFF)
                let shift = try document.footprintPlacement(x: -c.x, y: -c.y, degrees: 0, bottom: false)
                let turn = try document.footprintPlacement(x: 0, y: 0, degrees: bottom ? c.rotation : -c.rotation, bottom: bottom)
                let back = try document.footprintPlacement(x: c.x, y: c.y, degrees: c.rotation, bottom: bottom)
                var rows: [BoardDelta.Added] = []
                for ref in owned[id.slot] ?? [] {
                    guard var row = BoardDelta.row(ref, in: board) else { continue }
                    let stored = row
                    row.boardHeader?.net = nil; row.boardHeader?.polygon = nil; row.boardHeader?.component = nil
                    // ponytail: a library via has every land; the board's removed unused lands are its own (eDP), not the footprint's.
                    if case var .via(v) = row { v.removedLands = 0; row = .via(v) }
                    var stack: PadStack?
                    if case let .pad(p) = row, let i = p.stack.map(Int.init), board.padStacks.indices.contains(i) { stack = board.padStacks[i] }
                    let cut = try turn.placed(try shift.placed(row, stacks: board.padStacks), stacks: board.padStacks)
                    // Self-check: the placement's own transform puts every cut pad back where the board has it (2 ticks).
                    if case let .pad(p) = row, case let .pad(q) = try back.placed(cut, stacks: board.padStacks), abs(p.x - q.x) > 2 || abs(p.y - q.y) > 2 {
                        throw CommandError.refused(reason: "pad \(p.designator) does not come back to its place")
                    }
                    // The pad's own record, as a PcbLib's (B1915 clones it where the new board has no pad of its form), with the row
                    // its bytes hold (the board's net, owner and polygon indices), so the append rewrites each of them.
                    var record: PadRecord?
                    if case let .pad(p) = stored, let id = padIDs[ref.slot], let src = board.pads.source(of: id), !src.isGenerated {
                        record = PadRecord(bytes: document.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }, row: p)
                    }
                    // B1929: a framed or inverted text's own record too (`Board.textRecords`), as a PcbLib footprint carries it.
                    var text: TextRecord?
                    if case let .text(t) = stored, t.frame != nil || t.inverted != nil, let id = TextID(board.document, ref.slot), let src = board.texts.source(of: id), !src.isGenerated {
                        text = TextRecord(bytes: document.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }, row: t)
                    }
                    rows.append(BoardDelta.Added(cut, stack: stack, padRecord: record, textRecord: text))
                }
                let signature = rows.map { item -> LibraryPrimitive in
                    guard case var .pad(p) = item.row else { return item.row }
                    p.stack = nil; return .pad(p)
                }
                if let first = signatures[key] { if first != signature { varied.insert(key) }; continue }
                signatures[key] = signature
                found[key] = (c.pattern, try BoardDelta(added: rows).applied(to: Board(document: DocumentID())).board)
            } catch {
                let why = if case let CommandError.refused(reason: r) = error { r } else { "\(error)" }
                uncut.append((key, "\(c.pattern) (\(c.designator)): \(why)"))
            }
        }
        // A name some other component of it gave is not missing.
        return (found, varied.count, uncut.filter { found[$0.0] == nil }.map(\.1))
    }

    mutating func compare(original: PcbDocument, updated: PcbDocument) {
        let a = PCBSide(board: original.board), b = PCBSide(board: updated.board)
        componentsOriginal = a.components.count; componentsUpdated = b.components.count
        func footprints(_ s: PCBSide) -> [String: String] {
            Dictionary(s.components.map { ($0.designator.uppercased(), $0.footprint) }, uniquingKeysWith: { x, _ in x })
        }
        let fa = footprints(a), fb = footprints(b)
        missingComponents = fa.keys.filter { fb[$0] == nil }.sorted(by: CompiledProject.natural)
        extraComponents = fb.keys.filter { fa[$0] == nil }.sorted(by: CompiledProject.natural)
        footprintDifferences = fa.keys.sorted(by: CompiledProject.natural).compactMap { d in
            guard let x = fa[d], let y = fb[d], x.caseInsensitiveCompare(y) != .orderedSame else { return nil }
            return "\(d): \(x) -> \(y)"
        }
        // Pad nets of the components on both boards; a pad key repeated (several pads named 0) keeps its nets as one set.
        func padNets(_ s: PCBSide) -> [String: String] {
            var nets: [String: Set<String>] = [:]
            for n in s.nets { for p in n.pads { nets[p.uppercased(), default: []].insert(n.name.uppercased()) } }
            return nets.mapValues { $0.sorted().joined(separator: "|") }
        }
        let pa = padNets(a), pb = padNets(b)
        let both = Set(fa.keys).intersection(fb.keys)
        let keys = Set(pa.keys).union(pb.keys).filter { both.contains(String($0.prefix { $0 != "." })) }
        padsCompared = keys.count
        var moves: [String: NetMove] = [:]
        for k in keys where pa[k] != pb[k] {
            let o = pa[k] ?? "(no net)", u = pb[k] ?? "(no net)"
            moves[o + "\u{1F}" + u, default: .init(original: o, updated: u, pads: 0)].pads += 1
        }
        netDifferences = moves.values.sorted { ($0.pads, $1.original) > ($1.pads, $0.original) }
        func classes(_ list: [PcbClasses.Class], _ kind: String, _ other: [PcbClasses.Class]) {
            let x = Dictionary(list.map { ($0.name.uppercased(), Set($0.members.map { $0.uppercased() })) }, uniquingKeysWith: { a, _ in a })
            let y = Dictionary(other.map { ($0.name.uppercased(), Set($0.members.map { $0.uppercased() })) }, uniquingKeysWith: { a, _ in a })
            let builtIn = Set(list.filter(\.builtIn).map { $0.name.uppercased() })
            // Members of the side and outline classes follow where a part sits: Update PCB places every part on top, outside the outline.
            let byPlace: Set<String> = ["TOP SIDE COMPONENTS", "BOTTOM SIDE COMPONENTS", "INSIDE BOARD COMPONENTS", "OUTSIDE BOARD COMPONENTS"]
            for name in x.keys.sorted() {
                guard let m = y[name] else { classDifferences.append("\(kind) \(name): missing\(builtIn.contains(name) ? " (built-in)" : "")"); continue }
                if m != x[name]!, !byPlace.contains(name) {
                    let gone = x[name]!.subtracting(m).sorted(by: CompiledProject.natural), new = m.subtracting(x[name]!).sorted(by: CompiledProject.natural)
                    classDifferences.append("\(kind) \(name): members differ (-\(gone.prefix(5).joined(separator: " "))\(gone.count > 5 ? " ...\(gone.count)" : "") +\(new.prefix(5).joined(separator: " "))\(new.count > 5 ? " ...\(new.count)" : ""))")
                }
            }
            for name in y.keys.sorted() where x[name] == nil { classDifferences.append("\(kind) \(name): extra") }
        }
        classes(original.board.classes.componentClasses, "component", updated.board.classes.componentClasses)
        classes(original.board.classes.netClasses, "net", updated.board.classes.netClasses)
    }

    /// `<project>: PASS (2.1 s)` or `<project>: FAIL (...) refused ...; missing ...; footprints ...; nets ...; classes ...`.
    var line: String {
        let time = String(format: "%.1f s", totalMS / 1000)
        if let error { return "\(project): ERROR (\(time)) \(error)" }
        if let skipped { return "\(project): SKIP \(skipped)" }
        if passed { return "\(project): PASS (\(time), \(componentsOriginal) components, \(padsCompared) pads)" }
        func list(_ items: [String]) -> String { items.prefix(8).joined(separator: " ") + (items.count > 8 ? " ...(\(items.count))" : "") }
        var parts = ["original board \(originalLines) ECO lines; \(lines) lines on the new board; footprints: \(footprintsFromBoard) cut from the board"
                     + " (\(footprintVariants) names with variants, \(footprintsUncut.count) uncut), \(notInLibraries) placements not in the project libraries"
                     + (libraryFootprints == 0 ? " (no PcbLib)" : " [\(list(notInLibrariesNames))]")]
        parts += refused.map { "refused \($0.count) \($0.kind): \($0.reason) [\(list($0.examples))]" }
        if !missingComponents.isEmpty { parts.append("missing components \(missingComponents.count) of \(componentsOriginal) [\(list(missingComponents))]") }
        if !extraComponents.isEmpty { parts.append("extra components \(extraComponents.count) [\(list(extraComponents))]") }
        if !footprintDifferences.isEmpty { parts.append("footprints \(footprintDifferences.count) [\(list(footprintDifferences))]") }
        if !netDifferences.isEmpty {
            parts.append("pad nets \(netDifferences.reduce(0) { $0 + $1.pads }) of \(padsCompared) [\(list(netDifferences.map { "\($0.original)->\($0.updated) x\($0.pads)" }))]")
        }
        if !classDifferences.isEmpty { parts.append("classes \(classDifferences.count) [\(list(classDifferences))]") }
        return "\(project): FAIL (\(time)) " + parts.joined(separator: "; ")
    }
}
