require "math"
require "xxhash"

# Constant-memory mergeable HyperLogLog sketch (`p = 12`, 4,096 registers)
# using the Ertl (2017) unbiased cardinality estimator and XXH64 hashing.
#
# Relative standard error is approximately `1.04 / sqrt(4096) ≈ 1.625%` across
# small (linear-counting regime), medium, and very large cardinalities while
# consuming a fixed 4 KiB register buffer.
#
# ```
# require "hyperloglog"
#
# hll = HyperLogLog.new
# hll.add("user-1")
# hll.add(42_u64)
# hll.estimate # => ~2.0
#
# bytes = hll.serialize
# restored = HyperLogLog.deserialize(bytes)
# ```
class HyperLogLog
  # Current shard version.
  VERSION = "1.1.0"

  # Base exception for HyperLogLog errors.
  class Error < Exception
  end

  # Register index precision `p` (number of leading hash bits selecting a register).
  PRECISION = 12

  # Total number of 1-byte registers (`2^PRECISION = 4,096` bytes).
  REGISTERS = 1 << PRECISION # 4096 bytes

  # Number of remaining hash bits used to count leading zeros (`64 - PRECISION = 52`).
  Q_BITS = 64 - PRECISION # 52

  # Asymptotic HyperLogLog bias-correction constant (`0.5 / ln(2)`).
  ALPHA_INF = 0.5 / Math.log(2.0)

  private INV_POW2_24 = 2.0 ** -24
  private INV_POW2_Q  = 2.0 ** -Q_BITS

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
    idx = (hash >> Q_BITS).to_i32!
    w = (hash << PRECISION) | (1_u64 << (PRECISION - 1))
    rho = (w.leading_zeros_count + 1).to_u8!
    regs = @registers.to_unsafe
    regs[idx] = rho if rho > regs[idx]
  end

  # Hashes *bytes* with XXH64 and inserts the digest into the sketch.
  @[AlwaysInline]
  def add(bytes : Bytes) : Nil
    add_hash(XXHash.hash64(bytes))
  end

  # Hashes *value*'s UTF-8 bytes with XXH64 and inserts the digest into the sketch.
  @[AlwaysInline]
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
    return self if dst == src
    i = 0
    while i < REGISTERS
      dv = dst[i]
      ov = src[i]
      dst[i] = ov > dv ? ov : dv
      i += 1
    end
    self
  end

  # Resets all registers to zero.
  def clear : Nil
    Intrinsics.memset(@registers.to_unsafe.as(Void*), 0_u8, REGISTERS.to_u64, false)
  end

  # Returns `true` if all registers are zero.
  def empty? : Bool
    ptr = @registers.to_unsafe
    i = 0
    while i < REGISTERS
      w = uninitialized UInt64
      Intrinsics.memcpy(pointerof(w).as(Void*), (ptr + i).as(Void*), 8_u64, false)
      return false if w != 0_u64
      i += 8
    end
    true
  end

  # Returns a deep copy of this sketch.
  def dup : HyperLogLog
    buf = Pointer(UInt8).malloc(REGISTERS)
    Intrinsics.memcpy(buf.as(Void*), @registers.to_unsafe.as(Void*), REGISTERS.to_u64, false)
    HyperLogLog.new(Bytes.new(buf, REGISTERS))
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
    buf = Pointer(UInt8).malloc(REGISTERS)
    Intrinsics.memcpy(buf.as(Void*), bytes.to_unsafe.as(Void*), REGISTERS.to_u64, false)
    new(Bytes.new(buf, REGISTERS))
  end

  # Estimates distinct cardinality using the Ertl (2017) unbiased estimator.
  def estimate : Float64
    raise Error.new("Invalid HyperLogLog register length #{@registers.size}") unless @registers.size == REGISTERS

    regs = @registers.to_unsafe

    # Pass 1: count zero registers and find max register value in 128-byte UInt8
    # chunks (pure 16-lane NEON `cmeq.16b` + `sub.16b` + `umax.16b`).
    c_zero = 0_u32
    max_r = 0_u8
    outer = 0
    while outer < REGISTERS
      z_chunk = 0_u8
      p = regs + outer
      j = 0
      while j < 128
        r = p[j]
        z_chunk &+= (r == 0_u8 ? 1_u8 : 0_u8)
        max_r = r if r > max_r
        j += 1
      end
      c_zero &+= z_chunk.to_u32
      outer += 128
    end

    return 0.0 if c_zero == REGISTERS.to_u32

    m = REGISTERS.to_f64

    if max_r <= 24_u8
      # Fast exact 32-bit fixed-point path: every non-zero register has 1 <= r <= 24,
      # so 2^(24 - r) <= 2^23 and each 128-byte chunk sum <= 128 * 2^23 = 2^30 < UInt32::MAX.
      # Auto-vectorizes cleanly to 4-lane NEON `ushl.4s` + `add.4s`.
      total_sum = 0_u64
      outer = 0
      while outer < REGISTERS
        chunk_sum = 0_u32
        p = regs + outer
        j = 0
        while j < 128
          r = p[j]
          mask = r != 0_u8 ? 1_u32 : 0_u32
          chunk_sum &+= mask.unsafe_shl(24_u32 &- r.to_u32)
          j += 1
        end
        total_sum &+= chunk_sum.to_u64
        outer += 128
      end
      z = total_sum.to_f64 * INV_POW2_24
    else
      # General exact 64-bit fixed-point path for r up to Q_BITS (52) and c_max (53).
      fixed_sum = 0_u64
      c_max = 0_u32
      max_rho = (Q_BITS + 1).to_u8
      i = 0
      while i < REGISTERS
        r = regs[i]
        c_max &+= (r == max_rho ? 1_u32 : 0_u32)
        mask = (r &- 1_u8) < Q_BITS.to_u8 ? 1_u64 : 0_u64
        shift = (Q_BITS.to_u8 &- r) & 63_u8
        fixed_sum &+= mask.unsafe_shl(shift)
        i += 1
      end
      z = fixed_sum.to_f64 * INV_POW2_Q
      if c_max > 0_u32
        z += m * ertl_tau(1.0 - c_max.to_f64 / m) * INV_POW2_Q
      end
    end

    if c_zero > 0_u32
      z += m * ertl_sigma(c_zero.to_f64 / m)
    end
    ALPHA_INF * m * m / z
  end

  protected def self.ertl_sigma(x : Float64) : Float64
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

  protected def self.ertl_tau(x : Float64) : Float64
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

  private def ertl_sigma(x : Float64) : Float64
    HyperLogLog.ertl_sigma(x)
  end

  private def ertl_tau(x : Float64) : Float64
    HyperLogLog.ertl_tau(x)
  end
end

require "./hyperloglog/sparse"
