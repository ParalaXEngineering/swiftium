public enum OutputStructurePage: Hashable, Identifiable {
    case group, output(Int?), medium(Int?)
    public var id: Self { self }
}
