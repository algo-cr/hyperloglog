# hyperloglog

Constant-memory, mergeable **HyperLogLog** cardinality estimator (`p = 12`, 4,096 registers) in pure Crystal using the **Ertl (2017)** unbiased estimator and **XXH64** (`algo-cr/xxhash`) hashing.

Relative standard error is approximately `1.04 / sqrt(4096) ≈ 1.625%` across small (linear-counting regime), medium, and very large cardinalities while consuming a fixed 4 KiB register buffer.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  hyperloglog:
    github: algo-cr/hyperloglog
    version: ~> 1.0.0
```

Requires Crystal `>= 1.22.0`.

## Usage

```crystal
require "hyperloglog"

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
