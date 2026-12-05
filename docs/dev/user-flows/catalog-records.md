# Work with catalog records and suppliers

**Goal:** browse a component catalog (a Local SQLite catalog or a live DbLib), add or edit records, fill them from
supplier data, and check each record's symbol against its footprint.

**Permission:** an editable catalog (Local SQLite with write access to its folder, or a live DbLib with a SQL Server
login); supplier keys in Settings > Suppliers for supplier data. An IntLib tab is read-only.

User help: [libraries and catalogs](../../user/libraries-and-catalogs.md).

```mermaid
sequenceDiagram
    actor User
    participant Page as Component page
    participant Suppliers as DigiKey / Mouser
    participant Model as On-device model
    participant Catalog as CatalogSession
    User->>Page: open a record (Edit) or Add Component
    User->>Page: Enhance
    Page->>Suppliers: search by part number or keyword
    Suppliers-->>Page: supplier values
    Page->>Model: suggest a field mapping
    Model-->>Page: proposals (or none)
    User->>Page: tick proposals, Apply
    Page->>Catalog: one edit, committed at once
```

A catalog has no Save: every record edit commits to the database at once and is undone through the catalog's own
history. The component page shows supplier values as proposals; nothing is written until the user ticks them and
presses Apply. The mapping suggester first applies Swiftium's name rules, then asks the on-device model; when the model
does not run, the rules alone decide.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Open the catalog | Navigator row or File > Open on a DbLib, SQLite or IntLib | `DocumentStore.catalog(at:for:)`, `CatalogSession.open` | Nothing | manual |
| Load the tables | Automatic, with a progress strip | `CachedCatalogBackend` (whole-table snapshots) | Nothing | deterministic (live DbLib: external API) |
| Search, sort and page records | Records page | `CatalogSession` page and search | Nothing | manual |
| Resolve each record's symbol and footprint | Automatic per page | `CatalogReferenceResolver` | Nothing; broken links show a red cross | deterministic |
| Add a record | `catalog.add` (Cmd-N) opens the Add Component sheet | `AddComponentSheet`, `SupplierLookup` | A new row once created | manual |
| Import from a supplier | `catalog.importSupplier` (Add Component on "From a supplier") | `SupplierLookup`, `DigiKeyClient`, `MouserClient` | Nothing until Apply | external API |
| Open the component page | `catalog.edit` (Cmd-Return) | `ComponentPage` (app), `ComponentDetail` (`SwiftiumEditorLibrary`) | Nothing | manual |
| Enhance: ask suppliers, then map fields | Component page bottom bar, Enhance | `ComponentDetail.enhance()` | Nothing | external API |
| Suggest the mapping | Automatic after Enhance | Name rules, then `SupplierModelSuggestions` | Nothing; proposals marked "(on-device model)" | deterministic, AI |
| Apply the ticked proposals | Bottom bar, Apply | `CatalogSession.apply` | One catalog transaction (Local SQLite file or SQL Server rows) | manual |
| Check symbol pins against footprint pads | Automatic on the component page rail | Combination check | Nothing; ok, review or error with a pad matrix | deterministic |
| Sync several records with suppliers | `catalog.syncSuppliers`, the batch page | `ComponentBatch` | One Apply for the ticked cells | external API |
| Undo or redo | Edit > Undo / Redo | Catalog session history | The reverse edit, committed at once | manual |

Mouser requests are paced process-wide (each starts at least 2 s after the previous one completed); a provider that fails leaves the other provider's
results in place. At most 60 rows and 40 characters per value go to the model, and its answer can vary between runs;
it never changes a tick on its own.

The on-device model is Apple's `FoundationModels` framework (`Swiftium/Catalog/SupplierModelSuggestions.swift`, the one app
file that imports it, weak-linked). It runs only on macOS 26 or iPadOS 26 with Apple Intelligence available, and only
while Settings > Suppliers > On-device model is on (the default); otherwise the name rules alone decide and the pages say
"rules only". The same toggle and gate cover the value check on the batch page.

Read more: [catalog](../../ai-reference/features/catalog.md), [catalog records](../../ai-reference/features/catalog-records.md),
[suppliers and the component page](../../ai-reference/features/library-suppliers.md),
[catalogs topic](../topics/catalogs.md).
