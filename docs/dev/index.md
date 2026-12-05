# Swiftium developer manual

Swiftium is a native Swift electronics design app for macOS 15 and iPadOS/iOS 18 on Apple silicon (the iPad builds and tests exist; the release is macOS only) that reads and writes
Altium Designer files (schematics, libraries, boards, projects, output jobs, integrated libraries). The repository owns
the app (`Swiftium/`), the Swift package `SwiftiumKit/` (the core targets, the editor targets and the `swiftium`
command-line tool) and the repo tools (`tools/`). It owns no server and no database of its own: the documents are the
user's files, component catalogs are the user's Local SQLite files or SQL Server databases, and every write goes through
one checked save path. Licence MPL-2.0 with a Developer Certificate of Origin sign-off on every commit.

## Chapters

1. [Setup](setup.md)
2. [Architecture](architecture.md)
3. [User flows](user-flows/README.md)
4. [API](api.md)
5. [Topics](topics/README.md)
6. [Development](development.md)
7. [Help captures](help-captures.md)
