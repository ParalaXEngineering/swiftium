// The live rule check of a board session (batch C 4b + 4c, 1 of 2): one `PcbDrc` (violations keyed, copper graph) per
// document, derived per version from the last built state (`PcbDrc.advanced`, through the session's patched `SpatialIndex`),
// so an edit, an undo and a redo advance it; a version it cannot advance to (a reparse, a rule, class or net edit) and a
// state whose graph went stale after a removal get a full pass, in the same background build (latest wins: a newer version
// cancels it). The board tab's markers, status, drag preview and ratsnest read it (`PcbViewer`, 2 of 2, batch D).
import Foundation
import Synchronization
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

extension DocumentSession where Document == PcbDocument {
    /// The live check state of the current version: the board's enabled rules, the copper graph, every violation keyed. Nil
    /// when the build failed (cancelled). The first call starts the full pass; later versions advance from it.
    public func liveCheck() async -> PcbDrc? {
        await liveCheckOfVersion()?.state
    }

    /// The live check state and the version it describes (the canvas drops a state of a version it no longer shows).
    public func liveCheckOfVersion() async -> (version: VersionToken, state: PcbDrc)? {
        (try? await derived(DerivedKey<PcbDrc>("PcbLiveCheck"), orDerive: pcbLiveCheckBuilder(self))).map { ($0.version, $0.value) }
    }

    /// DF-1109, Tools > Design Rule Check: a FULL pass of the current version, never advanced from the kept state (and not kept:
    /// the next edit advances from the last live state as before). Nil when a newer version was published meanwhile.
    public func fullLiveCheck() async -> (version: VersionToken, state: PcbDrc)? {
        guard let (version, index) = try? await derived(DerivedKey<SpatialIndex>(), orDerive: pcbSpatialIndexBuilder()), current.token == version else { return nil }
        let board = current.document.board, outline = current.document.boardOutline()
        // ponytail: not cancelled by a newer version (the caller drops a state of another version); cancel it if a run ever overlaps edits.
        let state = await Task.detached(priority: .userInitiated) {
            let rules = board.rules.rules.filter(\.enabled)
            // drc-view U4: the board outline as the CLI passes it (C5); the batch Rules To Check list decides what is reported.
            var state = PcbDrc(board, scene: PCBScene(board, triangulates: false), rules: rules, index: index, boardOutline: outline)
            state.unreported = board.rulesToCheck.off(rules, online: false)
            return state
        }.value
        return (version, state)
    }

    /// The rule oracle of the current version's enabled rules and that version, built on a background task once asked per version
    /// (`DerivedKey<PcbRuleOracle>`): the route head's widths while the live check has not ended (DF-1119 closed). Nil when
    /// the build was cancelled.
    public func ruleOracle() async -> (version: VersionToken, oracle: PcbRuleOracle)? {
        (try? await derived(DerivedKey<PcbRuleOracle>("PcbRuleOracle"), orDerive: { PcbRuleOracle($0.board, rules: $0.board.rules.rules.filter(\.enabled)) }))
            .map { ($0.version, $0.value) }
    }

    /// The lands of the current version's whole-board scene (`DerivedKey<PcbCopper>("PcbCopper")`), barrels included (DF-34; the
    /// pour engine skips them), built once per version for the full builds that need them, whichever asks first: the live check's
    /// full pass and the pour engine's full build (DF-1426; the other waits for that build instead of building its own scene and
    /// lands). Nil when the caller is cancelled (asking then would start a newer version's build) or the build was superseded or
    /// dropped.
    /// ponytail: the last version's lands and their scene stay held here until the next full build asks (the shapes are shared
    /// with the live check and the engine); dropped with the engine on eviction.
    func wholeCopper() async -> PcbCopper? {
        guard !Task.isCancelled,
              case let .ready(copper, _) = await result(pcbCopperKey, orDerive: { PcbCopper($0.board, scene: PCBScene($0.board, stopsWhenCancelled: true, triangulates: false), barrels: true) })
        else { return nil }
        return copper
    }
}

let pcbCopperKey = DerivedKey<PcbCopper>("PcbCopper")

extension EditingSession where Archive == PcbConstraintArchive {
    /// The live check state of the current version, as `DocumentSession.liveCheck`.
    public func liveCheck() async -> PcbDrc? { await session.liveCheck() }
    /// The live check state and its version, as `DocumentSession.liveCheckOfVersion`.
    public func liveCheckOfVersion() async -> (version: VersionToken, state: PcbDrc)? { await session.liveCheckOfVersion() }
    /// A full pass of the current version, as `DocumentSession.fullLiveCheck`.
    public func fullLiveCheck() async -> (version: VersionToken, state: PcbDrc)? { await session.fullLiveCheck() }
    /// The rule oracle of the current version and that version, as `DocumentSession.ruleOracle`.
    public func ruleOracle() async -> (version: VersionToken, oracle: PcbRuleOracle)? { await session.ruleOracle() }
}

/// A binary PCB session's live check builder (`DerivedKey<PcbDrc>("PcbLiveCheck")`): advances the last state it built when the
/// version allows it, else runs the full pass. The session is held weakly: the index comes from its derived `SpatialIndex`
/// (the patched one), a fresh index when the session is gone.
func pcbLiveCheckBuilder(_ session: DocumentSession<PcbDocument>) -> @Sendable (PcbDocument) async throws -> PcbDrc {
    let last = LastBuilt<PcbDrc>()
    return { [weak session] document in
        // A board-shape edit changes the Board6 record only: `advanced` rebuilds when this outline differs from its state's.
        let board = document.board, outline = document.boardOutline()
        let index = try await session?.derived(DerivedKey<SpatialIndex>(), orDerive: pcbSpatialIndexBuilder()).value ?? SpatialIndex(board)
        try Task.checkCancellation()
        let previous = last.state.withLock { $0 }
        var state = previous.flatMap { $0.value.advanced(to: board, index: index, boardOutline: outline) }
        // ponytail: a stale graph (a huge island lost a land) gets its full pass here, in this background build, instead of
        // publishing the stale state first (DF-842: the derived value publishes once per version; a second, refreshed value
        // per version needs a second channel the canvas would subscribe to).
        if state == nil || state!.connectivity.isStale {
            let rules = board.rules.rules.filter(\.enabled)
            if let copper = await session?.wholeCopper() {
                try Task.checkCancellation()
                state = PcbDrc(board, copper: copper, rules: rules, index: index, boardOutline: outline)
            } else {
                try Task.checkCancellation()
                state = PcbDrc(board, scene: PCBScene(board, stopsWhenCancelled: true, triangulates: false), rules: rules, index: index, boardOutline: outline)
            }
            // drc-view U4: only the online Rules To Check kinds are reported (an empty list: none, as Altium); the oracle keeps
            // every enabled rule for routing and the drag preview. `advanced` keeps it.
            state!.unreported = board.rulesToCheck.off(rules, online: true)
        }
        try Task.checkCancellation()
        last.state.withLock { $0 = (board, state!) }
        return state!
    }
}
