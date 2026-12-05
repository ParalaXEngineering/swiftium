import Foundation
import Synchronization
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

extension PcbDocument {
    /// The pours with copper changed next to them since the last save (or the open) and not repoured since, with those a save
    /// left pending (`PcbRepour.needsRepour(_:since:repoured:pending:)`).
    public var needsRepour: [PolygonID] { PcbRepour.needsRepour(board, since: originalBoard, repoured: repoured, pending: pendingRepours) }
}

extension DocumentSession where Document == PcbDocument {
    /// The pours with copper changed next to them since the file was opened and not repoured since (`PcbRepour.needsRepour`, its
    /// `repoured` form), derived once per version.
    public func needsRepour() async -> [PolygonID] {
        (try? await derived(DerivedKey<[PolygonID]>("PcbRepour")) { $0.needsRepour })?.value ?? []
    }

    /// The names of those pours on the current version ("(unnamed)" for none).
    public func repourNames() async -> [String] {
        (try? await derived(DerivedKey<[String]>("PcbRepourNames")) { version in
            version.needsRepour.map { PcbRepour.name($0, in: version.board) }
        })?.value ?? []
    }

    /// The pour engine of `version` (I3, `DerivedKey<PcbPour>("PcbPourEngine")`): the last engine advanced to it
    /// (`PcbPour.advanced`, when `PcbPour.advances` is on), else a full build with the session's rule oracle when that describes the version. Nil when `version`
    /// is not the current one or its build was cancelled (a newer version replaced it): answered once that build stops, never
    /// after waiting for the newer version's (DF-1541).
    public func pourEngine(at version: VersionToken) async -> PcbPour? {
        guard current.token == version,
              case let .ready(engine, built) = await result(pcbPourEngineKey, orDerive: pcbPourEngineBuilder(self)), built == version else { return nil }
        return engine
    }

    /// The pour engine of the newest version, waiting through superseded builds (the open's warm-up: a built engine for the
    /// version shown last). Nil when the caller is cancelled or the engine was dropped.
    public func pourEngine() async -> PcbPour? { try? await derived(pcbPourEngineKey, orDerive: pcbPourEngineBuilder(self)).value }

    /// Stops the pour engine's build and forgets it (DF-1546: a session no window holds any more, `DocumentStore`'s eviction).
    func dropPourEngine() { dropDerived(pcbPourEngineKey.name); dropDerived(pcbCopperKey.name) }

    /// Pour R2c: rebuilds `ids` on version `version` (refused as stale unless it is the current one): the session's engine of that
    /// version (`pourEngine(at:)`; one built here, with the live check's rule oracle when it describes that version, when it is not
    /// available), the pours in parallel on at most the core count minus one
    /// tasks, each stopping at its next stage when the caller is cancelled. Every pour is rebuilt by this engine, however far its
    /// result is from the copper Altium stored (owner decision 2026-11-21: Swiftium's own pour wins, coherent with what it shows
    /// and exports; the trust guard is gone). `PcbRepourRun.delta` is delta B of the pours rebuilt. `prepared` (U3): a pour of
    /// `ids` already drawn on exactly this version's polygon row takes those pieces (0 ms) instead of a rebuild; the rest of `ids`
    /// is rebuilt in the same run, so one landing carries both.
    public func repour(_ ids: [PolygonID], at version: VersionToken, prepared: PcbRepourPrepared? = nil) async throws(CommandError) -> PcbRepourRun {
        let live = current
        guard live.token == version else { throw .staleVersion(base: version, current: live.token) }
        let document = live.document
        let prepared = prepared.flatMap { $0.version == version && ids.contains($0.pour) && document.board.polygons[$0.pour] == $0.polygon ? $0 : nil }
        // The pours whose polygon row alone refuses them (`PcbPour.refusal(of:)`) need no engine: when all do, none is built.
        let early = ids.map { id in document.board.polygons[id].flatMap(PcbPour.refusal(of:)) }
        let work: @Sendable () async -> PcbRepourRun = { [self] in
            let rebuilds = zip(ids, early).contains { $1 == nil && $0 != prepared?.pour }
            let engine = rebuilds ? await pourEngine(at: version) : nil
            let oracle = engine != nil || !rebuilds ? nil : await ruleOracle().flatMap { $0.version == version ? $0.oracle : nil }
            return await pcbRepourRun(document, ids, at: version, early: early, prepared: prepared, engine: engine, oracle: oracle)
        }
        // One run per (version, pours) however many windows ask at once; unshared when the holder is not this version's.
        guard !ids.isEmpty, let holder = try? await derived(DerivedKey<PcbRepourFlights>("PcbRepourFlights"), orDerive: { _ in PcbRepourFlights() }),
              holder.version == version else { return await work() }
        return await holder.value.run(ids.map(\.slot), work)
    }
}

/// The repour runs in flight on one version, by pour slots: a second `run` of the same pours joins the first's engine work. A run is
/// cancelled only when no caller waits for it any more.
final class PcbRepourFlights: Sendable {
    private final class Flight: @unchecked Sendable {
        let task: Task<PcbRepourRun, Never>
        var waiters = 1 // guarded by `flights`' lock
        init(_ task: Task<PcbRepourRun, Never>) { self.task = task }
    }
    private let flights = Mutex<[[UInt32]: Flight]>([:])

    func run(_ key: [UInt32], _ work: @escaping @Sendable () async -> PcbRepourRun) async -> PcbRepourRun {
        let flight = flights.withLock { f -> Flight in
            if let flight = f[key] { flight.waiters += 1; return flight }
            let flight = Flight(Task(operation: work)); f[key] = flight; return flight
        }
        let run = await withTaskCancellationHandler { await flight.task.value } onCancel: {
            flights.withLock { f in
                flight.waiters -= 1
                guard flight.waiters == 0 else { return }
                flight.task.cancel()
                if f[key] === flight { f[key] = nil }
            }
        }
        flights.withLock { if $0[key] === flight { $0[key] = nil } }
        return run
    }
}

/// `repour(_:at:)`'s work, off the session's actor (a nonisolated async function): one engine (`engine`, else built with
/// `oracle`; none when every pour has an `early` refusal or is `prepared`), one rebuild per pour. A pour whose rebuild equals its stored pieces
/// (`PcbPour.stores`) adds nothing to B but still joins `pours` (its badge clears on landing).
private func pcbRepourRun(_ document: PcbDocument, _ ids: [PolygonID], at version: VersionToken, early: [PcbPour.Reason?], prepared: PcbRepourPrepared?, engine: PcbPour?, oracle: PcbRuleOracle?) async -> PcbRepourRun {
    let board = document.board
    let engine = zip(ids, early).contains { $1 == nil && $0 != prepared?.pour } ? engine ?? pcbPourEngine(document, oracle: oracle) : nil
    let outcomes = await withTaskGroup(of: (Int, PcbRepourOutcome, [PcbPour.Piece]).self) { group in
        var next = 0, done: [(Int, PcbRepourOutcome, [PcbPour.Piece])] = []
        func start() {
            guard next < ids.count else { return }
            let (i, id) = (next, ids[next]); next += 1
            group.addTask {
                if let reason = early[i] { return (i, PcbRepourOutcome(pour: id, status: .refused(.engine(reason)), milliseconds: 0), []) }
                if let prepared, prepared.pour == id { return (i, PcbRepourOutcome(pour: id, status: .poured(pieces: prepared.pieces.count), milliseconds: 0), prepared.pieces) }
                guard let engine else { return (i, PcbRepourOutcome(pour: id, status: .cancelled, milliseconds: 0), []) }
                let clock = ContinuousClock(), began = clock.now
                let (result, ms) = (engine.rebuild(id), Int((clock.now - began) / .milliseconds(1)))
                switch result {
                case let .pieces(pieces): return (i, PcbRepourOutcome(pour: id, status: .poured(pieces: pieces.count), milliseconds: ms), pieces)
                case let .refused(reason): return (i, PcbRepourOutcome(pour: id, status: .refused(.engine(reason)), milliseconds: ms), [])
                case .cancelled: return (i, PcbRepourOutcome(pour: id, status: .cancelled, milliseconds: ms), [])
                }
            }
        }
        for _ in 0..<max(1, ProcessInfo.processInfo.activeProcessorCount - 1) { start() }
        while let finished = await group.next() { done.append(finished); start() }
        return done.sorted { $0.0 < $1.0 }
    }
    return PcbRepourRun(version: version, board: board, outcomes: outcomes.map { ($0.1, $0.2) })
}

/// The pour engine on `document`'s board (one copper scene, its lands and rules), the oracle built when none is given.
private func pcbPourEngine(_ document: PcbDocument, oracle: PcbRuleOracle?) -> PcbPour {
    let board = document.board, oracle = oracle ?? PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled))
    return PcbPour(board, copper: PcbCopper(board, scene: PCBScene(board, triangulates: false)), oracle: oracle, boardOutline: document.preview3DParameters().outline)
}

private let pcbPourEngineKey = DerivedKey<PcbPour>("PcbPourEngine")

/// A binary PCB session's pour engine builder (`DerivedKey<PcbPour>("PcbPourEngine")`, I3): advances the last engine it built
/// when `PcbPour.advances` is on and `PcbPour.advanced` allows it (off: a full build per version), else builds one on the
/// session's whole-board lands of this version (`wholeCopper()`, shared with the live check's full pass, DF-1426), with
/// the session's rule oracle when it is of this version (asked on the session, held weakly). A build cancelled by a newer version is never kept,
/// and stops early (DF-1546): the scene stops inside (`stopsWhenCancelled`), the later stages do not start.
/// ponytail: `PcbCopper` and `PcbPour.init` run to their end once started; a check inside their loops if a cancel there shows up.
func pcbPourEngineBuilder(_ session: DocumentSession<PcbDocument>) -> @Sendable (PcbDocument) async throws -> PcbPour {
    let last = LastBuilt<PcbPour>()
    return { [weak session] document in
        let board = document.board, outline = document.preview3DParameters().outline
        var engine = PcbPour.advances ? last.state.withLock { $0 }?.value.advanced(to: board, boardOutline: outline) : nil
        if engine == nil {
            // The session's oracle (built once per version, shared) builds alongside the scene. A publication cancels this build
            // on the actor, so an oracle of the version current while this build is uncancelled is this version's.
            let session = session
            async let cached = session?.ruleOracle()
            // The version's whole-board lands, shared with the live check's full pass (DF-1426): one scene and land build per version.
            var copper = await session?.wholeCopper()
            try Task.checkCancellation()
            if copper == nil { copper = PcbCopper(board, scene: PCBScene(board, stopsWhenCancelled: true, triangulates: false)) }
            var oracle: PcbRuleOracle?
            if let session, let cached = await cached, cached.version == (await session.current).token { oracle = cached.oracle }
            try Task.checkCancellation()
            engine = PcbPour(board, copper: copper!, oracle: oracle ?? PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)), boardOutline: outline)
        }
        try Task.checkCancellation()
        last.state.withLock { $0 = (board, engine!) }
        return engine!
    }
}

extension EditingState where Document == PcbDocument {
    /// The pour engine on this version, as `repour(_:at:)` prepares it (pour-fields P4a: the Polygon modal prepares it once and
    /// repours each draft with `PcbPour.on(_:)`), with `oracle` (built when nil). Whole-board work: off the main actor. The
    /// modal's fallback when the session's engine of this version (`pourEngine(at:)`) is not available.
    public func pourEngine(oracle: PcbRuleOracle? = nil) -> PcbPour { pcbPourEngine(document, oracle: oracle) }

    /// Whether the session's pour engine of `old` would not advance to this version (`PcbPour.refusesAdvance`, or another board
    /// outline): a full engine build, which the editor starts in the background (DF-1546). Compares no primitive row.
    public func refusesPourAdvance(from old: Self) -> Bool {
        document.boardOutlineEdit != old.document.boardOutlineEdit || PcbPour.refusesAdvance(from: old.board, to: board)
    }
}

/// One pour of a repour (pour R2c): rebuilt with this many pieces, refused by the engine, or cancelled; and how long its rebuild took.
public struct PcbRepourOutcome: Sendable, Equatable {
    public enum Refusal: Sendable, Equatable { case engine(PcbPour.Reason) }
    public enum Status: Sendable, Equatable { case poured(pieces: Int), refused(Refusal), cancelled }
    public var pour: PolygonID
    public var status: Status
    public var milliseconds: Int
}

/// U3: `pour` already repoured as `pieces`, the Polygon modal's drawn preview of exactly `polygon`, the row of `version`'s board.
public struct PcbRepourPrepared: Sendable {
    public let version: VersionToken
    public let pour: PolygonID
    public let polygon: Polygon
    public let pieces: [PcbPour.Piece]
    public init(version: VersionToken, pour: PolygonID, polygon: Polygon, pieces: [PcbPour.Piece]) {
        (self.version, self.pour, self.polygon, self.pieces) = (version, pour, polygon, pieces)
    }
}

/// A repour of one version (`DocumentSession.repour(_:at:)`): delta B of the pours it rebuilt, stamped with that version and board.
public struct PcbRepourRun: Sendable {
    public let version: VersionToken
    /// The stamp's board: the rebase rule compares the live board with it.
    public let board: Board
    public let delta: BoardDelta
    /// The polygon slots `delta` repours.
    public let pours: Set<UInt32>
    public let outcomes: [PcbRepourOutcome]
}

extension PcbRepourRun {
    /// Delta B of the poured outcomes' pieces on `board` (a pour whose pieces equal its stored ones, `PcbPour.stores`, adds no
    /// row but still joins `pours`): `repour(_:at:)`'s assembly, and U3's landing of the Polygon modal's last drawn preview.
    public init(version: VersionToken, board: Board, outcomes: [(PcbRepourOutcome, [PcbPour.Piece])]) {
        var delta = BoardDelta(), pours = Set<UInt32>()
        for (outcome, pieces) in outcomes {
            guard case .poured = outcome.status, let b = PcbPour.delta(outcome.pour, pieces: pieces, on: board) else { continue }
            pours.insert(outcome.pour.slot)
            if !PcbPour.stores(b, on: board) { delta.added += b.added; delta.removed.formUnion(b.removed) }
        }
        self.init(version: version, board: board, delta: delta, pours: pours, outcomes: outcomes.map(\.0))
    }
}

/// Where a repour's delta B went (`PcbEditingSession.land`): published as `version` (`chained`: the later pours B itself names, to
/// repour next), or refused with nothing published:
/// - `stale`: a delta since its stamp names one of its pours, or the version moved while B was checked: repour these (all of B's
///   pours, as B is dropped whole) on the live version;
/// - `undone`: a redo stands (the live version came from an undo), so B would join a step it did not start from and drop the
///   redo; repour after the next edit or the last redo;
/// - `unsaveable`: the writer cannot save the board with B (a component move or a closed gate in the same version,
///   `PcbDocument.polygonEditBlocker`, or the commit check), the reason; the board stays unpoured and saveable.
public enum PcbRepourLanding: Sendable, Equatable {
    case landed(version: VersionToken, chained: [PolygonID])
    case stale([PolygonID])
    case undone
    case unsaveable(String)
}

extension EditingSession where Archive == PcbConstraintArchive {
    /// The pours that need a repour, as `DocumentSession.needsRepour`.
    public func needsRepour() async -> [PolygonID] { await session.needsRepour() }
    /// Their names, as `DocumentSession.repourNames`.
    public func repourNames() async -> [String] { await session.repourNames() }
    /// As `DocumentSession.pourEngine(at:)`.
    public func pourEngine(at version: VersionToken) async -> PcbPour? { await session.pourEngine(at: version) }
    /// As `DocumentSession.pourEngine()`.
    public func pourEngine() async -> PcbPour? { await session.pourEngine() }
    /// As `DocumentSession.repour(_:at:)`.
    public func repour(_ ids: [PolygonID], at version: VersionToken, prepared: PcbRepourPrepared? = nil) async throws(CommandError) -> PcbRepourRun {
        try await session.repour(ids, at: version, prepared: prepared)
    }

    /// Lands `run`'s delta B on the live version into the top undo step (`applyJoining`: one undo reverts the edit and its repour).
    /// The rebase rule: on a live version other than the stamp, B lands only when the change from the stamp's board to the live one
    /// names none of its pours (`PcbRepour.touched`, the per-delta test over the whole span: the copper B would land on differs from
    /// the copper it saw only there) and leaves their own pieces as they were (B removes them by slot); else B is dropped whole and
    /// `.stale` names all its pours.
    /// B passes `BoardDelta.applied` and the writer's commit check, not `BoardDelta.refusal`: its rows are pour pieces, which a
    /// user edit may not add or remove. The pours it settled join the version's `repoured` set, less those B itself names, and leave
    /// the earlier rounds (one round per pour). Refused (`PcbRepourLanding`) while a redo stands, when the writer cannot save the
    /// result while it saves the live version, or when the version moves meanwhile. Built and checked off the actor, as `apply`.
    /// `joining` false (pour R2d, Repour Selected / Repour All): a "Repour" step of its own, never `.undone`. An empty B that names
    /// pours (identical rebuilds, I2) publishes only the `repoured` change, skipping the writer checks (the board is unchanged).
    public func land(_ run: PcbRepourRun, as lease: ControlLease? = nil, joining: Bool = true) async throws -> PcbRepourLanding {
        let live = await current
        guard !run.pours.isEmpty else { return .landed(version: live.token, chained: []) }
        if joining, await !session.joinable { return .undone }
        let board = live.document.board
        let all = board.polygons.ids.filter { run.pours.contains($0.slot) }
        let (refusal, next, chained) = try await Task.detached(priority: .userInitiated) { () throws -> (PcbRepourLanding?, PcbDocument, Set<PolygonID>) in
            var next = live.document
            // `SWIFTIUM_TIMING=1` prints the landing's split (DF-1426 (3)): applied (rebase, B, chain), check, publish.
            let applying = ContinuousClock.now
            if live.token != run.version, !PcbRepour.rebaseRefusals(run.pours, live: board, since: run.board).isEmpty { return (.stale(all), next, []) }
            next.board = try run.delta.applied(to: board).board
            let chained = PcbRepour.touched(next.board, since: board), settled = run.pours.subtracting(chained.map(\.slot))
            // A settled pour's copper is current (owner rule: Swiftium's rebuild wins): its row's `pourStale` clears, and the writer
            // stores POURED=TRUE, COPPERINVALID=FALSE, COPPERINVALIDATE=FALSE where the record stores them.
            var cleared = false
            for slot in settled.sorted() {
                guard let id = PolygonID(board.document, slot), var row = next.board.polygons[id], row.pourStale else { continue }
                row.pourStale = false
                try next.board.polygons.update(id, to: row)
                cleared = true
            }
            PhaseTiming.report("repour.land.applied", ContinuousClock.now - applying)
            next.repoured = next.repoured.compactMap { round -> (board: Board, pours: Set<UInt32>)? in
                let pours = round.pours.subtracting(settled)
                return pours.isEmpty ? nil : (board: round.board, pours: pours)
            }
            if !settled.isEmpty { next.repoured.append((board: next.board, pours: settled)) }
            // pcb-copper C2a: the commit check skips a version the writer refuses polygon edits on; B must not make one.
            // An empty B (every rebuild equals its stored pieces) clearing no pour state leaves the live board, which passed both:
            // only `repoured` publishes.
            if run.delta.added.isEmpty && run.delta.removed.isEmpty && !cleared { return (nil, next, chained) }
            if let why = next.polygonEditBlocker, live.document.polygonEditBlocker == nil { return (.unsaveable(why), next, []) }
            do { try PhaseTiming.measure("repour.land.check") { try PcbConstraintArchive.checked(next) } } catch { return (.unsaveable(String(describing: error)), next, []) }
            return (nil, next, chained)
        }.value
        if let refusal { return refusal }
        do {
            let result = try await PhaseTiming.measure("repour.land.publish") { try await applyJoining(next, base: live.token, label: "Repour", as: lease, joining: joining) }
            return .landed(version: result.version, chained: next.board.polygons.ids.filter(chained.contains))
        } catch CommandError.staleVersion { if joining, await !session.joinable { return .undone }; return .stale(all) }
    }

    /// The fixpoint (CLI `pcb repour`, "Repour All"): repours `ids` on the current version, lands B, then repours the pours B named,
    /// until none; a stale landing repours all of B's pours on the live version; an undone one stops; an unsaveable one throws
    /// (refused). Ends: B names only pours of a higher `POURINDEX`. Returns every round's outcomes, the last per pour first-to-last;
    /// a pour rebuilt but not landed (cancelled before its landing, or an undone landing) is `cancelled`, never `poured`.
    /// `newStep` (the Repour Selected / Repour All commands): the first landing is a "Repour" step of its own, the next rounds join it.
    /// `prepared`: the first round's drawn pour (`repour(_:at:prepared:)`; dropped when the live version is not its own).
    public func repourSettling(_ ids: [PolygonID], as lease: ControlLease? = nil, newStep: Bool = false, prepared: PcbRepourPrepared? = nil) async throws -> [PcbRepourOutcome] {
        var outcomes: [PcbRepourOutcome] = [], pending = ids, joining = !newStep, prepared = prepared
        func notLanded(_ run: PcbRepourRun) {
            for i in outcomes.indices where run.pours.contains(outcomes[i].pour.slot) { outcomes[i].status = .cancelled }
        }
        while !pending.isEmpty, !Task.isCancelled {
            let run = try await repour(pending, at: await current.token, prepared: prepared)
            prepared = nil
            outcomes.removeAll { o in run.outcomes.contains { $0.pour == o.pour } }
            outcomes += run.outcomes
            guard !Task.isCancelled else { notLanded(run); break }
            switch try await land(run, as: lease, joining: joining) {
            case let .landed(_, chained): pending = chained; joining = joining || !run.pours.isEmpty
            // Not landed: the next round replaces these outcomes, unless a cancellation ends the loop first.
            case let .stale(pours): notLanded(run); pending = pours
            case .undone: notLanded(run); pending = []
            case let .unsaveable(why): throw CommandError.refused(reason: "The PCB writer cannot save this repour: \(why)")
            }
        }
        return outcomes
    }
}
