# Catalogs

A catalog is a database of component records: each row names a symbol and footprints in SchLib, PcbLib or IntLib files
plus parameters (manufacturer, part number, suppliers, documents). Swiftium opens two kinds: a Local SQLite catalog file
and a live DbLib on SQL Server. Both are `CatalogSession`s over one `CatalogBackend`; geometry always stays in the
library files, and a catalog query never resolves geometry.

## Backends and the read cache

```mermaid
flowchart TD
    Tab[Catalog tab, Place Part, ECO lookup, CLI] --> Session[CatalogSession]
    Session --> Cache[CachedCatalogBackend: whole-table snapshots]
    Cache --> SQLite[SQLiteCatalogBackend]
    Cache --> Server[SQLServerCatalogBackend]
    Server --> TDS[SwiftiumSQL client]
    TDS --> DB[(SQL Server)]
    SQLite --> File[(catalog.sqlite)]
```

Every reader goes through the cached backend: pages, record inspection, Place Part, reference resolution and the CLI.
It reads each table whole once into memory and answers searches, sorts, filters and groups from that snapshot; only a
table that changed is read again. A change is detected by a probe on user action (opening the Records page or picking a
table, opening Place Part, the app becoming active) or a Refresh, never by a timer, so another user's edit shows at the
next such action.

| Backend | Reads | Writes |
|---|---|---|
| `SQLiteCatalogBackend` | Opened read-write with its schema checked; only known tables and columns, every value a bound parameter | Each edit in one SQLite transaction; refused with a reason when the file or its folder is not writable |
| `SQLServerCatalogBackend` | Fixed catalog-schema and quoted SELECT statements, one connection, one request at a time | Typed batches with a prior-image check on every update and delete, so a conflicting edit refuses |

There is no offline cache of a live catalog: an unreachable server is a failed status. A live DbLib tab edits records
like a Local SQLite tab: each edit, undo and redo is one committed server transaction, and its mapping edits save to the
DbLib file.

## Edits commit at once

A catalog has no Save and no dirty state. `CatalogSession.apply` turns each edit into one transaction committed to the
database immediately, recorded in the catalog's own undo history; Undo and Redo commit the reverse edit the same way.
Local rows keep a never-reused integer key; a record's identity is the catalog, schema, table and row, never its part
number or position.

## Security of the SQL Server path

- Only typed builders produce SQL: no public API takes a SQL fragment, and a DbLib's custom WHERE text never runs.
- Every identifier is quoted and every value goes through one literal encoder.
- The login comes from the DbLib's connection string on each connect and stays in memory; Windows authentication is
  refused.
- Encryption is required unless the source allows an unencrypted connection; trusting a server certificate needs system
  trust or an explicit pin, never accept-all.

## The Place Part path

```mermaid
flowchart LR
    Sources[Enabled sources and project libraries] --> Load[Load the enabled sources]
    Load --> Query[Categories, filters, grouped pages]
    Query --> Prepare[Prepare: recheck the key is current and unique]
    Prepare --> Resolve[Resolve geometry under a grant]
    Resolve --> Place[Place on the sheet, one transaction]
```

Place Part loads the enabled sources (a Local SQLite with its exact DbLib binding, or a live DbLib), offers categories,
filters and grouped pages, then rechecks the chosen key before resolving the symbol and footprint from their library
files. The placement on the sheet is one transaction like any other edit.

Read more: [catalog](../../ai-reference/features/catalog.md), [catalog backends](../../ai-reference/features/catalog-backends.md),
[catalog records](../../ai-reference/features/catalog-records.md), [SQL client](../../ai-reference/references/sql-client.md).
