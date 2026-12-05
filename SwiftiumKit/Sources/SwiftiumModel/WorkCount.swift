#if DEBUG
import Synchronization
#endif

/// Debug-only counts of heavy work per document (stage 2 work index, plans/stage2-plan.md D3): a test tracks a `DocumentID`,
/// runs an action and checks the counts against `tools/perf-baseline.json`. Keyed by document (not a task local, the pipeline
/// uses `Task.detached`), so parallel tests never see each other's work. Outside DEBUG `record` is an empty inlined call and
/// the readers do not exist (guard them with `#if DEBUG`). App-level work (command lists, view bodies) is counted by `Perf`.
public enum WorkCount {
    /// `scenePatch`: a scene patched from the previous version's (Q-P1) instead of a full `scene` build. `preflight`: a
    /// Properties draft's writer preflight (`EditingState.preflight`). `commentScan`: board text rows visited by
    /// `TextResolver`'s owner-comment scan (O(texts) per open; quadratic once was 36 s on the TI board). `board6`: Board6
    /// layer stack decodes (`PcbDocument.stackEditor`). `pickerScan`: a `PCBPicker` reusing an earlier version's that still
    /// scanned every scene object for its object lists (a text-only patched scene takes the previous lists instead).
    /// `sceneSlots`: track, arc, fill and text slots the parts of a full scene build visit, each slot once (a part walking
    /// the slots of another, as the track parts once walked every arc, multiplies it). `rowCompares`: rows two versions of a
    /// board compare to find what changed (`changedSlots` of the scene, index and picker patches, `samePrimitives` of the
    /// commit and dirty checks); only slots written since the versions parted are compared (`Table.slotsThatMayDiffer`).
    /// `patchScan`: a scene patch that scanned every object of the previous scene for the changed primitives' objects (no picker of
    /// that scene listed them, `PCBSceneLineage.objectLists`). `renderGroups`: layer groups a Metal renderer patched from the drawn
    /// one built or patched; `renderObjects`: scene objects (drill holes included) such a renderer encoded into GPU buffers (a
    /// patched group only its changed, added and removed objects). `compile`: a project merge build (`ProjectSession.snapshot`
    /// building a `CompiledProject`, never a cached snapshot), keyed by `ProjectSession.compileDocument`. `vectorTriangles`: body
    /// triangles the hybrid vector 3D export keeps after clipping; `vectorPaths`: merged body paths it draws (once per export).
    /// `drcLands`: copper lands the rule check built (`PcbCopper`: a full pass builds every land, a live advance only the changed
    /// and added refs', barrels apart); `drcBarrels`: plated barrel lands at removed inner lands it built (`PcbCopper.barrels`,
    /// DF-34; full pass and advance alike); `drcHoles`: holed pads and vias a full pass's hole kinds (HoleSize, MinimumAnnularRing) read, only when
    /// such a rule is given (`PcbDrc.fullHoles`; a live advance reads its few changed ones uncounted); `drcHolePairs`: hole pairs a
    /// full pass's HoleToHoleClearance met (both holes read; full pass only, with such a rule); `drcDeadCopper`: free copper objects and polygons a full pass's dead-copper part tested, only under an Un-Routed Net rule (`PcbDrc.fullDeadCopper`);
    /// `drcBoardOutline`: copper lands a full pass measured against board outline or cutout edges near them, only under a
    /// BoardOutlineClearance rule with a board outline (`PcbDrc.fullOutlineClearance`); `drcCreepage`: copper land pairs whose
    /// straight gap a full pass's Creepage part computed (governed, bounds within the rule's distance; only with a Creepage rule,
    /// `PcbDrc.fullCreepage`; advances not counted); `drcAntennae`: track and arc ends a
    /// full pass's NetAntennae part tested (two per governed object, `PcbDrc.fullAntennae`); `drcPlacement`: components a full pass's placement kinds (Height) read, only when such a rule is given
    /// (`PcbDrc.fullPlacement`; advances uncounted); `drcVias`: vias a full pass's RoutingVias rule read
    /// (`PcbDrc.fullVias`; advances not counted, only with such a rule); `drcPolygons`: live polygons a full pass's UnpouredPolygon rule
    /// read (`PcbDrc.fullPolygons`; advances not counted, only with such a rule); `drcNetLengths`: live routed tracks, arcs and vias a
    /// full pass bucketed by net for the length kinds (`PcbDrc.fullLengths`; advances not counted, only with a Length, MatchedLengths or DiffPairsRouting rule); `drcDiffPairs`: P/N row pairs a full
    /// pass's DiffPairsRouting part tested exactly after its box prefilter (`PcbDrc.fullDiffPairs`; advances not counted); `drcMaskSlivers`: solder mask
    /// openings a full pass's MinimumSolderMaskSliver read (`PcbDrc.fullMaskSilk`; full pass only, with such a rule); `drcSilkMask`:
    /// silk objects (one per owner and overlay) a full pass's SilkToSolderMaskClearance read (same); `drcSilkPairs`: the silk objects a
    /// full pass's SilkToSilkClearance read (same); `drcSilkBoard`: the silk objects a full pass's SilkToBoardRegionClearance read
    /// (same, with a board outline); `drcPlaneHoles`: holes a full pass's PlaneClearance rule
    /// tested on internal planes (`PcbDrc.fullPlaneHoles`; advances not counted, only with such a rule); `drcPolygonConnect`: touching (land, pour)
    /// pairs a full pass's PolygonConnect rule measured (`PcbDrc.fullPolygonConnect`; advances not counted, only with such a rule); `drcConnectPours`:
    /// pours whose every land a live PolygonConnect preview decided again (`PcbDrc.previewPolygonConnect`: pours whose pieces the
    /// delta changes without editing the polygon; 0 for a polygon outline drag and for component moves); `drcSmd`: SMD pads a full pass's ViasUnderSMD and
    /// SMDToCorner part read (`PcbDrc.fullSmd`; advances not counted, only with such a rule); `drcAngles`: track and arc ends a full
    /// pass's AcuteAngle part read (`PcbDrc.fullAngles`; advances not counted, only with such a rule); `drcLayers`: vias (LayerPairs)
    /// and tracks and arcs (RoutingLayers) a full pass read (`PcbDrc.fullLayers`; advances not counted, only with such a rule); `drcRooms`: components a full pass's RoomDefinition part read
    /// (`PcbDrc.fullRooms`; advances not counted, only with such a rule); `floodLands`: connectivity nodes a re-flood visited after a removal (`PcbConnectivity`). `check`: a
    /// board commit's capability check from the writer's rules and record encoders (`PcbDocument.checkWritable`, 1e), which
    /// builds and verifies no container; `encode` and `verify` count the full writer runs (the background run, the save).
    /// `gpuPairs`: land pairs a full DRC pass sent to its narrow phase (`PcbNarrowBatch`); `gpuFallback`: its pending pairs the
    /// CPU's `gap` decided (not sent, not certified, or all of them when the narrow phase was unavailable). Neither without one.
    /// `repourRowCompares`: changed rows the pour R2c per-delta trigger (`PcbRepour.touched`) looked at, old and new side each.
    /// `pourRebuilds`: `PcbPour.rebuild` calls that passed its refusal checks and reached the engine (R3c).
    /// `checkEncodes`: rows whose record a commit check (`check`) encoded, each record encoder or structural append call; an
    /// appended row taking the last passing check's record (repour-opt I1, `PcbDocument.checkMemo`) is not one. Gated only by
    /// the entries that list it (`PerfBaseline.check`).
    /// `junctionOrderScans`: drawing order scans of a schematic's automatic junction step (`Schematic.normalizeWiring`: one to
    /// find where new junctions go, one to drop those that go; at most 2 per call, whatever the junction count; B1815).
    public enum Kind: String, Sendable, Hashable, CaseIterable { case encode, verify, parse, scene, scenePatch, index, preflight, commentScan, board6, pickerScan, sceneSlots, rowCompares, patchScan, renderGroups, renderObjects, compile, vectorTriangles, vectorPaths, drcLands, drcBarrels, drcHoles, drcHolePairs, drcDeadCopper, drcBoardOutline, drcCreepage, drcAntennae, drcPlacement, drcVias, drcPolygons, drcSmd, drcAngles, drcLayers, drcRooms, drcMaskSlivers, drcSilkMask, drcSilkPairs, drcSilkBoard, drcNetLengths, drcDiffPairs, drcPlaneHoles, drcPolygonConnect, drcConnectPours, floodLands, check, gpuPairs, gpuFallback, repourRowCompares, pourRebuilds, checkEncodes, junctionOrderScans }

    #if DEBUG
    /// Counts and the parent-to-children map share one lock, so tracking a child and untracking its parent never interleave.
    private struct State { var table: [DocumentID: [Kind: Int]] = [:]; var children: [DocumentID: [DocumentID]] = [:] }
    private static let state = Mutex(State())
    /// The id the current task's work counts on instead of the document's own: a session's background writer run
    /// (`EditingSession.backgroundWork`), so an action's counts never include work that finishes after it.
    @TaskLocal public static var redirect: DocumentID?

    /// Starts counting for `document` (counts reset to zero).
    public static func track(_ document: DocumentID) { state.withLock { $0.table[document] = [:] } }
    /// Tracks `child` (its own counts) when `parent` is tracked: a lazily parsed library item along its library. `untrack(parent)`
    /// untracks it too.
    public static func track(_ child: DocumentID, along parent: DocumentID) {
        state.withLock { s in
            guard s.table[parent] != nil else { return }
            s.table[child] = [:]
            s.children[parent, default: []].append(child)
        }
    }
    public static func untrack(_ document: DocumentID) {
        state.withLock { s in
            s.table.removeValue(forKey: document)
            for child in s.children.removeValue(forKey: document) ?? [] { s.table.removeValue(forKey: child) }
        }
    }
    /// Zeroes the counts of a tracked document.
    public static func reset(_ document: DocumentID) { state.withLock { if $0.table[document] != nil { $0.table[document] = [:] } } }

    /// An untracked document costs one lock and nothing else.
    public static func record(_ kind: Kind, _ document: DocumentID, count: Int = 1) {
        let document = redirect ?? document
        state.withLock { if $0.table[document] != nil { $0.table[document]![kind, default: 0] += count } }
    }

    public static func count(_ kind: Kind, _ document: DocumentID) -> Int { state.withLock { $0.table[document]?[kind] ?? 0 } }
    /// Every kind's count, zeros included.
    public static func counts(_ document: DocumentID) -> [Kind: Int] {
        state.withLock { s in Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, s.table[document]?[$0] ?? 0) }) }
    }
    #else
    @inlinable @inline(__always) public static func record(_ kind: Kind, _ document: DocumentID, count: Int = 1) {}
    @inlinable @inline(__always) public static func track(_ child: DocumentID, along parent: DocumentID) {}
    #endif
}
