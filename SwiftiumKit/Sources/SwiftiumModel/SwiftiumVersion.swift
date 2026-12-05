/// The release version the CLI reports (`swiftium --version`). The app reads its bundle (MARKETING_VERSION and the
/// `SwiftiumGitHash` Info.plist key stamped at build time); both must equal `number` at a release.
public enum SwiftiumVersion {
    /// ponytail: set by hand at each release (the third number goes up), with `commit`; a release script can stamp both later.
    public static let number = "0.1.0"
    /// The short git hash of the release build, stamped with `number`; "dev" in between.
    public static let commit = "dev"
    public static var line: String { "swiftium \(number) (\(commit))" }
}
