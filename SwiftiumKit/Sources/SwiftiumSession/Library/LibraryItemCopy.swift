import AltiumFormats
import SwiftiumModel

/// An immutable library item clipboard snapshot, exposed through the session API.
public typealias LibraryItemCopy = AltiumFormats.LibraryItemCopy

extension LibraryItemCopy {
    public var libraryKind: EditableLibrary.Kind { kind }
}
