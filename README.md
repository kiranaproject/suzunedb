# SuzuneDB (SuzuDB)

An embeddable database library written in Blaise Pascal, built with PasBuild.

The goal is SQLite-style embedding (no runtime `.so`/`.dylib`/`.dll`
dependency) with a MongoDB-style document query layer and first-class
support for many concurrent connections.

## Layout

- `project.xml` — PasBuild project description (library, no executable)
- `src/main/pascal` — library units (`Suzune.*` namespace)
  - `suzune.pas` — library identity and version
  - `suzune.errors.pas` — exception hierarchy
  - `suzune.types.pas` — on-disk constants and endian helpers
  - `suzune.page.pas` — page/meta layout, header stamping and validation
  - `suzune.pager.pas` — raw main-database page file access
  - `suzune.wal.pas` — write-ahead log, recovery and page index
  - `suzune.database.pas` — shared environments, connection handles,
    snapshots, transactions, free list, checkpointing, advisory locking
  - `suzune.btree.pas` — transactional B+tree, overflow chains, ordered scan and seek
  - `suzune.record.pas` — typed value/record encoding
  - `suzune.keys.pas` — sortable integer key encoding
  - `suzune.index.pas` — sortable/composite index keys (legacy and exact
    numeric encodings) and posting lists
  - `suzune.catalog.pas` — schema and index catalogs on page 1
  - `suzune.table.pas` — rowid tables with insert/get/update/delete/scan
  - `suzune.filter.pas` — MongoDB-style JSON query predicates
  - `suzune.collection.pas` — JSON collections, cursor options, CRUD, indexes
  - `suzune.rebuild.pas` — online and background index rebuilds
  - `suzune.statement.pas` — prepared statements with named parameters
- `src/test/pascal` — Blaise testing units and `TestRunner.pas`
- `src/bench/pascal` — developer benchmark runner (not installed)
- `build.sh` — convenience wrapper around PasBuild with the Blaise compiler
  (`compile`, `test`, `install`, `clean`, `package`, and the developer `bench` target)
- `docs/ARCHITECTURE.md` — layer design, concurrency model and roadmap
- `docs/PERFORMANCE.md` — benchmark method and recorded measurements
- `target/` — build output (generated)

## Build

```sh
./build.sh compile   # build library units
./build.sh test      # build and run tests
./build.sh install   # install into ~/.pasbuild/repository
./build.sh bench     # build and run the developer benchmark runner
```

Or invoke PasBuild directly:

```sh
pasbuild test --compiler blaise
```

`build.sh` keeps Blaise's RTL object cache under `target/blaise-rtl-cache`
unless `BLAISE_RTL_CACHE` is already set.

## Benchmarks

`./build.sh bench [options]` builds the library and `src/bench/pascal/BenchRunner.pas`,
then runs a temporary database through insert, point-lookup, indexed-query,
scan, count, range/sort, update and checkpoint scenarios. It is a developer
tool and is not part of the shipped library or test suite.

Options: `--docs N` (default 300), `--cache-bytes N` (0 disables the page
cache), `--path FILE`, and `--keep` (retain the temporary database). Results
are indicative and machine-dependent; see `docs/PERFORMANCE.md` for the
method and recorded runs.

## Current capabilities

- One database file plus a `<database>-wal` write-ahead log.
- Checksummed 4096-byte pages with magic, page number, kind and CRC-32C.
- Transactional page allocation and free-list reuse.
- Snapshot-isolated readers (`BeginRead`) with one writer at a time
  (`BeginWrite`), plus durable commits and rollback.
- WAL recovery that discards torn/uncommitted trailing frames. Read-only
  opens recover without truncating the WAL and can read committed frames
  from it. WAL appends buffer page frames into bounded chunks; the commit
  frame and any remaining frames are written together and fsynced once, so
  each commit keeps its durability while issuing fewer positioned writes.
- In-memory snapshot-aware page cache: `TSuzuneDatabaseOptions.CacheBytes`
  sets the budget (default 4 MiB; 0 disables it). Validated committed
  main-file pages and WAL frames are cached in an LRU cache, keyed so an old
  snapshot keeps reading the frame visible to it; checkpoints clear the cache
  because they update main pages and reset WAL frame numbering. Diagnostics
  are exposed as `CacheHits`, `CacheMisses`, `CacheEvictions` and
  `CachePages` (all zero when disabled or after `Close`).
- Shared in-process environment per canonical database path: `Create` and
  `CreateWithOptions` return the same `TSuzuneDatabase` for the same path.
  Many `TSuzuneConnection` handles can be opened on it with
  `OpenConnection`; all handles share one pager, WAL, writer lock and
  snapshot timeline. Handles have per-connection `ReadOnly` and
  `BusyTimeoutMs` options, and transactions are tracked per connection and
  for the environment (closing guards and checkpoint quiescence).
- Connection options: `TSuzuneConnectionOptions` (`ReadOnly`, `BusyTimeoutMs`)
  and environment options via `TSuzuneDatabaseOptions` / `CreateWithOptions`
  (`ReadOnly`, `CreateIfMissing`, `BusyTimeoutMs`, `AutoCheckpointBytes`,
  `WalSizeLimitBytes`, `CheckpointIntervalMs`, `CacheBytes`). For opens and write-lock
  acquisition, a busy timeout of 0 fails immediately, a negative value waits
  indefinitely, and the default is 5000 ms; expiration raises
  `ESuzuneBusyError`. `Checkpoint` itself is non-blocking and never waits.
- Cross-process advisory coordination through a whole-file lock on the main
  database file (POSIX `flock`, Windows `LockFileEx`): a writable
  environment holds an exclusive lock for its lifetime and a read-only
  environment holds a shared lock. An incompatible open retries until its
  busy timeout and then raises `ESuzuneBusyError`.
- Checkpointing: manual `Checkpoint` returns `False` without waiting when any
  transaction is active (including a write transaction on the calling
  thread); it never waits on the writer lock. Commit-triggered automatic
  checkpointing runs when `AutoCheckpointBytes` is reached, periodic
  background checkpointing runs via `StartBackgroundCheckpoint` /
  `CheckpointIntervalMs`, and `WalSizeLimitBytes` applies backpressure before
  a new write. Automatic/background checkpoints are opportunistic and skip
  while readers pin snapshots; the WAL limit raises `ESuzuneBusyError` if a
  checkpoint cannot run. When either byte threshold is configured, the
  background thread only checkpoints once that threshold is reached; with
  both unset it checkpoints any non-empty WAL on each interval.
- Prepared statements (`Suzune.Statement`): parse a JSON template once, bind
  named parameters with `BindJSON` or typed `Bind*` methods, and execute
  repeatedly with `Execute` (own transaction) or `ExecuteIn` (caller's
  transaction). Supported kinds are `skFind`, `skFindOne`, `skCount`,
  `skInsertOne`, `skUpdateOne`, `skUpdateMany`, `skDeleteOne`, `skDeleteMany`
  and `skAggregate`; placeholders use the reserved `{"$param": "name"}`
  object (also allowed as the root value). Find/findOne accept an optional
  prepared sort template. Filters, sort specifications, update documents and
  pipelines without placeholders are validated when prepared; bound values
  and templates containing placeholders are validated at execution time.
  `ExecuteIn` requires a writable transaction on the statement's own
  connection for mutations. Statements are not internally synchronized: use
  one statement object from one thread at a time.
- Transactional B+tree key/value storage with ordered traversal, slotted
  pages, leaf/internal splits and overflow pages for large values.
- Typed record encoding, a persistent table catalog, and row tables with
  rowids, CRUD and ordered scanning.
- MongoDB-style document collections: JSON documents with `_id`, filters
  (implicit equality, `$eq`, `$ne`, `$gt`, `$gte`, `$lt`, `$lte`, `$in`,
  `$nin`, `$exists`, `$not`, `$size`, `$regex` with `$options` i/m/s,
  `$elemMatch`, `$all`, `$type`, and logical `$and`, `$or`, `$nor`), cursor
  results, update operators (`$set`, `$unset`, `$inc`, `$push`), and CRUD.
  Numeric filter equality and ordering compare Int64 and Float64 by exact
  mathematical value, so mixed comparisons never round the integer to
  Float64. NaN (reachable when a JSON exponent overflows) never matches an
  equality or ordering predicate and sorts after other numbers.
- Query fast paths: an exact top-level `_id` filter (a string/integer scalar
  or a single `$eq` of one) uses the document B+tree directly and still
  verifies the full filter; other `_id` shapes fall back to the normal
  planner/scan. Empty filters skip JSON decoding for `Find`/`FindOne`, and
  `Count('{}')` counts document keys without reading values or overflow
  chains. `Find`, `FindOne`, `Count`, `Update*`, `Delete*` and a leading
  aggregation `$match` read each document from the B+tree at most once;
  parsed documents are reused for cursor sorting/projection and updates
  clone the old document instead of parsing it twice.
- Cursor query options: `Sort` (`{field: 1|-1}`), `Project` (include/exclude,
  dotted paths, including projection through arrays of embedded documents),
  `Skip`, and `Limit`.
- Aggregation pipelines via `Aggregate`: `$match`, `$project`,
  `$addFields`/`$set`, `$unset`, `$sort`, `$skip`, `$limit`, `$unwind`,
  `$group` (with `$sum`, `$avg`, `$min`, `$max`, `$first`, `$last`, `$push`,
  `$addToSet`, and `$count` accumulators), and the `$count` stage.
  Expressions include field paths, `$literal`, `$ifNull`, `$cond`,
  comparisons, boolean logic, basic arithmetic, `$concat`, `$size`, and
  `$arrayElemAt`; a leading `$match` uses the index planner.
  `$group` keys use the exact numeric key, so grouping equality matches
  filter equality.
- Persistent secondary indexes: single-field, composite (multi-field),
  unique, and sparse. Created with `CreateIndex`, `CreateUniqueIndex`, and
  `CreateCompositeIndex` (options `[ioUnique]` / `[ioSparse]`); dropped with
  `DropIndex`, which frees the index pages. Indexes are maintained
  transactionally and used automatically for equality, `$eq`, `$in`, ranges,
  `$exists:false` on an indexed leading field, and `$or` branches. Range and
  prefix scans seek directly to their lower bound. `LastIndexUsed` reports
  the sorted, comma-separated index names used by the query.
- Partial indexes use `CreatePartialIndex`, `CreatePartialUniqueIndex`,
  `CreateCompositePartialIndex`, or `CreateCompositePartialUniqueIndex`.
  Only documents matching the filter JSON are indexed, and a partial unique
  index enforces uniqueness only among those documents. Partial indexes are
  maintained normally and are selected by the planner only when the query
  structurally implies the index filter (for example an equal condition in
  the query or its `$and` members); otherwise the query scans. The filter
  still fully applies on maintenance and uniqueness checks, and is validated
  when the index is created (including on an empty collection).
- Numeric index keys use the current exact encoding: a sortable Float64 plus a
  bucket-relative sortable Int64 tiebreak. Integral floats share keys with the
  equal integer, distinct integers beyond 2^53 that round to the same Float64
  get distinct correctly-ordered keys, and non-integral floats cannot collide
  with integers; NaN sorts after other numbers. The encoding version is stored
  per index; indexes created by older versions keep the legacy Float64-only
  encoding, remain queryable and maintained, and keep the old unique
  limitation that such distinct integers can be rejected as duplicates until
  they are rebuilt.
- `RebuildIndex(Name)` rebuilds one index from the current documents using the
  current encoding, returns `False` if the index does not exist, and raises on
  failure (for example a unique-key violation) while leaving the old index
  intact. `RebuildIndexes()` rebuilds every index and returns the count; all
  new trees are built before any catalog definition is replaced, so a build
  failure leaves every index unchanged. Both require a writable transaction.
  A catalog-write failure during replacement attempts to restore the previous
  definitions; callers should roll the transaction back if it cannot.
  Rebuilds are transactional: readers on earlier snapshots keep using the old
  tree until commit, the rebuilt tree's old pages are freed transactionally,
  and the catalog root and encoding version are updated. These synchronous
  methods hold the single-writer transaction for the whole rebuild; use the
  online path below to release it between batches.
- `Suzune.Rebuild` provides online and background rebuilds that release the
  writer lock between batches. `BeginOnlineIndexRebuild`,
  `AdvanceOnlineIndexRebuild`, and `AbortOnlineIndexRebuild` drive a shadow
  tree; `StartIndexRebuild` and `StartIndexRebuilds` return a
  `TSuzuneIndexRebuildJob` thread. While active, writers maintain both the
  old and shadow trees, so the scan can yield between short write
  transactions; when the scan reaches the end the shadow root is swapped in
  atomically. Keep the job reference until `Wait()`/`WaitFor()` and do not
  call the wrappers while holding a write transaction. `Close` refuses to run
  while a background job is registered. If the process exits mid-rebuild, the
  next writable collection open frees the orphaned shadow tree and clears the
  rebuild state. A job whose rebuild is aborted or superseded elsewhere fails
  (`Wait()` returns `False`, `ErrorMessage` is set) rather than reporting
  success; each attempt carries a token so overlapping drivers cannot advance
  or abort each other. `StartIndexRebuild`/`StartIndexRebuilds` accept an
  optional batch size and inter-batch delay. Background rebuild jobs are
  in-process; cross-process writer exclusion is provided separately by the
  environment's advisory file lock.
