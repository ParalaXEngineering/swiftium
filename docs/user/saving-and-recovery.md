# Saving and recovery

## Save

Swiftium stages the saved bytes, checks them independently, reopens them, and only then publishes them. If a check fails, nothing is written.

- A change Swiftium cannot write safely is refused with a reason before it happens, so it never silently drops data.
- Data Swiftium does not understand is kept as stored.
- Saving on exFAT, FAT32 or SMB volumes without exclusive renames is refused. Save on a local APFS volume and copy the result.
- Two processes editing the same project can overwrite each other. A multi-file project edit applies sheet by sheet. Use one app at a time.
- A schematic selection with a linked (non-embedded) image cannot be pasted into another Swiftium process.

## Undo

Each gesture or accepted property edit is one undo step. Undo keeps 100 steps per document. Catalog edits have their own history and no Save.

## Recovery

After an interruption, Swiftium offers a recovery from a private snapshot taken shortly after edits. It is not a journal: the last edit, or a value still being typed, can be missing.
