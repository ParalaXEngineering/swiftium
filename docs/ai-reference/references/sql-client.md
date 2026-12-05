# Native SQL Server client

`SwiftiumKit/Sources/SwiftiumSQL` is an independent Swift 6 target for macOS 15
and iOS/iPadOS 18. It imports Foundation, Network and Security only. No installed
client, external package or Python runtime is needed. The DbLib and catalog layer owns DbLib credentials,
connection consent, catalog/session integration and GUI/CLI refresh operations.
The client introduces no document operation or automatic connection when opening a DbLib.
Offline SQLite sources and native file writers do not use it.
The live catalog reads and writes through `SQLServerCatalogBackend`
(`SwiftiumSession/Catalog`, see [Catalog backend](#catalog-backend)), which translates
`CatalogPredicate` and the row changes into these builders; `SwiftiumSQL` knows nothing of catalogs.

## API and read-only boundary

`SQLServerConnection.open(_:login:database:encryption:trust:timeout:)` opens one
serialized connection. `encrypted` reports actual full-session encryption, including
forced-encryption reconnects and login-only TLS returning false. Endpoints accept `host`, `host,port` and `host\instance`;
the last uses an SQL Browser UDP 1434 instance request. Default TCP port is 1433.
`query(_:)` returns columns, rows and INFO messages. `forEachRow(_:_:)` decodes
incrementally without retaining rows; its synchronous callback runs on a private
worker and must return promptly. A later server error can follow delivered rows;
callers must discard partial results on failure. `close()` is immediate. Cancelling
an open/query task closes its socket and throws cancellation. Errors close the
connection; callers explicitly open another one before retrying.

Requests accept only `SQLQuery`, whose initializer is internal: **only the typed
builders produce SQL; DbLib UserWhereText and any free SQL never run.** No public API
takes a SQL fragment (test `SQLQueryTests.publicSurface` lists the public static members).
Every identifier goes through `quoteIdentifier` (`[...]`, `]` doubled; empty, control or
over 128 UTF-16 units refused); every value through one internal `literal` (`NULL`,
digits, `1`/`0`, `N'...'` with `'` doubled, finite floats as `%.17g`; NUL refused).
Escaping works on Unicode scalars, never graphemes: `"]\u{301}"` is one Swift Character,
but the server sees the bare `]`. Refusals throw `SQLServerError.invalidQuery`.

- Predicates (`SQLPredicate`): `all`, `contains` (literal `CHARINDEX` under BIN2, or folded
  `LIKE` under CI_AI escaping `\ % _ [`; empty text means `IS NOT NULL`; over 4096 UTF-8 bytes
  refused; each cell as `CAST(... AS NVARCHAR(MAX))`, or `NVARCHAR(4000)` for a column in `short`:
  the backend lists text columns declared at most 4,000 characters and integers), `equals` (BIN2 text `CAST(... AS NVARCHAR(4000))`, `.null` as `IS NULL`; trailing
  spaces compare equal, an ANSI limit), `rowversion`, `numberRange` and `inSet` (EXISTS over a
  temporary value set), `and`, `or`. Tables are aliased `[r]`, columns are `[r].[c]`.
- Reads: `rows` (OFFSET/FETCH paging, limit 1-10,000, rowversion as BIGINT, `COUNT_BIG(*) OVER ()`
  total, `perGroup` first-k rows per BIN2 group key), `counts` and `groups` (one UNION ALL
  statement, first column the request ordinal), `distinct` (limit 1-1,000,000, the catalog backend asks at most 50,000; with `notIn` a value set; NULL and
  values over 450 characters left out, the value-set key limit), `columns(tables:)` (adds the
  IsIdentity and IsComputed flags; rowversion is `DATA_TYPE = 'timestamp'`). `SQLQuery.select` and
  `SQLQuery.count` remain for tests and the live-SQL check; the catalog backend does not use them.
- Writes: `write` builds one batch `SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN; ...; COMMIT`.
  Update and delete are `TOP (1)` with a mandatory prior image (`.all` refused), each followed by
  `IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' ...; RETURN END`. Every outcome returns one
  result set, one row `(status, change)`: `ok, -1` or `conflict, <change index>`, so a conflict is
  a result and the connection stays open. The two SET options stay on for the connection's later
  requests (harmless for single-statement reads). `addColumns` (`NVARCHAR(1-4000)` or `DATE`, NULL).
- Value sets: `createValueTable` makes `[#swiftium_<n>]` (per connection, tempdb; `value`
  NVARCHAR(450) BIN2 primary key with IGNORE_DUP_KEY, `number` FLOAT); `insertValues` takes
  1-20,000 rows of 0-450 UTF-16 units, one INSERT per 1,000 rows.
- Limits (server errors close the connection, the caller reopens): a folded search near the
  4096-byte cap can exceed SQL Server's 8,000-byte LIKE pattern limit; subnormal floats are outside
  SQL Server's float range; `distinct` can return a value holding U+0000 that `insertValues`
  refuses, so callers skip it; a table trigger that returns rows adds a second result set, which
  the client refuses after the batch has committed.
- Transactions: the decoder accepts the transaction ENVCHANGE tokens (8 begin, 9 commit, 10 rollback,
  17 ended) and ignores their descriptors. No descriptor is tracked because each write batch begins
  and ends its own transaction, so the request header's descriptor 0 stays valid.

OFFSET/FETCH needs SQL Server 2012 or later (TDS 7.4 implies it). The SQL text is proven by
golden tests and the fake `CatalogTDSServer` only, not on a real server.
The database principal's permissions remain the server-side boundary.

`SQLLogin` keeps its password in memory. Descriptions redact the whole login;
Codable writes only the user and decoding leaves an empty password to be supplied
again. No protocol data or credentials are logged. Server ERROR/INFO text redacts
the supplied password before it reaches callers. Errors distinguish login failure,
unavailable database and server number/text; no failed-login field is interpolated.

## Catalog backend

`SQLServerCatalogBackend.connect(_ dbLib:options:)` returns `(backend, catalog, status)`: it reads the
DbLib (credentials in memory only), logs in, runs `columns(tables:)` for the enabled tables and one
`counts` statement. No row is read and nothing is written to disk (no disk cache, no identity file; the
session reads each table whole once and answers every read in memory, [read cache](../features/catalog-backends.md#read-cache)); the
`ComponentCatalog` is rows-free (discovered tables plus the sanitized DbLib mapping, no `live_*`,
`captured_utc` or `source_sha256` keys). A varchar's code page comes from its collation name
(`_UTF8` 65001; `Latin1_General*` and `SQL_Latin1_General_CP1_*` 1252; else 0, which refuses text
edits as an unsupported code page); other types are UTF-8 display text. Errors are raw: the caller
maps them with `DatabaseConnectionError.safe`; `SQLServerCatalogError.permission` (server error 229)
and `.commitInterrupted(saved:)` are distinct.

- **Connection discipline.** One `SQLServerConnection`, one request at a time in arrival order
  (a `Mutex`-guarded FIFO). A read still queued when its task is cancelled throws `CancellationError`
  without being sent (callers cancel superseded type-ahead: latest wins). A request in flight runs to
  completion in an unstructured task (no TDS Attention; cancelling would close the socket). A read
  failing on `.closed`, `.transport` or `.timeout` logs in again once and runs again. A write is
  never dropped, cancelled or retried: after a drop during `commit` it reconnects, re-reads every
  change (one SELECT each: the prior image with its rowversion, or the after image by typed match)
  and throws `commitInterrupted(saved: true | false | nil)`; the verdicts must agree, and a change the
  rows cannot decide (a table without identity or rowversion whose before and after images both
  match, a deleted image with identical twins on a page read before, an insert whose key or image a
  handle already held) gives nil. When saved, the handles of the updated and deleted rows follow
  (an inserted row gets its handle at the next page read). `close()` waits for the queued requests.
  `statementCount` counts every statement sent, discovery included.
- **Identity.** Session handles (`Int64`, this backend only, at most one million): a row whose
  DbLib key is non-empty, unique on its page and unique in the table (one `groups` count of the
  page's keys per page, handed back as `CatalogRows.duplicateKeyCounts`) is located by the key, any
  other by its full image plus its occurrence on the page. A committed key edit moves the handle to
  the new key. The read-back after an insert beside an identical row takes the newest match
  (identity order puts the oldest first); a keyed row is matched only among rows with its key, so
  two updates leaving identical images never take each other's row.
- **Change probe.** `changeStamps(tables)` sends `SQLQuery.changeStamp(tables:)`, one statement for the asked enabled tables (on a user action only: Place Part open every table, the Records page its table):
  `SELECT <i>, COUNT_BIG(*), CAST(CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS BIGINT) FROM <table> AS [r]` joined by `UNION ALL`
  (`MAX(CAST(<rowversion> AS BIGINT))` instead of the checksum for a table that has a rowversion), and returns
  `[count, stamp]` per table, keyed by table (NULL stamp, an empty table: 0). SELECT only, no admin right; one scan per table.
  Blind to `text`/`ntext`/`image`/`xml` columns and to changes that cancel out in the XOR. Golden text:
  `SQLQueryTests.readBuilders`, hostile names: `hostileInputNeverAddsAStatement`.
- **Statements.** A page is one `rows` statement with `COUNT_BIG(*) OVER ()` (an empty page past the
  end adds one) plus, for a table whose DbLib key type is exact (integer types, bit, char/varchar/
  nchar/nvarchar, decimal/numeric), the `groups` count of its keys; a `.rows` request (handles)
  sends no count, and a non-exact key (float, date, GUID, money, ...) gives no counts (nil: the
  callers run their own `groups`). That count costs one extra statement on every keyed page that
  does not reuse it as well: `CatalogSession.rows(schema:table:where:)` (Add Component duplicate
  checks), `referenceRecords`, and a grouped Place Part query (5 statements become 6). Order is the request's column, then the DbLib key, then every sortable column
  (text, ntext, image and xml are refused for sort, group and distinct with the column name). Free
  text searches text-type and integer columns. Value sets are `[#swiftium_<n>]`, rebuilt from their
  recorded entries on first use after a reconnect.
- **Writes.** `commit` is one `write` batch. Prior image: every exactly comparable column (integer
  types, bit, char/varchar/nchar/nvarchar, decimal/numeric) as a BIN2 text key, every typed column
  (float, real, money, date, datetime, smalldatetime, datetime2, datetimeoffset, time,
  uniqueidentifier, text/ntext, and any text over 4,000 UTF-16 units) as `SQLPredicate.typed`
  (`[col] = CAST(N'...' AS <type>)`, text as `CAST([col] AS NVARCHAR(MAX))` under BIN2; decimal
  literals are `DECIMAL(38,19)`), plus the rowversion when the table has one; xml, binary and image
  columns stay out. Identity, computed and rowversion columns are never inserted or updated (a
  changed value there is ignored). A DATE column (the `Lifecycle Checked` column) takes `yyyy-mm-dd` text
  only, checked before the batch. A conflict row refuses with `CommandError.refused` and the
  connection stays open; a server conversion error refuses with the server's message. Inserted and
  updated rows are read back (one SELECT per table, by key else by every writable column, typed, so
  `1.5` finds the server's `1.50`) for their handles and server-side values. A non-empty `metadata`
  map refuses (no metadata table). `addColumn` is `addColumns` with one `NVARCHAR(1-4000)` column.

## Protocol subset

Implemented from Microsoft's public [MS-TDS specification](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/):

- TDS 7.4 PRELOGIN and LOGIN7, SQL authentication with UTF-16LE password nibble
  swap/XOR, requested 4096-byte packets, packet-size ENVCHANGE (512–32767),
  database/language/collation ENVCHANGE, and version-checked LOGINACK. Type-13
  mirroring notifications validate the Unicode partner name and empty old value;
  the connection stays on the current server.
- SQL batch transaction-descriptor ALL_HEADERS, UTF-16LE SQL, COLMETADATA,
  ROW/NBCROW, DONE/DONEPROC/DONEINPROC, ERROR/INFO. ORDER and RETURNSTATUS are
  consumed without changing results. The first ERROR is preserved while draining
  the remaining response through DONE. No negotiated MARS, recovery or extensions.
- tinyint/smallint/int/bigint and INTN, bit/BITN, decimal/numeric up to precision
  38 as exact text, real/float/FLOATN, char/varchar/nchar/nvarchar including MAX
  PLP chunks, text/ntext pointers, datetime/smalldatetime/DATETIMN, date,
  datetime2 scales 0–7 and uniqueidentifier. Dates/times are ISO text without an
  invented timezone. NBCROW and the native variable-type null representations
  are supported. Columns preserve name, type byte, nullable flag, maximum byte
  length (65535 means PLP), precision, scale and collation.
- Varchar uses the column's collation, never the local Mac locale. UTF-8,
  Windows 1250–1258 and legacy Western OEM 437/850 mappings use the LCID or
  supported SQL sort ID. Unknown code pages fail with column/LCID/sort ID.
  Unicode fields decode UTF-16LE independently of the varchar code page.

Packet payloads refill the decoder as needed, including split tokens and PLP
chunks. Each request has a network deadline (default 15 seconds, at most one
hour). Network callbacks run separately from the private serial protocol worker;
parsing and blocking reads/writes do not run on the main actor.
Responses are limited to 64 MiB of decoded wire payload, 4096 columns and one
million rows, including callback queries. These are protocol limits, not a claim
that the retained Swift result occupies only 64 MiB. Callers can page with TOP.

Unknown tokens, malformed lengths/encodings, unsupported metadata, multiple
result sets, routing, integrated/federated authentication, encrypted columns,
UDTs, XML, binary/image, money, time and datetimeoffset are refused. Known
unsupported metadata reports the column name and type; an unknown type layout
cannot safely locate its name and reports its column ordinal and type instead.
No automatic redirect or change to the source DbLib occurs; the client writes only through `SQLQuery.write`.

## Encryption and trust

Default `.required` sends ENCRYPT_ON and accepts only ENCRYPT_ON/ENCRYPT_REQ.
It never sends LOGIN7 after a downgrade response. `.allowUnencrypted` sends
ENCRYPT_NOT_SUP; when the server agrees, both login and queries are plaintext.
That is an explicit per-library policy choice for the DbLib layer, not a trust fallback.

Microsoft's [PRELOGIN negotiation table](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/60f56408-0188-4cd5-8b90-25c6f2423868)
allows forced-encryption servers to terminate ENCRYPT_NOT_SUP/ENCRYPT_REQ. In that
case the client reconnects once with ENCRYPT_ON before sending credentials.
An ENCRYPT_OFF response uses TLS for LOGIN7 only; the login response and batches
then use plaintext. An ENCRYPT_ON/ENCRYPT_REQ response keeps TLS for the session.

TDS 7.x TLS handshake records travel in PRELOGIN (0x12) packets; after handshake
completion TLS records run directly on the TCP stream, enclosing TDS packets.
A Network.framework `NWProtocolFramer` over TCP carries this with public API only:
it exchanges plaintext PRELOGIN, then prepends `NWProtocolTLS` above itself and marks
ready. While TLS handshakes, the framer wraps TLS output in 0x12 packets; once the
connection is ready it switches to raw records on its own serial context, so every
handshake record is framed and LOGIN7 is raw. Input accepts 0x12/0x04 packets and raw
records of content type 20-23 up to 2^14 + 2048 bytes; anything else fails the
connection. TLS 1.2-1.3; SNI carries the host for DNS names, never for IP literals
(RFC 6066). ENCRYPT_NOT_SUP lets the framer pass through, so plaintext reads keep
Network flow control. Plaintext buffered in the framer (PRELOGIN, ENCRYPT_OFF after
LOGIN7) is limited to 64 MiB. Racing address attempts each get a framer, started only once
its TCP connection is up (test `framerNeverStartsOnClosedPort`); the first started one serves
the connection. If that server stalls or fails PRELOGIN the connection fails, with no failover
to another address. No TDS 8.0 (strict) support.

`.system` uses SSL hostname validation and system trust. Certificate-network
fetching is disabled: servers must supply their intermediate chain. The caller
can instead explicitly supply `.certificateSHA256(...)`, a SHA-256 fingerprint
of the leaf DER certificate (hex, optional colons, case-insensitive). A pin
replaces chain/hostname validation. The DbLib layer stores approval with its canonical host,
port or instance, and database; relinking clears it and an endpoint change requires
fresh approval. The SQL target itself stores no approval and has no accept-all mode
or implicit trust-on-first-use.
Trust failures carry the presented fingerprint for a later owner consent UI.
Fingerprint hashing implements FIPS 180-4 locally, with known-answer checks.

The sandboxed Mac app requires the outgoing network entitlement
`com.apple.security.network.client` (`ENABLE_OUTGOING_NETWORK_CONNECTIONS = YES`
in Debug/Release). Package/CLI loopback tests do not qualify that app entitlement.

## Checks and qualification

`SwiftiumSQLTests` has hand-built PRELOGIN/LOGIN7/token/type fixtures, password
obfuscation/layout checks (including MS-TDS 4.2's empty-password example), packet
fragmentation, exact decimals/dates/GUIDs, PLP/nulls, malformed input refusals,
collation mappings, identifier escaping, redaction and certificate trust checks.
The DER/PKCS#12 localhost identity is synthetic test data, generated for these
fixtures; the PKCS#12 password is `fixture`. It is imported in memory only.

The NWListener fake server checks plaintext login/SELECT, streaming callbacks,
login/server errors, timeouts, cancellation, downgrade refusal, framed TLS,
pinned full-session TLS, login-only TLS, forced-encryption reconnect, system
trust failure and malformed TLS records. TLS 1.2 uses a SecureTransport test peer
(test code only); TLS 1.3 uses an independent Network.framework server framer that
fragments its handshake across packets, requires the client's whole handshake framed
and raw records afterwards, and reports SNI (sent for `localhost`, absent for
`127.0.0.1`). No live SQL Server was available: real TLS interoperability is unproven.

`SQLLiveTests.countFirstDbLibTable` runs only with `SWIFTIUM_LIVE_SQL` pointing to a DbLib; connection-string credentials stay in memory, `.allowUnencrypted`/system trust, output first-table name/count only. Real SQL Server, SQL Browser discovery, TLS interoperability and sandboxed Mac/iPad connection qualification remain open. Loopback/package checks do not qualify app entitlements; Altium file-writing acceptance is separate.

