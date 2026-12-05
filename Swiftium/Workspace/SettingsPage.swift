/// The Settings pages: tabs of the Mac Settings window, rows of the iPad settings sheet.
enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
    case libraries, display, editor, projects, suppliers
    /// The Mac Settings window's shown tab.
    static let key = "settingsPage"
    var id: Self { self }
    var title: String { switch self { case .libraries: "Libraries"; case .display: "Display"; case .editor: "Editor"; case .projects: "Projects"; case .suppliers: "Suppliers" } }
    var icon: String { switch self { case .libraries: "books.vertical"; case .display: "paintpalette"; case .editor: "pencil.and.ruler"; case .projects: "folder"; case .suppliers: "shippingbox" } }
}
