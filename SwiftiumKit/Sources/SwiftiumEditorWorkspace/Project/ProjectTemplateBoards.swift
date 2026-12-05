import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

// MARK: Board Templates page (mockup ProjectTemplateBoards)

extension ProjectTemplateViewModel {
    public typealias BoardRead = ProjectTemplate.BoardRead

    /// The page's state: each entry's PcbDoc read (by manifest path), the selection (an index in `boards`), the "Generate a
    /// board" form and the last refusal.
    public struct BoardPage {
        public var reads: [String: BoardRead] = [:]
        public var selection: Int?
        public var form = BoardForm()
        public var error: String?
        /// The "Will write" list of the form's fab profile (`refreshFabPlan`) and why it could not be planned.
        public var plan: [ProjectTemplate.FabItem] = []
        public var planError: String?

        /// Publishes a load's read: the selection stays while its entry exists, else the default board, else the first.
        mutating func read(_ reads: [String: BoardRead], boards: [ProjectTemplate.Resource]) {
            self.reads = reads
            if !(selection.map { boards.indices.contains($0) } ?? false) { selection = boards.firstIndex { $0.isDefault == true } ?? boards.indices.first }
        }
    }

    /// The "Generate a board" form, every length as typed in `unit`.
    public struct BoardForm: Equatable {
        public enum Mode: String, CaseIterable, Hashable { case size = "Size", standard = "Standard" }
        public var mode = Mode.size
        public var standard = BoardGenerator.Standard.rpiHat
        public var width = "80", height = "60", cornerRadius = "0", holeDiameter = "3.2", holeInset = "4", edgeMargin = "0.25"
        /// Empty: `defaultName`.
        public var name = ""
        /// Fab profile block: nil = None (today's generated defaults); `fabClass` is a Eurocircuits profile id (JLCPCB has one class).
        public var fab: FabProfile.Fab?
        public var fabClass = "6C", layers = 4, thickness = 1.55
        /// "None", a `BoardGenerator.holePresets` name or "Custom" (the typed diameter and inset).
        public private(set) var holePreset = "M3"
        /// The Templates mechanical layer with the connector guides.
        public var templatesLayer = true
        /// The template's unit (set by each load); a change converts the typed lengths to it.
        public var unit = LengthUnit.mm {
            didSet {
                guard unit != oldValue else { return }
                for key in [\BoardForm.width, \.height, \.cornerRadius, \.holeDiameter, \.holeInset, \.edgeMargin] {
                    if let mm = Self.millimetres(self[keyPath: key], oldValue) { self[keyPath: key] = ProjectTemplateViewModel.number(mm, unit) }
                }
            }
        }
        public init() {}

        /// A typed board length in mm, rounded to 1 µm so a mm value shown in mils (0.254 µm steps) reads back as typed.
        /// ponytail: board geometry finer than 1 µm is not kept.
        static func millimetres(_ text: String, _ unit: LengthUnit) -> Double? { ProjectTemplateViewModel.millimetres(text, unit).map { ($0 * 1000).rounded() / 1000 } }

        public static let holePresetNames = ["None"] + BoardGenerator.holePresets.map(\.name) + ["Custom"]

        /// Picks a preset: None clears the holes, a preset fills the diameter and the inset (diameter + 1), Custom keeps the text.
        public mutating func setHolePreset(_ name: String) {
            holePreset = name
            if name == "None" { holeDiameter = ""; holeInset = "" }
            else if let preset = BoardGenerator.holePresets.first(where: { $0.name == name }) {
                holeDiameter = ProjectTemplateViewModel.number(preset.diameter, unit)
                holeInset = ProjectTemplateViewModel.number(BoardGenerator.defaultInset(diameter: preset.diameter), unit)
            }
        }

        /// The Eurocircuits classes; JLCPCB's single "Standard" (2-layer is its own row in `FabProfile`).
        public var classes: [String] { fab == .eurocircuits ? FabProfile.all.filter { $0.fab == .eurocircuits }.map(\.id) : fab == .jlcpcb ? ["Standard"] : [] }
        /// The profile the fab, class and layers pick; nil for None or a layer count the fab has no build-up for.
        public var profile: FabProfile? {
            guard let fab else { return nil }
            let tag = fab == .jlcpcb ? "jlcpcb-standard" : "eurocircuits-\(fabClass)"
            return try? FabProfile.named(tag, layers: layers)
        }
        /// The build-up thicknesses the profile offers for `layers`.
        public var thicknesses: [Double] { profile?.thicknesses(layers: layers) ?? [] }
        /// The build-ups of the picked thickness, the first being the default (several only for JLCPCB).
        public var buildUps: [FabProfile.Stackup] { (try? profile?.stackups(layers: layers, thickness: thickness)) ?? [] }
        /// The picked build-up name; nil = the default.
        public var buildUp: String?
        /// The build-up name the plan uses: the pick when `buildUps` still has it, else nil (the default).
        public var effectiveBuildUp: String? { buildUp.flatMap { name in buildUps.contains { $0.name == name } ? name : nil } }
        /// The profile's add call, nil when None or the thickness is not offered.
        public var fabPlan: (profile: FabProfile, layers: Int, thickness: Double, buildUp: String?)? {
            guard let profile, thicknesses.contains(where: { abs($0 - thickness) < 0.001 }) else { return nil }
            return (profile, layers, thickness, effectiveBuildUp)
        }
        /// Changes the fab: its first class, 4 layers when the fab has no `layers` build-up, and the default thickness.
        public mutating func setFab(_ fab: FabProfile.Fab?) {
            self.fab = fab
            fabClass = classes.first ?? fabClass
            if let fab, !FabProfile.layerCounts(fab).contains(layers) { layers = 4 }
            if let first = thicknesses.first { thickness = first }
        }
        /// Amber text (Create stays allowed) when the build-up is thicker than the class takes.
        public var thicknessWarning: String? {
            guard let profile, thickness > profile.rules.maxThickness else { return nil }
            return "\(profile.display) takes boards up to \(ProjectTemplateViewModel.length(profile.rules.maxThickness, unit)); \(ProjectTemplateViewModel.length(thickness, unit)) is thicker."
        }
        /// Changes when the plan must be recomputed.
        public var planKey: String { fabPlan.map { "\($0.profile.tag) \($0.layers) \($0.thickness) \($0.buildUp ?? "")" } ?? "" }

        /// The standard's title or "80x60".
        public var defaultName: String { mode == .standard ? standard.title : "\(width)x\(height)" }

        /// The generator options in mm, or the field that is not a length.
        public func options() throws -> BoardGenerator.Options {
            func number(_ label: String, _ text: String) throws -> Double {
                guard let value = Self.millimetres(text, unit) else { throw CommandError.invalidArgument("\(label) is not a length: \(text)") }
                return value
            }
            let margin = try number("Edge margin", edgeMargin)
            if mode == .standard { return .init(standard: standard, edgeMargin: margin, templatesLayer: templatesLayer) }
            let holes = !holeDiameter.trimmingCharacters(in: .whitespaces).isEmpty
            return .init(width: try number("Width", width), height: try number("Height", height), cornerRadius: try number("Corner radius", cornerRadius),
                         holeDiameter: holes ? try number("Hole diameter", holeDiameter) : nil, holeInset: holes ? try number("Hole inset", holeInset) : nil,
                         edgeMargin: margin, templatesLayer: templatesLayer)
        }
    }

    /// One row of the list: a manifest entry (`index` in `boards`), its read and the standard its size matches.
    public struct BoardRow: Identifiable {
        public let index: Int, path: String, include: Bool, isDefault: Bool
        public let read: BoardRead?
        /// The template's unit.
        public let unit: LengthUnit
        public var id: Int { index }
        public var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
        /// Not read yet (the load that lists it is publishing) or unreadable.
        public var error: String? { read == nil ? "Not read" : read?.error }
        public var isReadable: Bool { read != nil && read?.error == nil }
        /// The generator standard whose size (either orientation, within 0.1 mm) this board has.
        public var standard: BoardGenerator.Standard? {
            guard let read, isReadable else { return nil }
            return BoardGenerator.Standard.allCases.first { s in
                let spec = s.spec
                return (abs(spec.width - read.width) < 0.1 && abs(spec.height - read.height) < 0.1) || (abs(spec.width - read.height) < 0.1 && abs(spec.height - read.width) < 0.1)
            }
        }
        /// "80 × 60 mm".
        public var size: String { read.map { "\(ProjectTemplateViewModel.number($0.width, unit)) × \(ProjectTemplateViewModel.length($0.height, unit))" } ?? "" }
        /// "80 × 60 mm", "RPi HAT 65 × 56.5 mm" for a standard.
        public var listTitle: String { standard.map { "\($0.title) \(size)" } ?? size }
        /// "outline, 4 holes".
        public var fileLine: String {
            guard let read, isReadable else { return "" }
            return "\((path as NSString).lastPathComponent) · outline, \(read.holes.count) hole\(read.holes.count == 1 ? "" : "s")"
        }
    }

    /// Whole millimetres as "65", else one decimal as "56.5" (the mockup's rounding).
    public nonisolated static func mm(_ value: Double, decimals: Int = 1) -> String {
        var text = String(format: "%.\(decimals)f", value)
        while text.contains("."), text.hasSuffix("0") || text.hasSuffix(".") { text.removeLast() }
        return text
    }

    public var boardRows: [BoardRow] {
        (template?.boards ?? []).enumerated().map { index, entry in
            BoardRow(index: index, path: entry.path, include: entry.include, isDefault: entry.isDefault == true, read: boardPage.reads[entry.path], unit: unit)
        }
    }

    /// The Board Templates page's summary cells.
    public var boardSummary: [(name: String, value: String)] {
        let rows = boardRows, included = rows.count(where: \.include)
        guard let row = rows.first(where: { $0.index == boardPage.selection }), let read = row.read, row.isReadable else {
            return [("Templates", "\(rows.count) · \(included) included")]
        }
        // What `addBoard` would use: the default included stackup when it read, else the starter (not the selected board's own stack).
        let stackup = stackupRows.first { $0.include && $0.isDefault && $0.error == nil }
        let corners = read.cornerRadius > 0 ? "corners R\(Self.length(read.cornerRadius, unit))" : "square corners"
        let holes = Set(read.holes.map(\.diameter))
        return [("Outline", "\(row.size) · \(corners)"),
                ("Holes", read.holes.isEmpty ? "None" : holes.count == 1 ? "\(read.holes.count) × Ø \(Self.length(read.holes[0].diameter, unit))" : "\(read.holes.count) holes"),
                ("Layers", "\(read.copper.count) copper + \(read.mechanical.count) mech"),
                ("New boards use", stackup?.name ?? "Starter 4-layer"),
                ("Source", row.standard?.title ?? "Custom size"),
                ("Templates", "\(rows.count) · \(included) included"),
                ("Check", read.outlineClosed ? "Outline closed" : "Outline open")]
    }

    /// One "Will write" line: `Boards/<name>.PcbDoc` (no state) or a fab item with new / exists.
    public struct WillWrite: Identifiable, Equatable {
        public let text: String, state: String?
        public var id: String { text }
    }

    /// The board file, then each fab item of `boardPage.plan` (empty plan: the board only).
    public var willWrite: [WillWrite] {
        let form = boardPage.form, name = form.name.trimmingCharacters(in: .whitespaces)
        return [WillWrite(text: "Boards/\(name.isEmpty ? uniqueBoardName(form.defaultName) : name).PcbDoc", state: nil)]
            + boardPage.plan.map { WillWrite(text: $0.path, state: $0.state.rawValue) }
    }

    /// Recomputes the plan off the main actor (it reads the manifest and `vias.json`); a stale answer is dropped.
    public func refreshFabPlan() async {
        guard let pick = boardPage.form.fabPlan, !isClosed else { boardPage.plan = []; boardPage.planError = nil; return }
        let url = url, key = boardPage.form.planKey
        let result = await Task.detached { Result { try ProjectTemplate.fabProfilePlan(pick.profile, layers: pick.layers, thickness: pick.thickness, buildUp: pick.buildUp, in: url) } }.value
        guard key == boardPage.form.planKey else { return }
        switch result {
        case .success(let plan): boardPage.plan = plan; boardPage.planError = nil
        case .failure(let error): boardPage.plan = []; boardPage.planError = String(describing: error)
        }
    }

    /// Generates the form's board as `Boards/<name>.PcbDoc` and lists it (a refusal shows as `boardPage.error`), then reloads
    /// and selects it. Runs off the main actor while it leases the folder, one manifest edit at a time.
    public func addBoard() async {
        guard !isClosed, !stackupBusy else { return }
        let form = boardPage.form, name = form.name.trimmingCharacters(in: .whitespaces)
        let options: BoardGenerator.Options
        do { options = try form.options() } catch { boardPage.error = String(describing: error); return }
        let fab = form.fabPlan.map { (profile: $0.profile, layers: $0.layers, thickness: Optional($0.thickness)) }, buildUp = form.fabPlan?.buildUp
        let url = url, lease = DocumentStore.Owner.make(), file = name.isEmpty ? uniqueBoardName(form.defaultName) : name
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        var added: String?
        do { added = try await Task.detached { try await ProjectTemplate.addBoard(options, named: file, fab: fab, buildUp: buildUp, to: url) }.value; boardPage.error = nil }
        catch {
            boardPage.error = switch error as? CommandError {
            case .refused(let reason)?: reason
            case .invalidArgument(let text)?: text
            default: String(describing: error)
            }
        }
        await load()
        await refreshFabPlan()
        if let added, let index = template?.boards.firstIndex(where: { $0.path == added }) { boardPage.selection = index }
    }

    /// `base`, or "<base> 2", "<base> 3"... when an entry already has that file name.
    public func uniqueBoardName(_ base: String) -> String { Self.unique(base, taken: boardRows.map(\.name)) }
}

extension BoardGenerator.Standard {
    /// "RPi HAT", "Arduino Uno", "Feather".
    public var title: String {
        switch self {
        case .rpiHat: "RPi HAT"
        case .arduinoUno: "Arduino Uno"
        case .feather: "Feather"
        }
    }
}
