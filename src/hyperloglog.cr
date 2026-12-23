require "math"
require "xxhash"

# Constant-memory mergeable HyperLogLog sketch (`p = 12`, 4,096 registers)
# using the Ertl (2017) unbiased cardinality estimator and XXH64 hashing.
#
# Relative standard error is approximately `1.04 / sqrt(4096) ≈ 1.625%` across
# small (linear-counting regime), medium, and very large cardinalities while
# consuming a fixed 4 KiB register buffer.
class HyperLogLog
  VERSION = "0.1.0"

  # Base exception for HyperLogLog errors.
  class Error < Exception
  end

  PRECISION = 12
  REGISTERS = 1 << PRECISION # 4096 bytes
  Q_BITS    = 64 - PRECISION # 52
  ALPHA_INF = 0.5 / Math.log(2.0)

  # Raw 4,096-byte register slice.
  getter registers : Slice(UInt8)

  # Creates a new HyperLogLog sketch initialized with *registers* (defaulting
  # to 4,096 zeroed bytes). Raises `ArgumentError` if `registers.size != REGISTERS`.
  def initialize(@registers : Slice(UInt8) = Slice(UInt8).new(REGISTERS, 0_u8))
    raise ArgumentError.new("HyperLogLog requires #{REGISTERS} registers") unless @registers.size == REGISTERS
  end

  # Updates the sketch directly from a pre-computed 64-bit *hash*.
  @[AlwaysInline]
  def add_hash(hash : UInt64) : Nil
    idx = (hash >> Q_BITS).to_i32
    w = (hash << PRECISION) | (1_u64 << (PRECISION - 1))
    rho = (w.leading_zeros_count + 1).to_u8
    regs = @registers.to_unsafe
    regs[idx] = rho if rho > regs[idx]
  end

  # Hashes *bytes* with XXH64 and inserts the digest into the sketch.
  def add(bytes : Bytes) : Nil
    add_hash(XXHash.hash64(bytes))
  end

  # Hashes *value*'s UTF-8 bytes with XXH64 and inserts the digest into the sketch.
  def add(value : String) : Nil
    add_hash(XXHash.hash64(value))
  end

  # Hashes a 64-bit signed integer (little-endian two's complement) with XXH64
  # and inserts the digest into the sketch.
  @[AlwaysInline]
  def add(value : Int64) : Nil
    add_hash(XXHash::XXHash64.hash_u64(value.to_u64!))
  end

  # Hashes a 64-bit unsigned integer (little-endian) with XXH64 and inserts
  # the digest into the sketch.
  @[AlwaysInline]
  def add(value : UInt64) : Nil
    add_hash(XXHash::XXHash64.hash_u64(value))
  end

  # Hashes a 64-bit IEEE-754 float (little-endian bit pattern) with XXH64 and
  # inserts the digest into the sketch.
  @[AlwaysInline]
  def add(value : Float64) : Nil
    add_hash(XXHash::XXHash64.hash_u64(value.unsafe_as(UInt64)))
  end

  # Hashes a boolean as a single byte (`1_u8` or `0_u8`) with XXH64 and inserts
  # the digest into the sketch.
  def add(value : Bool) : Nil
    v = value ? 1_u8 : 0_u8
    add(Bytes.new(pointerof(v), 1))
  end

  # Merges *other* into `self` in-place via element-wise register maximum.
  def merge(other : HyperLogLog) : self
    merge_registers(other.registers)
  end

  # Merges raw 4,096-byte register slice *other_regs* into `self` in-place.
  # Raises `ArgumentError` if `other_regs.size != REGISTERS`.
  def merge_registers(other_regs : Bytes) : self
    raise ArgumentError.new("Invalid HyperLogLog register length #{other_regs.size}") unless other_regs.size == REGISTERS
    dst = @registers.to_unsafe
    src = other_regs.to_unsafe
    i = 0
    while i < REGISTERS
      ov = src[i]
      dst[i] = ov if ov > dst[i]
      i += 1
    end
    self
  end

  # Resets all registers to zero.
  def clear : Nil
    @registers.fill(0_u8)
  end

  # Returns `true` if all registers are zero.
  def empty? : Bool
    @registers.all?(&.==(0_u8))
  end

  # Returns a deep copy of this sketch.
  def dup : HyperLogLog
    HyperLogLog.new(@registers.dup)
  end

  # Returns `true` if *other* has identical register values.
  def ==(other : HyperLogLog) : Bool
    @registers == other.registers
  end

  # Returns the raw 4,096-byte register buffer.
  def serialize : Bytes
    @registers
  end

  # Deserializes a sketch from a raw 4,096-byte register buffer, copying the
  # bytes so later mutations do not alias *bytes*.
  # Raises `ArgumentError` if `bytes.size != REGISTERS`.
  def self.deserialize(bytes : Bytes) : HyperLogLog
    raise ArgumentError.new("Invalid HyperLogLog serialized length #{bytes.size}") unless bytes.size == REGISTERS
    new(bytes.dup)
  end

  # Estimates distinct cardinality using the Ertl (2017) unbiased estimator.
  def estimate : Float64
    counts = StaticArray(Int32, 54).new(0)
    regs = @registers.to_unsafe
    i = 0
    while i < REGISTERS
      r = regs[i].to_i32
      counts.to_unsafe[r] += 1 if r < 54
      i += 1
    end

    m = REGISTERS.to_f64
    return 0.0 if counts[0] == REGISTERS

    z = m * ertl_tau(1.0 - counts[Q_BITS + 1].to_f64 / m)
    Q_BITS.downto(1) do |k|
      z = (z + counts[k].to_f64) * 0.5
    end
    z += m * ertl_sigma(counts[0].to_f64 / m)
    ALPHA_INF * m * m / z
  end

  private def ertl_sigma(x : Float64) : Float64
    return Float64::INFINITY if x == 1.0
    y = 1.0
    z = x
    loop do
      x *= x
      z_prev = z
      z += x * y
      y += y
      break if z_prev == z
    end
    z
  end

  private def ertl_tau(x : Float64) : Float64
    return 0.0 if x == 0.0 || x == 1.0
    y = 1.0
    z = 1.0 - x
    loop do
      x = Math.sqrt(x)
      z_prev = z
      y *= 0.5
      z -= (1.0 - x) * (1.0 - x) * y
      break if z_prev == z
    end
    z / 3.0
  end
end
