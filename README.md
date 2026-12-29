# hyperloglog

Mergeable **HyperLogLog** cardinality estimators in pure Crystal using the **Ertl (2017)** unbiased estimator and **XXH64** (`algo-cr/xxhash`) hashing:

- **`HyperLogLog`** — Fixed 4 KiB dense register sketch (`p = 12`, 4,096 registers, ~1.625% standard error).
- **`HyperLogLog::Sparse`** — Adaptive sparse-to-dense sketch (`p` in `4..16`, default `p = 14` = 16,384 registers, ~0.81% standard error) that keeps low-cardinality sketches tiny and promotes seamlessly to dense registers above `sparse_threshold`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  hyperloglog:
    github: algo-cr/hyperloglog
    version: ~> 1.1.0
```

Requires Crystal `>= 1.22.0`.

## Usage

```crystal
require "hyperloglog"

# 1. Fixed 4 KiB dense HyperLogLog (p = 12)
hll = HyperLogLog.new
hll.add("user-1")
hll.add(42_u64)
hll.add(-7_i64)
hll.add(3.14159_f64)
hll.add(true)
hll.add(Bytes[1_u8, 2_u8, 3_u8])
hll.add_hash(0xDEADBEEFCAFEBABE_u64)

puts hll.estimate

# Mergeable across partitions (associative, commutative, idempotent)
other = HyperLogLog.new
other.add("user-2")
hll.merge(other)

# Fixed 4,096-byte raw register serialization
bytes = hll.serialize
restored = HyperLogLog.deserialize(bytes)

# 2. Adaptive sparse-to-dense HyperLogLog (default p = 14)
sparse = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 1024)
sparse.add("session-1") # => true (changed)
sparse.sparse?          # => true (compact until 1,024 active registers)
puts sparse.estimate
restored_sparse = HyperLogLog::Sparse.deserialize(sparse.serialize)
```

## Development

```bash
shards install
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/hyperloglog-bench
/tmp/hyperloglog-bench
/tmp/hyperloglog-bench --json
```

## License

MIT — see [LICENSE](LICENSE).
