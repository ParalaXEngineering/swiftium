# Save, recover after a crash, resolve an interrupted save

**Goal:** save documents safely, get unsaved work back after the app is killed, and decide what to do when a save is
interrupted halfway.

**Permission:** write access to the document's folder. On the iPad a single-file grant may only allow an in-place
save, which uses a private backup.

User help: [saving and recovery](../../user/saving-and-recovery.md).

```mermaid
stateDiagram-v2
    [*] --> Clean
    Clean --> Edited: accepted edit
    Edited --> Snapshot: debounced recovery capture
    Snapshot --> Edited: next edit
    Edited --> Saving: File > Save
    Snapshot --> Saving: File > Save
    Saving --> Clean: staged, verified, published
    Saving --> Edited: refused, history kept
    Saving --> Interrupted: crash during an in-place save
    Snapshot --> Recover: app killed
    Recover --> Edited: Recover
    Recover --> Clean: Discard
    Interrupted --> Clean: Restore Backup or Keep File
```

A document is clean, edited, or edited with a recovery snapshot on disk. Save stages the new bytes, verifies them and
publishes them; a refusal leaves the file and the history as they were. A crash leaves the last snapshot for the next
launch to offer. A crash during an in-place save leaves a journal; until the user decides, every open of that file
refuses with an Interrupted Save prompt.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Capture recovery | Automatic, debounced after each edit | `RecoveryStore` | Private snapshot of sheets, libraries, projects, catalogs, OutJobs, with linked images | automatic |
| Save | File > Save, or Save in the close prompt | `EditingSession` save, Formats preserving writer | Nothing until verified | manual |
| Check conflicts and access | Automatic | Destination and disk-conflict checks, `saveNeedingAccess` | Nothing; an unwritable folder opens the folder picker once | deterministic |
| Write and verify | Automatic | Preserving writer, reopen verification | Staged bytes | deterministic |
| Publish | Automatic | `SafeWrite` (atomic replace, or backup plus in-place overwrite with a journal) | The document | deterministic |
| Close with unsaved edits | Close tab, Close Project, Quit | Close coordinators; queued edits drain first | Save, Discard or Cancel per document | manual |
| Recover after a crash | First window after launch | `RecoveryView`, Recover or Discard | The snapshot's edits restored, or the snapshot discarded | manual |
| Resolve an interrupted save | Interrupted Save sheet: Restore Backup, Keep File or Cancel | `InterruptedSave.resolve`, `InterruptedSavePrompt` | The restored file, or nothing; refused opens run again | manual |

Recovery is debounced, so a crash can lose the edits after the last capture, and drafts not yet committed to the
session are never captured. There is no disk watcher and no power-loss guarantee. A volume without atomic exclusive or
swap renames (exFAT, FAT32, some SMB shares) refuses the save with the system error. From the CLI, the same decision is
`swiftium recover-save <file> --restore-backup|--keep-file`.

Read more: [session and control](../../ai-reference/features/session-and-control.md),
[save publication](../../ai-reference/features/file-io-and-formats.md#save-publication),
[file preservation topic](../topics/file-preservation.md).
