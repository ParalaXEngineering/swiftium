import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers
import SwiftiumEditor

struct LibrarySettingsView: View {
    @Bindable var model: LibrarySettingsModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var heightClass
    let open: (UUID) -> Void
    @State private var choosing = false
    @State private var purpose: Purpose = .add
    private enum Purpose { case add, location(UUID, LibraryLocationRole) }
    private var selected: RegisteredLibraryStatus? { model.libraries.first { $0.library.id == model.selection } }
    #if os(iOS)
    static let rowHeight: CGFloat = 68, listInsets: CGFloat = 56
    /// A tap selects; the row's light accent background replaces the solid selection, so the subtitle, Open and the toggle
    /// keep their colours.
    private var libraryList: some View {
        List {
            ForEach(model.libraries, id: \.library.id) { status in
                let isSelected = model.selection == status.library.id
                row(status).contentShape(Rectangle()).onTapGesture { model.selection = status.library.id }
                    .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
    #else
    static let rowHeight: CGFloat = 44, listInsets: CGFloat = 16
    private var libraryList: some View {
        List(selection: $model.selection) { ForEach(model.libraries, id: \.library.id) { row($0).tag($0.library.id) } }
    }
    #endif
    private func row(_ status: RegisteredLibraryStatus) -> some View {
        HStack {
            Toggle("Enable \(status.library.name)", isOn: Binding(get: { status.library.enabled }, set: { enabled in Task { await model.setEnabled(status.library, enabled) } }))
                .labelsHidden().accessibilityLabel("Enable \(status.library.name)")
            VStack(alignment: .leading, spacing: 3) {
                Text(status.library.name).fontWeight(.medium)
                Text(status.library.kind.rawValue.uppercased() + " · " + statusText(status)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Open") { open(status.library.id) }.buttonStyle(.bordered).foregroundStyle(Color.primary)
                #if os(macOS)
                // Readable on the Mac's selected row.
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                #endif
                .fixedSize()
        }
    }
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enabled libraries are available to the software. Opening a library uses its saved file access.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            libraryList
                // As tall as its rows (a one-library list is not a mostly empty box), up to the former fixed height.
                .frame(height: min(heightClass == .compact ? 140 : 220, CGFloat(max(model.libraries.count, 1)) * Self.rowHeight + Self.listInsets))
                .accessibilityIdentifier("library-settings-list")
            HStack {
                Button(sizeClass == .compact ? "Add…" : "Add Libraries…", systemImage: "plus") { choose(.add) }
                    .accessibilityLabel("Add Libraries…").accessibilityIdentifier("library-settings-add").fixedSize()
                Button("Remove", systemImage: "minus") { if let selected { Task { await model.remove(selected.library) } } }.disabled(selected == nil)
                Spacer()
                Button("Reload Settings") { Task { await model.reload() } }
            }
            VStack(alignment: .leading, spacing: 12) {
                    if let selected {
                        details(selected)
                    } else {
                        Text("Add DbLib, SchLib, PcbLib, IntLib or Swiftium SQLite files. You can select several files at once.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
                    if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding().frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(model.busy)
        .onChange(of: model.selection, initial: true) { Task { await model.connectIfNeeded(model.selection) } }
        .onDisappear { Task { await model.releaseConnection() } }
        .task {
            await model.load()
            #if DEBUG
            if let raw = EditorSettings.store.string(forKey: "librarySettingsSelect"), let id = UUID(uuidString: raw) { model.selection = id }
            #endif
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: directoryPurpose ? [.folder] : [.data], allowsMultipleSelection: isAdding) { result in
            let selectedPurpose = purpose
            if case let .success(urls) = result { Task {
                switch selectedPurpose {
                case .add: await model.add(urls)
                case let .location(id, role): if let url = urls.first { await model.setLocation(id, role: role, url: url) }
                }
            } } else if case let .failure(error) = result { model.pickerFailed(error) }
        }
    }
    private func choose(_ purpose: Purpose) { self.purpose = purpose; choosing = true }
    private var isAdding: Bool { if case .add = purpose { true } else { false } }
    private var directoryPurpose: Bool { if case let .location(_, role) = purpose { role == .libraryRoot || role == .catalogFolder } else { false } }
    private func statusText(_ status: RegisteredLibraryStatus) -> String {
        if let failed = status.locations.first(where: { $0.state != .ready }) { return "\(roleTitle(failed.role)) · \(stateText(failed.state))" }
        if status.library.isLive { return model.connections[status.library.id]?.shortText ?? "Not connected" }
        return "Ready"
    }
    private func details(_ status: RegisteredLibraryStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            location("Source", role: .source, status: status)
            if status.library.kind == .dblib {
                Text(status.library.isLive
                    ? "Swiftium reads this DbLib's SQL Server tables live and read-only; nothing is stored on this device. Choose a Local SQLite to use a local copy instead."
                    : "Swiftium local override · original DbLib connection is never used or changed. Tables and field mappings must match the SQLite snapshot and remain read-only.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if status.library.isLive { database(status.library) }
                location("Local SQLite", role: .catalog, status: status)
            }
            if status.library.kind == .dblib || status.library.kind == .sqlite {
                location("Library folder", role: .libraryRoot, status: status)
                location("Catalog save folder", role: .catalogFolder, status: status)
                if let source = status.library.locations[.source] {
                    NamingConventionSection(model: model, source: URL(fileURLWithPath: source)).id(status.library.id)
                    SupplierMappingSection(model: model, source: URL(fileURLWithPath: source)).id(status.library.id)
                }
            } else if status.library.kind == .schlib || status.library.kind == .pcblib {
                location("Save folder",role:.catalogFolder,status:status)
            }
        }
    }
    /// The live connection: its status, Refresh, the encryption policy and, for an untrusted certificate, its fingerprint.
    private func database(_ library: RegisteredLibrary) -> some View {
        let status = model.connections[library.id]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Database").font(.callout.weight(.medium))
                    Text(status?.text ?? "Not connected").font(.caption).foregroundStyle(status?.failure == nil ? Color.secondary : .orange)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("library-settings-database-status")
                }
                Spacer(minLength: 6)
                if model.connecting == library.id { ProgressView().controlSize(.small) }
                Button("Refresh") { Task { await model.connect(library.id) } }
                    .disabled(model.connecting != nil).accessibilityIdentifier("library-settings-refresh")
            }
            Toggle("Allow unencrypted connection", isOn: Binding(get: { library.encryption == .allowUnencrypted }, set: { allow in Task { await model.allowUnencrypted(library, allow) } }))
                .font(.callout).disabled(model.connecting != nil).accessibilityIdentifier("library-settings-allow-unencrypted")
            if case let .needsCertificateTrust(fingerprint) = status {
                VStack(alignment: .leading, spacing: 6) {
                    Text("This device does not trust the server's certificate. Compare its SHA-256 fingerprint with the one your database administrator gives you before trusting it.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(LibrarySettingsModel.groupedFingerprint(fingerprint)).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("library-settings-fingerprint")
                    Button("Trust This Certificate") { Task { await model.trustCertificate(library, fingerprint: fingerprint) } }
                        .disabled(model.connecting != nil).accessibilityIdentifier("library-settings-trust")
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
            }
        }
    }
    private func location(_ title: String, role: LibraryLocationRole, status: RegisteredLibraryStatus) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                if let state = status.locations.first(where: { $0.role == role })?.state {
                    Text(stateText(state)).font(.caption2).foregroundStyle(state == .ready ? Color.secondary : .orange)
                }
                Text(status.library.locations[role] ?? "Not configured").font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 6) {
                Button(status.library.locations[role] == nil ? "Choose…" : "Relink…") { choose(.location(status.library.id, role)) }
                    .accessibilityIdentifier("library-settings-\(role.rawValue)")
                if role != .source, status.library.locations[role] != nil {
                    Button(role == .catalog ? "Disconnect" : "Remove") { Task { await model.clearLocation(status.library.id, role: role) } }
                        .accessibilityIdentifier("library-settings-clear-\(role.rawValue)")
                }
            }
        }
    }
    private func roleTitle(_ role: LibraryLocationRole) -> String {
        switch role { case .source: "Source"; case .catalog: "Local SQLite"; case .libraryRoot: "Library folder"; case .catalogFolder: "Save folder" }
    }
    private func stateText(_ state: LibraryLocationStatus.State) -> String {
        switch state { case .ready: "Available"; case .stale: "Saved access is stale · relink"; case .missing: "Missing · relink"; case .unavailable: "Access unavailable · relink" }
    }
}

/// The supplier field mapping saved for one library (G4 d): what Map Fields stored, with Remove per key and Reset (the whole saved mapping, in one registry
/// turn). The list follows every save made through the model (`supplierFieldsVersion`), so Map Fields in an open catalog refreshes it. Choosing columns stays in Map Fields.
private struct SupplierMappingSection: View {
    let model: LibrarySettingsModel
    let source: URL
    @State private var rows: [SupplierField.SavedRow] = []
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Supplier field mapping").font(.callout.weight(.medium))
                Spacer(minLength: 6)
                if !rows.isEmpty {
                    Button("Reset") { Task { await save { try await model.resetSupplierFields(for: source) } } }
                        .accessibilityIdentifier("library-settings-supplier-mapping-reset")
                }
            }
            if rows.isEmpty { Text("No saved mapping").font(.caption).foregroundStyle(.secondary) }
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    Text([row.source, row.transform].compactMap { $0 }.joined(separator: " · ") + " → " + row.column)
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("Remove") { Task { await save { try await model.mergeSupplierFields([row.key: nil], for: source) } } }
                        .accessibilityIdentifier("library-settings-supplier-mapping-remove-\(row.key)")
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("library-settings-supplier-mapping")
        .task(id: model.supplierFieldsVersion) { rows = SupplierField.savedRows(await model.supplierFields(for: source)) }
    }
    private func save(_ operation: () async throws -> [String: String]?) async {
        do {
            error = nil
            if let saved = try await operation() { rows = SupplierField.savedRows(saved) }
        } catch { self.error = "The mapping could not be saved: \(error)" }
    }
}

/// The naming convention of one library (naming plan 4.2): the setting, the fixed explanation of the grammar, the Micro and Kilo letters, the sample the last detection read.
/// Loaded and saved like the mapping section; the detection is the one an open tab or a live connection noted in the model.
private struct NamingConventionSection: View {
    let model: LibrarySettingsModel
    let source: URL
    @State private var setting = NamingSetting()
    /// False until the saved setting is read: no row is marked before that, so Automatic does not flash (DF-931).
    @State private var loaded = false
    @State private var error: String?
    @State private var converting = false
    private static let kinds: [(String, String, String)] = [
        ("Quantity", "Name, Unit", "Value, F = 6.8p · Value, R = 383K · Slew Rate, V/µs = 920m"),
        ("Bound", "Name, Unit (min) / (max)", "Operating Temperature, °C (min) = -40"),
        ("Dual", "Name, Unit @ Condition, Unit", "Voltage Forward, V @ If, A = 900m @ 10m"),
        ("Free data", "_Name", "_Tolerance = ±5%"),
        ("Fixed", "reserved names", "Library Ref, Footprint Ref n"),
    ]
    private static let prefixes = [("f", "10⁻¹⁵"), ("p", "10⁻¹²"), ("n", "10⁻⁹"), ("µ", "10⁻⁶"), ("m", "10⁻³"), ("K", "10³"), ("M", "10⁶"), ("G", "10⁹")]
    private var detection: NamingDetection? { model.namingDetection(for: source).flatMap { $0.basis > 0 ? $0 : nil } }
    private var detectedText: String {
        switch detection?.detected {
        case .swiftium?: "Detected: Swiftium, \(detection!.quantity + detection!.free) of \(detection!.basis) columns."
        case NamingConvention.none?: "Detected: None, no column carries a unit."
        case nil: "Detected when the library is opened."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Naming convention").font(.callout.weight(.medium))
            VStack(alignment: .leading, spacing: 6) {
                row("auto", "Automatic", "Swiftium reads this library's column names and picks the convention. " + detectedText, nil)
                row("none", "None", "Column names and values are free. Supplier text is written as it is; columns match by name only.", NamingConvention.none)
                row("swiftium", "Swiftium", "The header carries the unit, the value carries only a number and an SI prefix letter. Supplier values are parsed and written this way.", .swiftium)
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("library-settings-naming-convention")
            Text("How Swiftium reads a column").font(.callout.weight(.medium)).padding(.top, 4)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow { Text("Kind").bold(); Text("Header").bold(); Text("Example").bold() }
                ForEach(Self.kinds, id: \.0) { kind in GridRow(alignment: .firstTextBaseline) { Text(kind.0); Text(kind.1).font(.caption.monospaced()); Text(kind.2).font(.caption.monospaced()) } }
            }
            .font(.caption).foregroundStyle(.secondary)
            Text("Prefix letters: " + Self.prefixes.map(\.0).joined(separator: " ")).font(.caption).foregroundStyle(.secondary)
            Text(Self.prefixes.map { "\($0.0) \($0.1)" }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Picker("Micro", selection: Binding(get: { setting.micro ?? .micro }, set: { value in change { $0.micro = value } })) {
                    ForEach(QuantityStyle.Micro.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.accessibilityIdentifier("library-settings-naming-micro")
                Picker("Kilo", selection: Binding(get: { setting.kilo ?? .upper }, set: { value in change { $0.kilo = value } })) {
                    ForEach(QuantityStyle.Kilo.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.accessibilityIdentifier("library-settings-naming-kilo")
            }.pickerStyle(.menu).fixedSize()
            Text("Ohm values end in R when they have no prefix: `38.3R`, `383R`.").font(.caption).foregroundStyle(.secondary)
            if let detection {
                Text("This library").font(.callout.weight(.medium)).padding(.top, 4)
                Text("\(detection.basis) columns: \(detection.quantity) quantity, bound or dual · \(detection.free) free data · \(detection.fixed) fixed · \(detection.other) other.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !detection.otherNames.isEmpty {
                    DisclosureGroup("Columns read as other") {
                        Text(detection.otherNames.joined(separator: ", ")).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.caption).accessibilityIdentifier("library-settings-naming-other")
                }
            }
            Text("Switching the convention never changes data.").font(.caption).foregroundStyle(.secondary)
            Button("Convert to Swiftium convention...") { converting = true }.accessibilityIdentifier("library-settings-naming-convert")
            Text("Renames the columns that carry a unit, rewrites their values and updates the DbLib field mappings, after a review.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .sheet(isPresented: $converting) { NamingConversionSheet(model: model, source: source) }
        .task(id: model.supplierFieldsVersion) { setting = await model.naming(for: source); loaded = true }
    }
    private func row(_ id: String, _ title: String, _ caption: String, _ value: NamingConvention?) -> some View {
        let selected = loaded && setting.convention == value
        return Button { change { $0.convention = value } } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout)
                    Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier("library-settings-naming-convention-\(id)")
    }
    private func change(_ edit: (inout NamingSetting) -> Void) {
        var next = setting; edit(&next)
        guard next != setting else { return }
        setting = next
        Task {
            do { error = nil; try await model.setNaming(next, for: source) }
            catch { self.error = "The naming setting could not be saved: \(error)"; setting = await model.naming(for: source) }
        }
    }
}
