# First-time setup

**Goal:** make the user's component sources available to Place Part, the catalog tabs and the ECO footprint lookup,
and store the supplier keys used by the component pages.

**Permission:** read access to each library file or folder (picked, so the grant is held); write access to a Local
SQLite catalog's folder to edit it; a SQL Server login in the DbLib for a live catalog; a DigiKey and/or Mouser API
account for supplier data.

User help: [getting started](../../user/getting-started.md), [libraries and catalogs](../../user/libraries-and-catalogs.md).

```mermaid
flowchart TD
    Settings[Settings > Libraries] --> Register[Register a source]
    Register --> Kind{Source kind}
    Kind -->|SchLib, PcbLib, IntLib| Ready[Enabled source]
    Kind -->|DbLib| Bind{Local SQLite bound?}
    Bind -->|yes| Local[Pooled editable Local SQLite catalog]
    Bind -->|no| Live[Live SQL Server session]
    Local --> Ready
    Live --> Ready
    Ready --> PlacePart[Place Part and catalog tabs]
    Keys[Settings > Suppliers] --> Keychain[Keychain]
```

A source is registered once in the Libraries settings and is only used while enabled. A DbLib becomes either a bound
Local SQLite catalog (the binding is Swiftium's own setting; the DbLib file is unchanged) or a live SQL Server session
read from the DbLib's connection string. Supplier keys are a separate step that only the component pages use. Opening a
DbLib with File > Open never registers, enables or connects it.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Open the Libraries settings | Settings > Libraries (Mac Settings window; iPad settings sheet) | `LibrarySettingsModel` (`SwiftiumEditorLibrary`) | Nothing | manual |
| Add a source (DbLib, SchLib, PcbLib, IntLib or a SQLite file) and pick it | Libraries page, file picker | `LibraryRegistry` (Session), `SecurityScopes` | `libraries.json` entry with a stable ID (`~/Library/Application Support/Swiftium/libraries.json`); a private access bookmark | manual |
| Enable or disable the source | Libraries page | `LibraryRegistry.setEnabled` | `libraries.json` | manual |
| For a DbLib: Configure the Local SQLite, Library Root and Catalog Folder | Configure on the source | `LibraryRegistry.setLocation`, `DatabaseLibrary.validate` | `libraries.json` (the DbLib is unchanged) | manual |
| Validate a manual SQLite binding against the DbLib mapping | Automatic on bind | `DatabaseLibrary.validate(_:session:)` | Nothing | deterministic |
| For a live DbLib: set encryption policy or a certificate pin | Libraries page | `setConnectionOptions` | `libraries.json` options (never the password) | manual |
| Connect and count tables | Automatic when something asks for the session: opening the DbLib tab (needs a registered, enabled live source, else the tab shows the DbLib editor Home) or loading Place Part's enabled sources; Test Connection only probes | `DatabaseLibrary.connect`, `SQLServerCatalogBackend` | Nothing; the status shows success or the failure reason | external API |
| Fix the server, database or login | DbLib tab, Home page, Connection card > Edit | `DbLibConnectionSheet`, `DbLibEdit.setConnection` | The DbLib's `ConnectionString` (one undo step, saved at once) | manual |
| Test the edited connection before saving | Edit Connection > Test | `DatabaseLibrary.probe(data:)` | Nothing | external API |
| Enter supplier keys | Settings > Suppliers: DigiKey client ID and secret, Mouser API key | `SupplierSettingsView`, credential store | Keychain items, service `engineering.paralax.swiftium.suppliers` | manual |
| Test a supplier key | Settings > Suppliers > Test | `SupplierClient` keyword search for `resistor` | Nothing; OK or the redacted error | external API |

There is no offline cache of a live catalog: an unreachable server is a failed status, and a live DbLib tab then opens
on its Home page only. Removing or disabling a source never deletes files.

Read more: [library settings and database sources](../../ai-reference/features/library-settings-and-db.md),
[suppliers](../../ai-reference/features/library-suppliers.md).
