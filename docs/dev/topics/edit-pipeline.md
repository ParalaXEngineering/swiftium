# The edit pipeline

Every change to a document, from a canvas gesture, a Properties dialog, an ECO or a script, goes through the same
pipeline in `SwiftiumSession/Documents/` (`DocumentStore`, `DocumentSession`, `EditingSession`, `RecoveryStore`).
Knowing it explains most of the app's behaviour: why cancel is free, why undo is exact, why a slow scene never blocks
the next click.

## One document, one session

`DocumentStore` keeps one session per canonical file: the symlink-resolved path plus the grants actually held. Two
windows, two projects or a preview of the same file share its content and history; selection, camera, tools and open
drafts stay local to each window. One controller mutates a document at a time: the local user, or one headless client
holding a `ControlLease`. Viewing needs no authority.

## From gesture to version

```mermaid
sequenceDiagram
    actor User
    participant Editor as Editor (viewer, controller)
    participant Fork as Private fork
    participant Session as EditingSession
    participant Derived as Derived rebuild
    participant Recovery as RecoveryStore
    User->>Editor: start a gesture or open a draft
    Editor->>Fork: preview on a copy of the base version
    User->>Editor: accept (release, Done)
    Editor->>Session: one action, with its base version
    Session->>Session: prepare off the actor, recheck version and authority
    Session-->>Editor: new version and one undo entry, or a refusal
    Session->>Derived: generation-checked rebuild
    Session->>Recovery: debounced snapshot
```

A draft records the version it started from and previews on a private fork with its own IDs, so cancelling leaves no
trace. Accepting sends one shared action; the session prepares it off its actor, then rechecks the version, the
authority and cancellation at the moment of publication. Success publishes one immutable version and one undo entry; a
refusal keeps the draft so the user can fix it. The derived values (scenes, compile, rule check) rebuild with a
generation check while the old scene stays visible, and the recovery snapshot follows on a debounce.

## Invariants

- IDs are document-qualified and exact ticks or fractions are authoritative; source indices and native unique IDs
  are separate values, never used as identity.
- A preview never consumes a live ID, and cancelling changes no history.
- One accepted gesture (or one accepted property set) is one transaction, so one Undo reverts it.
- An edit prepared on an older version refuses as stale.
- Derived work for an obsolete input never installs; a newer input invalidates shared work.
- An edit the writer cannot save fails its capability check before it is published.

## The edit queue

Each sheet, library and board tab runs its edits, undo, redo and saves on one `EditQueue`
(`SwiftiumEditor/Canvas/EditQueue.swift`), first in, first out. Closing a tab drains the accepted edits before the
Save, Discard or Cancel decision; a closed queue refuses new work. An Undo sent while an edit is still running waits for
it instead of being dropped.

## History and recovery

History keeps 100 entries per document with no byte cap. Undo back to the saved state makes the document clean again,
because saved-content equality is checked, not just a counter. `RecoveryStore` captures sheets, libraries, projects,
catalogs and OutJobs (with linked images) on a debounce; an edit during a capture reschedules it. A crash can therefore
lose the edits after the last capture, and a draft not yet accepted is never captured.

## Headless control

A CLI script acquires a lease before its first mutation, logs each command with its JSON result (the last 1000 are
kept) and groups consecutive compatible steps into one undo transaction. Revoking a lease stops both the next command
and a publication already suspended. App-attached external control is not available.

## Limits

There is no transaction across documents or across a whole project (annotation commits one transaction per sheet), no
cross-process lease, no disk watcher and no power-loss guarantee.

Read more: [session and control](../../ai-reference/features/session-and-control.md),
[architecture: edit transaction](../../ai-reference/architecture.md#edit-transaction-and-authority).
