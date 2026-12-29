require "json"
require "../src/hyperloglog"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    throughput : Float64,
    unit : String

  def self.run(
    name : String,
    units_per_iter : Float64,
    unit : String,
    warmup : Int32 = 3,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> UInt64
  ) : Result
    sink = 0_u64
    warmup.times do
      reps.times { sink &+= yield }
    end

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      elapsed_ms = (Time.instant - t0).total_milliseconds / reps.to_f64
      samples << elapsed_ms
    end

    raise "unreachable" if sink == 0xDEAD_BEEF_CAFE_BABE_u64 && samples.empty?

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    throughput = units_per_iter * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, throughput, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "throughput", r.throughput.round(3)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %18s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 101
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.2f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.throughput, r.unit
      end
    end
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchHarness::Result

# 1. Add UInt64 throughput (100k keys)
hll_u64 = HyperLogLog.new
results << BenchHarness.run("hll_add_u64_100k", 100_000.0 / 1_000_000.0, "M items/s", reps: 5) do
  hll_u64.clear
  100_000_u64.times { |i| hll_u64.add(i) }
  hll_u64.registers[0].to_u64
end

# 2. Add String throughput (100k pre-allocated strings)
strings = Array(String).new(100_000) { |i| "user-session-key-#{i}" }
hll_str = HyperLogLog.new
results << BenchHarness.run("hll_add_string_100k", 100_000.0 / 1_000_000.0, "M items/s", reps: 5) do
  hll_str.clear
  strings.each { |s| hll_str.add(s) }
  hll_str.registers[0].to_u64
end

# 3. Merge throughput (4,096-byte register union)
hll_a = HyperLogLog.new
hll_b = HyperLogLog.new
50_000_u64.times do |i|
  hll_a.add(i)
  hll_b.add(i + 50_000_u64)
end
merge_acc = hll_a.dup
results << BenchHarness.run("hll_merge", 1.0 / 1_000.0, "K merges/s", reps: 20_000) do
  merge_acc.merge(hll_b)
  merge_acc.registers[0].to_u64
end

# 4. Ertl (2017) estimate throughput
hll_full = hll_a.dup.merge(hll_b)
results << BenchHarness.run("hll_estimate", 1.0 / 1_000.0, "K ops/s", reps: 5_000) do
  hll_full.estimate.to_u64
end

# 5. Binary serialize / deserialize throughput (4,096-byte raw register buffer)
raw = hll_full.serialize.dup
ser_sketches = Array(HyperLogLog).new(16) { |i| i.even? ? hll_a : hll_b }
ser_idx = 0
results << BenchHarness.run("hll_serialize", 1.0 / 1_000_000.0, "M ops/s", reps: 500_000) do
  s = ser_sketches[ser_idx & 15]
  ser_idx &+= 1
  bytes = s.serialize
  bytes.to_unsafe[ser_idx & 4095].to_u64
end

results << BenchHarness.run("hll_deserialize", 1.0 / 1_000.0, "K ops/s", reps: 20_000) do
  HyperLogLog.deserialize(raw).registers[0].to_u64
end

# 6. HyperLogLog::Sparse (p = 14) sparse & dense paths
sparse_small = HyperLogLog::Sparse.new(precision: 14)
200_u64.times { |i| sparse_small.add(i) }
results << BenchHarness.run("hll_sparse_est_200", 1.0 / 1_000.0, "K ops/s", reps: 50_000) do
  sparse_small.estimate.to_u64
end

sparse_dense = HyperLogLog::Sparse.new(precision: 14)
100_000_u64.times { |i| sparse_dense.add(i) }
results << BenchHarness.run("hll_p14_dense_est", 1.0 / 1_000.0, "K ops/s", reps: 2_000) do
  sparse_dense.estimate.to_u64
end

BenchHarness.emit("hyperloglog", results, json_mode)
