# Performance measurements

SuzuDB's benchmark runner is a developer tool (`./build.sh bench`), separate
from the library and test suite. It creates a temporary database, seeds one
collection, and reports elapsed time for a fixed set of workload scenarios.

These numbers are **indicative**, not a rigorous benchmark: one machine, one
run per column, default 300 documents, default 4 MiB cache unless noted, and
normal file-system/fsync variance. Compare columns from the same machine and
run the tool again before drawing conclusions.

## Method

```sh
./build.sh bench
```

Workload (defaults):

- Seed 300 documents in three batched write transactions and create an index
  on `age` (reported as `setup`).
- `find_id`: 150 point `FindOne` lookups by exact `_id`.
- `find_index`: 150 equality lookups on the indexed `age` field.
- `scan_all`: 20 full `Find('{}')` scans, consuming every returned document.
- `count_all`: 100 `Count('{}')` calls.
- `range_sort_limit`: 20 queries with an `age` range, in-memory sort and
  `Limit(20)`.
- `update_id`: 50 `UpdateOne` calls by `_id`.
- `insert_tx`: 40 single-document write transactions (each its own commit).
- `checkpoint`: one manual checkpoint after the write scenarios.

Each scenario creates transactions/catalog handles as an application would;
`find_index` and `range_sort_limit` include the in-memory sort where noted.
`--cache-bytes 0` disables the page cache; `--docs N` changes the scale.

## Recorded runs

All times are milliseconds; lower is better. "Query fast paths" was measured
with the cache disabled to isolate CPU/B+tree changes. "Page cache" adds the
default 4 MiB cache. "Final" also includes buffered WAL appends.

| Scenario | Baseline | Query fast paths (no cache) | + Page cache | Final (+ buffered WAL) |
|---|---:|---:|---:|---:|
| setup (300 docs + index) | 1559 | 2751 | 2217 | 1092 |
| find_id (150) | 3368 | 569 | 173 | 113 |
| find_index (150) | 1403 | 1212 | 813 | 514 |
| scan_all (20) | 5257 | 1048 | 335 | 255 |
| count_all (100) | 3569 | 396 | 165 | 87 |
| range_sort_limit (20) | 1526 | 1322 | 986 | 568 |
| update_id (50) | 5079 | 3327 | 2955 | 1855 |
| insert_tx (40) | 2730 | 2753 | 1730 | 1438 |
| checkpoint | 135 | 103 | 125 | 108 |

The final column is from a clean-build run after the intermediate runs;
run-to-run variance on this machine is visible in the setup and cold-I/O
numbers. Setup is batched and includes index construction, so it is noisier
than the per-operation scenarios (the baseline setup run happened to be
fast). Read scenarios are the clearest signal: the primary-key fast path,
single-pass scans, key-only counts and page cache together account for most
of the large reductions. Buffered WAL writes mainly affect the per-commit
write scenarios (`update_id`, `insert_tx`) and setup.

Final-run cache diagnostics (default 4 MiB, 300 documents; the working set
fits, so no evictions were recorded):

| Scenario | Cache hits | Cache misses |
|---|---:|---:|
| setup | 409 | 21 |
| find_id | 1047 | 3 |
| find_index | 2847 | 3 |
| scan_all | 6440 | 0 |
| count_all | 2400 | 0 |
| range_sort_limit | 2220 | 0 |
| update_id | 662 | 90 |
| insert_tx | 438 | 82 |

Eviction behavior is covered by `Suzune.Cache.Test` with a two-page budget.

## Not included in this pass

Deferred optimizations: checkpointing while readers are active (WAL
generations/safe-frame checkpoints), group commit, index-only counts and
index-ordered sorts, broader planner/index shape support, B+tree deletion
rebalancing, and compression/encryption.
