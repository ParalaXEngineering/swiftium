import Foundation
import SwiftiumFileIO

/// DF-928: earlier versions kept offline snapshots in `Application Support/Swiftium/Catalogs`; the offline cache is gone, so the
/// app removes them once at launch (owner decision 2026-11-18).
public enum OldCatalogSnapshots {
    static let doneKey = "oldCatalogSnapshotsRemoved"
    /// Deletes `*.sqlite` and their `-wal`/`-shm`/`-journal` files directly in `folder` (symlinks are never followed: they are
    /// removed as links only if they match, never their targets), then the folder if empty. Runs once per `defaults`.
    /// Returns the removed file names (the app logs them).
    @discardableResult
    public static func removeOnce(in folder: URL = SupportFolder.url.appending(path: "Catalogs", directoryHint: .isDirectory),
                                  defaults: UserDefaults = .standard) -> [String] {
        guard !defaults.bool(forKey: doneKey) else { return [] }
        defaults.set(true, forKey: doneKey)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var removed: [String] = []
        for name in names.sorted() where ["sqlite", "sqlite-wal", "sqlite-shm", "sqlite-journal"].contains(URL(filePath: name).pathExtension) {
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            // removeItem on a symlink removes the link, not its target; a directory with a matching name is left alone.
            var isDirectory: ObjCBool = false
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                    || (fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue) else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed.append(name) }
        }
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
        return removed
    }
}
