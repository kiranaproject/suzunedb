# SuzuDB architecture

This is a working design for SuzuDB, an embeddable database library written
in Blaise Pascal and built with PasBuild. It is deliberately incremental:
each milestone is fully tested before the next depends on it.

## Goals

- Embed in-process with no runtime `.so` / `.dylib` / `.dll` dependency.
- Persistent, database file (like SQLite) with a write-ahead log.
- Many concurrent connections: an in-process environment per database
  path with many connection handles, many readers in parallel on stable
  snapshots, and one writer that does not block readers.
- A document-oriented query layer on top of a reliable storage engine.
- Deterministic ARC lifecycle; no hidden global state that cannot be
  released.

## Layers

    +----------------------------------------+  filters, sort/projection/limit,
    |  Document layer (done, milestone 4/5)  |  aggregation, collections,
    |                                        |  CRUD, indexes
    +----------------------------------------+
    |  SQL facade (future extension)         |  parser / planner / executor
    +----------------------------------------+
    |  Catalog, tables, records (done, m.3)  |  row storage
    |  B+tree + overflow pages               |
    +----------------------------------------+
    |  Database + WAL (done, milestone 2/5)  |  environments, connections,
    |                                        |  snapshots, transactions,
    |                                        |  free list, checkpointing
    +----------------------------------------+
    |  Page format + raw pager (milestone 1) |  pages, checksums, main file
    +----------------------------------------+
    |  TFileChannel (positioned I/O)         |  Blaise RTL
    +----------------------------------------+

### Page format and raw pager (done)

`Suzune.Types` and `Suzune.Page` define the on-disk layout. Each page is
4096 bytes with a 16-byte header: magic `"SUZU"`, kind, page number, and a
CRC-32C checksum. Page 0 is the meta page: file magic `"SUZUNEDB"`, format
version 2, page size, page count, free-list head/count, change counter,
and a random database id that ties a WAL file to its database.

`Suzune.Pager` is the raw main-database file layer. It reads and writes
whole page images through `TFileChannel` positioned I/O, validates a page's
header and checksum on read, and resizes the file. It does not interpret
page contents; the meta page, free list and WAL live above it. It also
exposes the whole-file advisory lock (`TryLock`/`Unlock`) used by the
environment layer; a read-only pager can take a shared lock and a writable
pager an exclusive one.

Page 1 is the catalog page. Its payload holds two UInt32 root page numbers:
the schema catalog B+tree root at offset 0 and the secondary index catalog
B+tree root at offset 4 (each 0 while empty).

### WAL and transactions (done)

`Suzune.Wal` is an append-only WAL file (`<database>-wal`):

- 48-byte header: magic `"SUZWAL01"`, version, page size, salt 1/2,
  database id, and header CRC-32C.
- Frames: 32-byte header plus one 4096-byte page image. The frame header
  holds the page number, flags, database page count after commit, both
  salts, and two chained CRC-32C values (header and page image). Bit 0 of
  the flags marks a commit frame.
- A transaction writes its dirty page frames and then a commit frame. The
  commit frame records the database page count. Recovery reads frames in
  order and discards everything after the last valid commit frame, so a
  torn append never exposes half a transaction. Frames are encoded into a
  bounded write buffer (64 frames, about 258 KiB); full chunks are written
  with one positioned write, and the commit frame plus any remaining frames
  are written together before the single commit fsync. A rollback truncates
  the WAL back to the last committed byte count only when a chunk actually
  reached the file.
- Recovery validates salts, both checksums and every page image; trailing
  frames after the last commit are truncated when the WAL is opened
  writable. A read-only open does not truncate (the WAL is opened read-only),
  and a missing WAL is treated as an empty frame history. Each committed
  snapshot is identified by a WAL frame count. An in-memory index maps page
  number to the frame history for that page, so a reader can find the latest
  version at or before its snapshot in O(log frames-per-page).

`Suzune.Database` adds the transactional layer:

- Any number of concurrent `TSuzuneTransaction` readers, each pinned to its
  begin-time snapshot. `ReadPage` checks the transaction's write set, then
  the WAL at its snapshot, then the main database.
- One writer at a time per environment. A writer buffers dirty page
  images and commits them all through one WAL commit. Readers never see
  uncommitted data and are not blocked by the writer. A writer sees its own
  writes during the transaction.
- Page allocation and freeing are transactional. The free list is a chain
  of `pkFree` pages and the meta page tracks its head/count. A page freed
  in a transaction is not reusable until that transaction commits, and an
  allocation in a rolled-back transaction leaves nothing behind.
- `Rollback` discards the write set; `Commit` publishes the WAL frames and
  advances the committed snapshot.

`TSuzuneDatabase.Checkpoint` copies the latest committed WAL page images
into the main database, writes data pages before the meta page, syncs the
main file, and then resets the WAL to a new generation with fresh salts.
It returns `False` without waiting when any transaction is active,
including a write transaction on the calling thread. `AutoCheckpointBytes`
triggers the same operation after a commit when the threshold is reached
and no transaction is active; `StartBackgroundCheckpoint` runs a periodic
checkpointer thread; `WalSizeLimitBytes` forces a checkpoint before a new
write when the limit is reached (or raises `ESuzuneBusyError` when active
readers prevent it).

### Milestone 3 — Records and tables (done)

`Suzune.BTree` is a transactional B+tree built over pkData pages:

- Slotted page layout: a 12-byte node header, a UInt16 cell-pointer array,
  and variable-length cells growing down from the end of the payload.
- Leaf cells hold a key and a value; internal cells hold a key and a child
  page, plus a rightmost child. Keys are byte strings compared
  lexicographically as unsigned bytes.
- Insert splits leaves and internal nodes when needed, choosing split points
  that keep both halves within a page. A root split creates a new root and
  the tree reports its new root page.
- Keys are limited to 1024 bytes. Values up to 1024 bytes are inline;
  larger values are stored in a chain of overflow pages (each page holds
  up to 4074 bytes) and the leaf cell carries the first overflow page and
  total length.
- `First`/`Next` provide ordered traversal across leaves. `SeekGE`/`SeekGT`
  position the cursor at the first key at or above a lower bound so range and
  prefix scans can start directly instead of from the tree's beginning.
- Delete removes the entry and frees its overflow chain. Underfull or empty
  nodes are not merged or reclaimed yet; they remain valid and lookup keeps
  working.

`Suzune.Record` encodes typed records (null, Int64, Float64, text, blob)
into byte strings and decodes them back.

Page 1 of every database is the catalog page. `Suzune.Catalog` stores the
schema catalog B+tree root at payload offset 0 and maps table names to
definitions (root page and column name/kind/primary-key metadata). A table
tree's root page is updated in the catalog whenever a root split changes it.

`Suzune.Table` exposes row tables with an implicit Int64 rowid (stored as a
sortable 8-byte big-endian key), `Insert`, `Get`, `Update`, `Delete`, and
`FirstRow`/`NextRow` scanning. The reserved empty key stores the next rowid.

### Milestone 4 — MongoDB-style document layer (done)

The query direction is document-oriented rather than SQL-first:

- `Suzune.Collection` stores JSON documents in a B+tree. Every document has
  an `_id` (string or integer). Missing `_id`s are assigned an increasing
  integer. The B+tree key is a type-prefixed `_id` encoding, so `_id` is
  unique and ordered. Documents are stored as compact JSON text.
- `Suzune.Filter` evaluates MongoDB-style JSON filters over documents:
  implicit field equality, `$eq`, `$ne`, `$gt`, `$gte`, `$lt`, `$lte`,
  `$in`, `$nin`, `$exists`, `$not`, `$size`, and the logical `$and`, `$or`,
  `$nor`. Dotted paths reach nested fields. Array fields match scalar
  conditions when any element matches.
  Numeric comparisons compare Int64 and Float64 by exact mathematical value,
  so mixed comparisons never round the integer to Float64. NaN never matches
  an equality or ordering predicate and sorts after other numbers.
- `TSuzuneCollection` provides `InsertOne`, `Find`, `FindOne`, `Count`,
  `UpdateOne`, `UpdateMany`, `DeleteOne`, and `DeleteMany`. Results are
  materialized in a `TSuzuneDocumentCursor` in `_id` order. Before reading,
  a cursor can be chained with `Sort` (`{field: 1|-1}`), `Project`
  (include/exclude), `Skip` and `Limit`.
- Updates use operators: `$set`, `$unset`, `$inc`, and `$push`. Dotted paths
  create/traverse nested objects; changing `_id` is rejected.
- Collections are stored in the same page-1 catalog as tables using a
  schema-kind tag. A collection root split is written back to the catalog.
- `Suzune.Index` encodes scalar values as sortable, type-tagged keys and
  posting lists as arrays of document-key strings. Field contributions are
  complete: missing fields map to null, array fields are multikey (one key
  per scalar element, with nested arrays flattened recursively to match range
  comparison semantics), and objects or empty arrays map to a fixed-size
  tagged hash. A composite key is the concatenation of its fields' encoded
  values; each encoding is prefix-free, so leading equality prefixes and
  final-field ranges can be scanned directly.
- Numeric keys have a per-index encoding version. The current exact encoding
  (version 1) writes tag `0x02`, an 8-byte sortable Float64, and an 8-byte
  bucket-relative sortable Int64 tiebreak: integral floats share keys with the
  equal integer, distinct integers beyond 2^53 that round to the same
  Float64 get distinct correctly-ordered keys, and non-integral floats cannot
  collide with integers. The legacy encoding (version 0) writes tag `0x02`
  and the 8-byte sortable Float64 only; it is kept so index trees built by
  older versions remain readable and maintainable. New indexes use the exact
  encoding.
- Secondary indexes are defined in a second catalog B+tree at page-1 offset 4.
  Each definition stores the index name, collection, field count, unique
  flag, root page, field list, sparse flag, encoding version, partial filter,
  shadow rebuild root page, rebuild scan position, rebuild session id and
  per-attempt rebuild token (12 + N values). Decoding still accepts the older
  4-value, 5 + N, 6 + N, 7 + N, 8 + N and 11 + N forms, treating missing
  flags as non-sparse, missing encoding versions as the legacy encoding,
  missing filters/rebuild state as a full index with no rebuild in progress,
  and a missing token as zero. `CreateIndex`,
  `CreateUniqueIndex` and `CreateCompositeIndex` create full single-field,
  unique or multi-field indexes (options `[ioUnique]`, `[ioSparse]`) with the
  current exact encoding; `CreatePartialIndex`, `CreatePartialUniqueIndex`,
  `CreateCompositePartialIndex` and `CreateCompositePartialUniqueIndex`
  create filter-based partial indexes. `DropIndex` removes a definition and
  frees its B+tree and overflow pages.
- Indexes are populated from existing documents at creation and maintained
  transactionally on insert, update and delete. Unique constraints are checked
  before writes; `UpdateMany` validates the whole batch so values can shift
  through each other. A sparse index omits documents missing any indexed
  field; explicit null values are indexed. Index root splits are written back
  to the index catalog, so indexes survive reopen and checkpoint. A partial
  index includes only documents matching its filter; for a partial unique
  index uniqueness applies only among included documents, and updates that
  move a document into or out of the filter add or remove its entries.
- `RebuildIndex` rebuilds one index from the current documents with the
  current encoding and updates its catalog definition; it returns `False`
  when the index is missing and raises on failure (such as a unique-key
  violation) without changing the old index. `RebuildIndexes` rebuilds every
  index and returns the count; all new trees are built before any catalog
  definition is replaced, so a build failure leaves every index unchanged.
  Both require a writable transaction. Rebuilds are transactional: readers on
  earlier snapshots keep using the old tree until commit, the old tree's
  pages are freed transactionally, and the catalog root and encoding version
  are updated. These synchronous methods hold the single-writer transaction
  for the whole rebuild. A catalog-write failure during definition
  replacement attempts to restore the previous definitions; if restoration
  fails the transaction must be rolled back.
- `Suzune.Rebuild` adds online and background rebuilds. A rebuild records a
  shadow tree and scan position in the index definition, then scans documents
  in batches, each batch in its own short write transaction. Writers maintain
  both the old tree and the shadow tree while the rebuild is active (including
  unique checks against both), so writes can proceed between batches. When
  the scan reaches the end the shadow root replaces the old root and the old
  tree is freed transactionally. `BeginOnlineIndexRebuild`,
  `AdvanceOnlineIndexRebuild` and `AbortOnlineIndexRebuild` drive this state
  machine (the `...Token` variants and optional expected-token arguments make
  attempt ownership explicit for overlapping drivers);
  `StartIndexRebuild` and `StartIndexRebuilds` run it on a
  `TSuzuneIndexRebuildJob` thread. A background job registers with the
  database (`Close` refuses while it is registered) and must be awaited
  before close; the wrapper functions must not be called while the caller
  holds a write transaction. If the process exits mid-rebuild, the next
  writable collection open recognizes the old session id, frees the orphaned
  shadow tree and clears the rebuild state. A synchronous `RebuildIndex` or
  `RebuildIndexes` supersedes active online state for the affected indexes.
  A job whose rebuild is externally aborted or superseded fails (non-empty
  `ErrorMessage`, `Completed = False`) rather than reporting false success.
  Each attempt carries a token so overlapping drivers cannot advance or abort
  one another; the job API accepts an optional inter-batch delay.
  Because collection objects cache index definitions, a collection object
  created before a rebuild will not see its shadow state; use the object that
  began the rebuild or a fresh collection object in a later transaction.
  Online rebuilds are in-process only and still take the writer lock for each
  batch; they are not a cross-process or lock-free background service.
- The query planner uses index plans for equality, `$eq`, `$in`,
  `$gt`/`$gte`/`$lt`/`$lte`, and `$exists:false` on an indexed leading field,
  at the top level or inside `$and`. For a composite index it uses a leading
  equality prefix, optionally followed by a range on the final field; sparse
  composite indexes are only used when every field is constrained. `$or`
  branches are unioned when every branch has a plan, and a top-level
  condition can be intersected with an `$or` union. Prefix and range scans
  seek to their lower bound. The full filter is always applied to candidates;
  remaining conditions fall back to a collection scan. A partial index is
  only used when the query structurally implies its filter (`FilterImplies`):
  currently this recognizes top-level/`$and` equality conditions of the
  filter matched by equal or stronger equality/`$in` conditions in the query,
  and conservatively falls back to a scan for other filter shapes. The full
  filter is still verified against candidates. `LastIndexUsed` reports the
  sorted, comma-separated names of indexes used by the query.

### Milestone 5 — Document query polish (done)

- `Suzune.Filter` adds `$regex` (string pattern plus optional `$options`
  with i/m/s), `$elemMatch`, `$all` (including `{ "$elemMatch": ... }`
  entries), and `$type` (names, BSON-style codes, or arrays of either).
  `$elemMatch` treats an operand made only of field operators as a
  comparison against each element and an operand with field names or logical
  operators as a filter against object elements. `$all: []` matches nothing.
  `$type` does not match missing fields and also checks top-level array
  elements. `$regex` matches string fields and strings inside arrays. These
  operators are evaluated without index acceleration.
- `Project`/`ApplyProjection` walks arrays reached by dotted paths. In
  include mode, object elements are projected (kept as empty objects when
  nothing matches), scalar elements are dropped, and empty arrays stay as
  empty arrays. In exclude mode, paths are removed from each object element
  and scalar elements are left untouched. Multiple paths through the same
  array merge per element, and `_id` handling is unchanged. Projected fields
  are emitted in projection order with `_id` first.
- `TSuzuneCollection.Aggregate` runs an in-memory pipeline over the
  collection: `$match`, `$project`, `$addFields`/`$set`, `$unset`, `$sort`,
  `$skip`, `$limit`, `$unwind`, `$group`, and `$count`. A leading `$match`
  goes through the normal index planner; later stages filter in memory.
  `$project` supports include/exclude flags (1/true/non-zero numbers,
  0/false), nested projection specifications, computed fields, default
  `_id` inclusion and `_id` suppression. `$group` requires `_id`, supports
  `$sum`, `$avg`, `$min`, `$max`, `$first`, `$last`, `$push`, `$addToSet`,
  and `$count` accumulators, and returns groups sorted by `_id`. `$unwind`
  supports `preserveNullAndEmptyArrays` and `includeArrayIndex`. The
  expression subset covers field paths, `$$ROOT`/`$$CURRENT`, `$$REMOVE`,
  literals, `$literal`, `$ifNull`, `$cond`, comparisons, boolean logic,
  `$add`/`$subtract`/`$multiply`/`$divide`, `$concat`, `$size`, and
  `$arrayElemAt`.
  Numeric group keys use the exact numeric index key, so grouping equality
  matches filter equality: int 2 and float 2.0 group together, while int
  9007199254740993 and float 9007199254740992.0 do not.
- Aggregation limitations: no `$lookup`, `$facet`, `$bucket`, `$map`,
  `$filter`, `$reduce`, `$out`/`$merge`, or date/string operators beyond
  `$concat`; pipelines do not spill to disk; `$unwind` paths and computed
  output paths only traverse objects; filters do not implicitly walk arrays
  in dotted paths (use `$elemMatch` or bracket indices); and `$regex`
  compiles its pattern for each document evaluation.

### Milestone 5 — Partial indexes and online rebuilds (done)

- Filter-based partial indexes: `CreatePartialIndex`,
  `CreatePartialUniqueIndex`, `CreateCompositePartialIndex` and
  `CreateCompositePartialUniqueIndex` build indexes over only the documents
  matching a filter JSON. Uniqueness, updates that move a document into or
  out of the filter, rebuilds and persistence all respect the filter. The
  catalog stores the filter in the index definition. Filters are validated
  (`ValidateFilter`) when the index is created, so a malformed filter is
  rejected even on an empty collection.
- Partial-index planning: `Suzune.Filter.FilterImplies` performs a
  conservative structural implication check, and `BuildIndexPlan` uses a
  partial index only when the query implies its filter. Queries that do not
  imply the filter fall back to a scan and still return all matching
  documents.
- Online/background rebuilds: `Suzune.Rebuild` scans documents in batches
  through short write transactions while writers dual-maintain the old and
  shadow trees, then atomically swaps the rebuilt tree in. The job API runs
  this on a background thread, supports cancellation, guards database close,
  and cleans up orphaned shadow state on the next writable open.

### Milestone 5 — Shared environments, checkpointing and prepared statements (done)

- Shared in-process environment: `TSuzuneDatabase.Create` and
  `CreateWithOptions` are static factories that return the same environment
  for the same canonical database path. The environment registry is guarded
  by a critical section and holds the shared pager, WAL, writer lock, state
  lock and snapshot timeline. The registry is cleared (and environments
  closed) at unit finalization.
- Connection handles: `TSuzuneDatabase.OpenConnection` (and
  `TSuzuneConnection.Create`) creates a handle with its own
  `TSuzuneConnectionOptions` (`ReadOnly`, `BusyTimeoutMs`). A connection can
  be read-only even when the environment is writable; a read-only
  environment requires read-only connections. Transactions belong to the
  handle that started them, closing a handle refuses while its transactions
  are active, and the environment refuses to close while connections,
  transactions or registered background jobs remain. The legacy
  `TSuzuneDatabase.BeginRead`/`BeginWrite` entry points remain as a default
  connection so existing code keeps working.
- Busy timeout: file-lock acquisition at open and writer-lock acquisition
  wait up to `BusyTimeoutMs` (default 5000 ms; negative waits forever, zero
  fails immediately), then raise `ESuzuneBusyError`. Finite waits poll the
  lock with a short wait; a negative timeout blocks until the lock is
  available. Deadlines use a monotonic clock.
- Cross-process coordination: a writable environment takes an exclusive
  whole-file advisory lock (`TFileChannel.TryLock`: `flock` on POSIX,
  `LockFileEx` on Windows) on the main database file for its lifetime; a
  read-only environment takes a shared lock. Incompatible opens retry until the busy
  timeout and then raise `ESuzuneBusyError`. This is a conservative model:
  one writable process or several read-only processes, not simultaneous
  cross-process readers and a writer.
- Checkpointing: commit-triggered auto checkpointing
  (`AutoCheckpointBytes`), periodic background checkpointing
  (`StartBackgroundCheckpoint`/`StopBackgroundCheckpoint` or
  `CheckpointIntervalMs`), and WAL backpressure (`WalSizeLimitBytes`).
  Automatic and background checkpoints skip while snapshots are active; the
  WAL limit is checked when a write begins and raises `ESuzuneBusyError` if
  readers prevent a checkpoint. The WAL limit is a backpressure threshold,
  not a per-transaction hard cap: a transaction can overshoot it, and the
  next write applies the limit. When either byte threshold is configured,
  the background thread only checkpoints once that threshold is reached;
  with both unset it checkpoints any non-empty WAL on each interval.
  `Checkpoint` itself never waits: it returns `False` while any transaction
  is active, including a write transaction on the calling thread.
- Prepared statements: `Suzune.Statement` provides
  `TSuzunePreparedStatement` with templates parsed at construction, named
  parameters bound through `BindJSON` and typed `Bind*` methods, and
  execution through `Execute` (a new read or write transaction on the
  connection) or `ExecuteIn` (a caller-owned transaction). `skFind`/
  `skFindOne` take an optional sort template, update kinds take an update
  template, and `skAggregate` takes a pipeline array. Placeholders are
  reserved `{"$param": "name"}` objects (also allowed as the root value);
  each execution resolves a fresh tree and validates the resolved filter,
  sort, update or pipeline. Templates without placeholders are validated at
  construction. `ExecuteIn` requires a writable transaction on the
  statement's own connection for mutations; queries may use any connection
  on the same environment. Statements are reusable across transactions and
  rebindings. `BindFloat` formats with 17 significant digits so the bound
  value round-trips exactly and rejects NaN and infinity (which JSON cannot
  represent). `TSuzuneStatementResult` documents which fields each kind
  populates; cursors are materialized before `Execute` commits, so they
  remain readable afterwards.
- Tests: `Suzune.Environment.Test` covers shared environments, canonical
  paths, connection handles and snapshots, close guards, read-only WAL
  opens, advisory lock conflicts and busy-timeout retries, automatic,
  background and WAL-limit checkpointing, and a stress test with four reader
  threads, two contending writers, and background checkpointing.
  `Suzune.Statement.Test` covers prepared inserts, finds, counts, updates,
  deletes, aggregation, typed binds, explicit transactions, read-only
  connections and validation errors.

### Milestone 6 — Performance: query fast paths, page cache and buffered WAL (done)

- Query fast paths: collection matching now performs a single B+tree pass for
  `Find`, `FindOne`, `Count`, updates, deletes and a leading aggregation
  `$match`, returning the raw JSON and (when needed) parsed document together
  instead of fetching each key again. An exact top-level `_id` scalar or
  single-key `$eq` filter is encoded directly to the primary document key and
  verified against the full filter; `LastIndexUsed` remains the list of
  secondary indexes only. Empty filters skip JSON decoding for `Find`/
  `FindOne`, and `Count('{}')` calls a key-only B+tree traversal
  (`TSuzuneBTree.CountKeys`) that does not read values or overflow chains;
  the reserved empty next-id key is excluded by the collection. Cursor
  objects keep parsed documents alongside raw JSON so sort and projection do
  not parse a document a second time. The private `CloneJSON` helper is now a
  recursive copy across all JSON node types, preserving object order and
  number lexemes, and updates use it to retain the old document for index
  maintenance without parsing raw JSON twice.
- Page cache: each environment may hold an internal LRU cache
  (`CacheBytes`, default 4 MiB, 0 disables), bounded to whole pages and
  guarded by its own lock. `ReadPageAt` resolves the snapshot's WAL frame
  first, then looks up either the WAL frame (keyed by frame index) or the
  main page (keyed by page number); misses validate the page as before and
  store it. Checkpointing requires zero active snapshots, so
  `CheckpointLocked` clears the cache under `FLock` before rewriting the main
  file; this handles both stale main pages and reuse of WAL frame indices
  after `Reset`. Cache access from `ReadPageAt` is safe outside `FLock`
  because the calling transaction pins a snapshot; statistics accessors take
  `FLock` and then the cache lock, matching checkpoint's lock order. The
  cache is freed on close. `CacheHits`, `CacheMisses`, `CacheEvictions` and
  `CachePages` expose diagnostics.
- Tests and benchmark: `Suzune.Cache.Test` covers hit/miss accounting,
  disabled-cache behavior, snapshot isolation for main and WAL frames,
  checkpoint invalidation, LRU eviction and read-only opens. Query/B+tree
  tests cover key-only counts, primary `_id` lookups and single-pass
  update/delete behavior; the database suite adds a large transaction that
  crosses WAL write chunks and rolls back after a chunk flush. `./build.sh
  bench` runs `src/bench/pascal/BenchRunner.pas`; `docs/PERFORMANCE.md`
  records baseline and post-change runs.

## Possible future extensions

These are not part of the current milestones:

- SQL facade over the catalog/table API (tokenizer, recursive descent
  parser, `SELECT`/`INSERT`/`UPDATE`/`DELETE`). SuzuDB's supported interfaces
  are the document and table APIs; a SQL layer would be an optional
  compatibility extension rather than a core goal.

## Concurrency model

- **Environment and connections:** `TSuzuneDatabase` is an environment
  shared per canonical path inside one process. `FWriterLock` serialises
  writers, `FLock` protects the WAL index, snapshot counts, connection count
  and other mutable state, and `FActiveSnapshots` counts every active
  transaction. `TSuzuneConnection` handles share the environment and track
  their own transaction count; a connection's read-only flag is enforced at
  `BeginWrite` and at the WAL-limit check.
- **Readers:** acquire a snapshot under `FLock`, then page reads resolve the
  WAL frame visible at that snapshot and check the environment page cache
  before positioned file I/O. A checkpoint cannot run while any transaction
  is active, so a snapshot is never invalidated.
- **Page cache:** `ReadPageAt` resolves a snapshot's frame under `FLock`, then
  looks up the resolved WAL frame (keyed by frame index) or main page (keyed
  by page number) in a lock-guarded LRU cache. Because the calling
  transaction pins a snapshot, checkpointing and WAL reset cannot race a
  cache fill; `CheckpointLocked` clears the cache under `FLock` before
  rewriting the main file. Cache diagnostics take `FLock` and then the cache
  lock, the same order used by checkpoint invalidation.
- **Writer:** serialised by `FWriterLock` for the transaction's lifetime.
  WAL page frames are buffered into bounded chunks and written with
  positioned writes; the commit frame and remaining frames are written
  together and fsynced while readers continue with their old snapshots. Only
  after the commit frame is durable are the frame indexes and the committed
  frame count published under `FLock`.
- **Busy timeout:** file-lock acquisition and writer-lock acquisition retry
  up to the caller's `BusyTimeoutMs` and raise `ESuzuneBusyError` when they
  expire. Readers do not take the writer lock and are never blocked by it.
- **Checkpoint:** takes the writer lock and `FLock`, requires no active
  snapshots, clears the page cache, updates the main database, and resets the
  WAL. `Checkpoint`
  first checks `FActiveSnapshots` under `FLock` and returns `False` without
  waiting while any transaction is active (so a caller holding a write
  transaction never self-deadlocks); it then uses a non-blocking writer-lock
  attempt. New transactions block on `FLock` until an in-progress checkpoint
  finishes. Automatic checkpoints run after a commit when the configured
  byte threshold is reached; the background checkpointer polls at its
  configured interval and uses the same non-blocking attempt.
  `WalSizeLimitBytes` is checked before a new write; if a checkpoint cannot
  run because readers are active, the writer receives `ESuzuneBusyError`.
- **Cross-process:** a writable environment holds an exclusive advisory lock
  on the main database file; a read-only environment holds a shared lock. A
  second process with an incompatible lock waits up to its busy timeout.
  There is no cross-process shared WAL index; the model intentionally
  excludes a writer process while any process holds the environment.
- **Registry lock:** `EnvLock` guards only the in-process environment
  registry and is never held across `Init`, a file-lock wait, a writer-lock
  wait or a checkpointer join. Per-path opening events and per-environment
  close events let waiters sleep on the affected path alone, so a blocked
  open or close does not stall unrelated databases.
- **Close:** sets `FClosing` under `EnvLock` and `FLock`, which prevents new
  transactions and connections from starting, then checks active
  transactions/connections/jobs and stops the background checkpointer
  without taking the writer lock. Once it is the only user of the
  environment, it marks `FClosed` and releases the WAL and pager under
  `FLock`; any in-flight operation checks `FClosed`/`FClosing` under `FLock`
  and never touches released resources.
- **Log ordering:** a commit frame is appended after all page frames and is
  fsynced with them. On recovery, only complete committed transactions are
  applied.

## Known limitations

- The main database's meta page (page 0) must be valid when opening. A
  crash in the middle of rewriting that single page during a checkpoint is
  not separately recoverable yet (the WAL still holds the data, but open
  validates the main meta page first). Read-only opens additionally require
  the main database file to exist and be non-empty.
- Cross-process coordination is coarse. A writable environment holds an
  exclusive lock on the whole database file for its lifetime, so another
  process cannot open it read-only while that writer is open; read-only
  environments hold a shared lock and exclude writers. Cross-process
  readers and a writer do not run simultaneously. In-process connection
  handles on the same shared environment do run concurrently.
- The environment registry is process-local. Paths are canonicalised with
  `ExpandFileName` (`.`/`..` and relative paths normalise, symlinks are not
  resolved), so two different symlink spellings can create two in-process
  environments; the OS advisory lock still sees the same underlying file.
- Each successful `TSuzuneDatabase.Create`/`CreateWithOptions` call must be
  paired with exactly one `Close`. Environment-level options take effect
  when the environment is created; later opens of the same path share the
  existing environment's options. Use `OpenConnection` for per-connection
  read-only and busy-timeout settings.
- Automatic and background checkpoints are opportunistic: they cannot run
  while any transaction is active. `WalSizeLimitBytes` is applied when a new
  write starts, so a single transaction can carry the WAL past the limit;
  while readers pin snapshots, the WAL can grow and new writers fail with
  `ESuzuneBusyError` until the readers finish or a checkpoint succeeds.
  Read-only environments cannot checkpoint.
- Prepared statements are not internally synchronized: use one statement
  object from one thread at a time. The `{"$param": "name"}` object is
  reserved in templates and cannot be used as a literal value. Templates
  without placeholders (filters, sort specifications, update documents and
  pipelines) are validated when prepared; bound values and templates
  containing placeholders are validated at execution time.
- An existing main database file shorter than two pages, or whose size is
  not a multiple of the page size, is rejected as corrupt rather than
  reinitialised, even with `CreateIfMissing` set. A zero-length file is
  treated as a new empty database.
- `TSuzuneDatabase` handles are reference-counted as described above; the
  API cannot detect a caller calling `Close` twice on the same alias, so
  each `Create`/`CreateWithOptions` call must be paired with exactly one
  `Close`. Connection handles and prepared statements are not internally
  synchronized; use one from one thread at a time or add external locking.
- The page cache is in-process and caches committed pages only. It is not
  shared across processes, is cleared by every checkpoint, and assumes the
  database and WAL files are not modified by anything else while the
  environment is open. `Count('{}')` and an unfiltered `Find`/`FindOne` do
  not decode stored JSON, so a corrupt value payload is not detected by those
  calls (page checksums still protect page integrity, and sort/projection and
  filtered reads parse and validate).
- B+tree deletion does not rebalance or reclaim empty nodes yet.
- B+tree keys are capped at 1024 bytes; large values use overflow chains.
- The planner can combine indexes across `$or` branches and intersect them
  with top-level/`$and` conditions, but it falls back to a collection scan
  when a required `$or` branch has no index plan, and for `$nor`,
  `$exists:true`, `$ne`, `$nin`, `$not`, object/array equality, and
  non-indexed fields. Candidate sets are always verified against the full
  filter.
- `TSuzuneCollection` caches its index definitions at construction; perform
  index creation/drop/rebuild through the same collection object used for
  queries, or construct a fresh one after index DDL. A collection object is
  bound to its transaction; background rebuilds use their own transactions.
- Indexes created before the exact numeric encoding keep the legacy encoding
  stored in their definition (tag `0x02` plus Float64 only) until rebuilt.
  They remain queryable and maintained, but a legacy unique index still
  compares encoded Float64 keys, so distinct integers beyond 2^53 that round
  to the same Float64 can be rejected as duplicates. New indexes use the
  exact encoding; `RebuildIndex`/`RebuildIndexes` upgrade existing trees.
- `RebuildIndex`/`RebuildIndexes` still hold one write transaction for the
  whole rebuild. The online path in `Suzune.Rebuild` releases the writer lock
  between batches, but each batch and the final swap still need it; it is an
  in-process approximation of an online rebuild, not a lock-free or
  cross-process service. A background job must be kept alive until awaited,
  and a process crash mid-rebuild leaves work to be restarted (the orphaned
  shadow tree is reclaimed on the next writable collection open).
- Index definitions written by this version use the 12+N catalog layout.
  Older SuzuDB binaries that only understand the 4, 5+N, 6+N, 7+N, 8+N or
  11+N forms cannot open a database once an index definition has been written
  in that layout.
- Partial indexes are used by the planner only when the query structurally
  implies the filter through equality conditions (including `$and` and
  all-equal `$in`). Filters using ranges, `$or`, `$exists` or other operators
  are enforced for maintenance and uniqueness but cause queries to scan.
  Combining a partial filter with the sparse option is not exposed; put
  `$exists` conditions in the filter when that is needed.
- Exact numeric keys occupy 17 bytes (legacy keys occupy 9), so an index
  whose composite key is close to the 1024-byte limit may need fewer fields
  when rebuilt or recreated with the exact encoding. During an online upgrade
  of such a legacy composite index, writes can fail once the shadow exact
  encoding is active; rebuild or drop it before hitting the limit.
- The bundled JSON number parser accumulates decimal literals in Float64;
  decimal float literals very close to ±2^63 can parse to a neighbouring
  Float64 value. Exact numeric index keys are exact for the Int64/Float64
  values actually stored, and exponent spellings such as 9.223372036854776e18
  parse to 2^63 exactly.
- Non-sparse indexes encode missing fields as null, so a non-sparse unique
  index allows at most one document with a missing/null value. Sparse indexes
  omit documents missing any indexed field, so they allow many such documents
  but still index explicit null values. Composite sparse indexes are only used
  when every indexed field is constrained by the query. Array fields
  contribute multikey entries (nested arrays are flattened into their scalar
  elements); composite multikey indexes use the Cartesian product of element
  keys, capped at 256 keys per document. Objects and empty arrays are indexed
  through a 64-bit hash (collision risk is negligible, not zero).
- Composite queries use a leading equality prefix. A range is index-accelerated
  only on the final field when all preceding fields have equality conditions;
  other range shapes fall back to a scan or use only the preceding equality
  prefix.
- Unique constraints are validated before writes, including whole-batch
  validation for `UpdateMany`; unique violations raise
  `ESuzuneDuplicateKeyError`. Sparse unique indexes and filter-based partial
  unique indexes are supported; partial uniqueness applies only to documents
  matching the filter.
- Indexed string values must encode within the 1024-byte B+tree key limit;
  longer strings (or composite keys) are rejected when indexing.
- `Sort` runs in memory rather than using index order. Projection supports
  top-level and dotted object paths and walks array elements, but bracket
  array indices, the positional `$` projection operator and the `$elemMatch`
  projection operator are not supported.
- `_id` supports strings and integers only; fractional numbers, objects and
  arrays are rejected. Filters cover the operators listed in Milestones 4 and
  5; `$regex`, `$elemMatch`, `$all` and `$type` are not index-accelerated, and
  dotted filter paths do not implicitly walk arrays.
- Pages are not compressed or encrypted yet.

## Coding conventions

- Unit files are lowercase dotted names; declared unit names are
  PascalCase under the `Suzune.*` namespace.
- Every zero-parameter routine includes `()`.
- Use Blaise ARC; keep strong references deliberately and avoid cycles.
- Tests live in `src/test/pascal` and use `blaise.testing`.
