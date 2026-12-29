class HyperLogLog
  # Adaptive sparse-to-dense HyperLogLog cardinality estimator with configurable
  # precision (`p` in `4..16`, default `14` => 16,384 registers, ~0.81% std error),
  # using XXH64 hashing and the Ertl (2017) unbiased estimator in both modes.
  #
  # Starts with a compact sparse register map so thousands of low-cardinality
  # per-entity sketches consume tens of bytes each instead of 16 KiB, and
  # transparently promotes to a dense register slice once distinct registers
  # exceed `sparse_threshold`.
  #
  # Wire format (`#serialize` / `.deserialize`):
  # `[magic:"HLS1"][precision:u8][mode:u8 (0=sparse, 1=dense)][sparse_threshold:u32 LE]`
  # - Sparse (`mode = 0`): `[count:u32 LE]` + `count` records of `[idx:u16 LE][rho:u8]`
  # - Dense (`mode = 1`): `[registers: 1 << precision bytes]`
  #
  # ```
  # hll = HyperLogLog::Sparse.new # p = 14, sparse until 1,024 active registers
  # hll.add("user-1")             # => true
  # hll.sparse?                   # => true
  # hll.estimate                  # => ~1.0
  # ```
  class Sparse
    MIN_PRECISION            =    4
    MAX_PRECISION            =   16
    DEFAULT_PRECISION        =   14
    DEFAULT_SPARSE_THRESHOLD = 1024

    MAGIC       = "HLS1".to_slice
    HEADER_SIZE =   10 # 4 (magic) + 1 (precision) + 1 (mode) + 4 (sparse_threshold)
    MODE_SPARSE = 0_u8
    MODE_DENSE  = 1_u8

    private INV_POW2_24 = 2.0 ** -24

    getter precision : Int32
    getter num_registers : Int32
    getter sparse_threshold : Int32

    @q_bits : Int32
    @inv_pow2_q : Float64
    @sparse : Hash(UInt16, UInt8)?
    @dense : Slice(UInt8)?

    # Creates a new adaptive sparse-to-dense HyperLogLog sketch.
    def initialize(
      @precision : Int32 = DEFAULT_PRECISION,
      @sparse_threshold : Int32 = DEFAULT_SPARSE_THRESHOLD,
    )
      unless MIN_PRECISION <= @precision <= MAX_PRECISION
        raise ArgumentError.new("precision must be in #{MIN_PRECISION}..#{MAX_PRECISION}, got #{@precision}")
      end
      raise ArgumentError.new("sparse_threshold must be >= 0") if @sparse_threshold < 0

      @num_registers = 1 << @precision
      @q_bits = 64 - @precision
      @inv_pow2_q = 2.0 ** -@q_bits

      if @sparse_threshold == 0
        @sparse = nil
        @dense = Slice(UInt8).new(@num_registers, 0_u8)
      else
        @sparse = Hash(UInt16, UInt8).new
        @dense = nil
      end
    end

    # :nodoc:
    protected def initialize(
      @precision : Int32,
      @sparse_threshold : Int32,
      @sparse : Hash(UInt16, UInt8)?,
      @dense : Slice(UInt8)?,
    )
      @num_registers = 1 << @precision
      @q_bits = 64 - @precision
      @inv_pow2_q = 2.0 ** -@q_bits
    end

    # Returns `true` while the sketch is stored in compact sparse mode.
    def sparse? : Bool
      !@sparse.nil?
    end

    # Returns `true` once the sketch has promoted to a dense register buffer.
    def dense? : Bool
      !@dense.nil?
    end

    # Underlying sparse register map, or `nil` if in dense mode.
    def sparse_registers : Hash(UInt16, UInt8)?
      @sparse
    end

    # Underlying dense register slice, or `nil` if in sparse mode.
    def dense_registers : Slice(UInt8)?
      @dense
    end

    # Approximate memory footprint of the active register storage in bytes.
    def byte_size : Int64
      if d = @dense
        d.size.to_i64
      elsif s = @sparse
        s.size.to_i64 * 12_i64
      else
        0_i64
      end
    end

    # Updates the sketch from a pre-computed 64-bit *hash*.
    # Returns `true` if the target register value increased.
    @[AlwaysInline]
    def add_hash(hash : UInt64) : Bool
      idx = (hash >> @q_bits).to_u16!
      w = (hash << @precision) | (1_u64 << (@precision - 1))
      rho = (w.leading_zeros_count + 1).to_u8!
      set_register(idx, rho)
    end

    # Hashes *bytes* with XXH64 and inserts into the sketch.
    # Returns `true` if the internal register state changed.
    @[AlwaysInline]
    def add(bytes : Bytes) : Bool
      add_hash(XXHash.hash64(bytes))
    end

    # Hashes UTF-8 string *value* with XXH64 and inserts into the sketch.
    @[AlwaysInline]
    def add(value : String) : Bool
      add_hash(XXHash.hash64(value))
    end

    # Hashes *value* (little-endian two's complement) with XXH64 and inserts.
    @[AlwaysInline]
    def add(value : Int64) : Bool
      add_hash(XXHash::XXHash64.hash_u64(value.to_u64!))
    end

    # Hashes *value* (little-endian) with XXH64 and inserts.
    @[AlwaysInline]
    def add(value : UInt64) : Bool
      add_hash(XXHash::XXHash64.hash_u64(value))
    end

    # Hashes *value* (IEEE-754 little-endian bit pattern) with XXH64 and inserts.
    @[AlwaysInline]
    def add(value : Float64) : Bool
      add_hash(XXHash::XXHash64.hash_u64(value.unsafe_as(UInt64)))
    end

    # Hashes boolean *value* (`1_u8` or `0_u8`) with XXH64 and inserts.
    def add(value : Bool) : Bool
      v = value ? 1_u8 : 0_u8
      add(Bytes.new(pointerof(v), 1))
    end

    # Merges *other* into `self` in-place via element-wise register maximum.
    # Preserves sparse mode when both sketches are sparse and stay under `sparse_threshold`.
    def merge(other : Sparse) : self
      unless @precision == other.precision
        raise ArgumentError.new("Cannot merge HyperLogLog::Sparse(p=#{other.precision}) into HyperLogLog::Sparse(p=#{@precision})")
      end
      return self if same?(other)

      if other_dense = other.dense_registers
        promote_to_dense!
        dst = @dense.not_nil!.to_unsafe
        src = other_dense.to_unsafe
        n = @num_registers
        i = 0
        while i < n
          dv = dst[i]
          ov = src[i]
          dst[i] = ov if ov > dv
          i &+= 1
        end
      elsif other_sparse = other.sparse_registers
        other_sparse.each do |idx, val|
          set_register(idx, val)
        end
      end
      self
    end

    # Resets the sketch back to empty (returning to sparse mode if `sparse_threshold > 0`).
    def clear : Nil
      if @sparse_threshold == 0
        if d = @dense
          Intrinsics.memset(d.to_unsafe.as(Void*), 0_u8, @num_registers.to_u64, false)
        else
          @dense = Slice(UInt8).new(@num_registers, 0_u8)
        end
        @sparse = nil
      else
        @dense = nil
        if s = @sparse
          s.clear
        else
          @sparse = Hash(UInt16, UInt8).new
        end
      end
    end

    # Returns `true` if no non-zero registers are set.
    def empty? : Bool
      if s = @sparse
        s.empty?
      elsif d = @dense
        ptr = d.to_unsafe
        n = @num_registers
        i = 0
        while i + 8 <= n
          w = uninitialized UInt64
          Intrinsics.memcpy(pointerof(w).as(Void*), (ptr + i).as(Void*), 8_u64, false)
          return false if w != 0_u64
          i += 8
        end
        while i < n
          return false if ptr[i] != 0_u8
          i += 1
        end
        true
      else
        true
      end
    end

    # Returns a deep copy of this sketch.
    def dup : Sparse
      if d = @dense
        buf = Pointer(UInt8).malloc(@num_registers)
        Intrinsics.memcpy(buf.as(Void*), d.to_unsafe.as(Void*), @num_registers.to_u64, false)
        Sparse.new(@precision, @sparse_threshold, nil, Bytes.new(buf, @num_registers))
      else
        Sparse.new(@precision, @sparse_threshold, @sparse.not_nil!.dup, nil)
      end
    end

    # Returns `true` if *other* has identical precision and logical register values
    # (even if one is sparse and the other is dense).
    def ==(other : Sparse) : Bool
      return false unless @precision == other.precision
      if (d1 = @dense) && (d2 = other.dense_registers)
        return d1 == d2
      elsif (s1 = @sparse) && (s2 = other.sparse_registers)
        return s1 == s2
      end

      # Compare sparse against dense logically
      @num_registers.times do |i|
        v1 = (d = @dense) ? d[i] : (@sparse.not_nil![i.to_u16]? || 0_u8)
        v2 = (od = other.dense_registers) ? od[i] : (other.sparse_registers.not_nil![i.to_u16]? || 0_u8)
        return false unless v1 == v2
      end
      true
    end

    # Estimates distinct cardinality using the Ertl (2017) unbiased estimator.
    # Produces identical results across sparse and dense representations.
    def estimate : Float64
      m = @num_registers.to_f64
      max_rho = (@q_bits + 1).to_u8

      if s = @sparse
        return 0.0 if s.empty?
        c_zero = (@num_registers - s.size).to_u32
        c_max = 0_u32
        fixed_sum = 0_u64
        q_u8 = @q_bits.to_u8
        s.each_value do |r|
          if r == max_rho
            c_max &+= 1_u32
          elsif r > 0_u8 && r <= q_u8
            fixed_sum &+= 1_u64.unsafe_shl((q_u8 &- r).to_u64)
          end
        end

        z = fixed_sum.to_f64 * @inv_pow2_q
        if c_max > 0_u32
          z += m * HyperLogLog.ertl_tau(1.0 - c_max.to_f64 / m) * @inv_pow2_q
        end
        if c_zero > 0_u32
          z += m * HyperLogLog.ertl_sigma(c_zero.to_f64 / m)
        end
        return HyperLogLog::ALPHA_INF * m * m / z
      end

      regs = @dense.not_nil!.to_unsafe
      n = @num_registers

      c_zero = 0_u32
      max_r = 0_u8
      if n >= 128
        outer = 0
        while outer < n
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
      else
        i = 0
        while i < n
          r = regs[i]
          c_zero &+= (r == 0_u8 ? 1_u32 : 0_u32)
          max_r = r if r > max_r
          i += 1
        end
      end

      return 0.0 if c_zero == n.to_u32

      if max_r <= 24_u8 && n >= 128
        total_sum = 0_u64
        outer = 0
        while outer < n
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
        fixed_sum = 0_u64
        c_max = 0_u32
        q_u8 = @q_bits.to_u8
        i = 0
        while i < n
          r = regs[i]
          c_max &+= (r == max_rho ? 1_u32 : 0_u32)
          mask = (r &- 1_u8) < q_u8 ? 1_u64 : 0_u64
          shift = (q_u8 &- r) & 63_u8
          fixed_sum &+= mask.unsafe_shl(shift)
          i += 1
        end
        z = fixed_sum.to_f64 * @inv_pow2_q
        if c_max > 0_u32
          z += m * HyperLogLog.ertl_tau(1.0 - c_max.to_f64 / m) * @inv_pow2_q
        end
      end

      if c_zero > 0_u32
        z += m * HyperLogLog.ertl_sigma(c_zero.to_f64 / m)
      end
      HyperLogLog::ALPHA_INF * m * m / z
    end

    # Serializes the sketch in framed `"HLS1"` format (compact in sparse mode, raw registers in dense mode).
    def serialize : Bytes
      if d = @dense
        buf = Bytes.new(HEADER_SIZE + @num_registers)
        MAGIC.copy_to(buf)
        buf[4] = @precision.to_u8
        buf[5] = MODE_DENSE
        IO::ByteFormat::LittleEndian.encode(@sparse_threshold.to_u32, buf[6, 4])
        d.copy_to(buf + HEADER_SIZE)
        buf
      else
        s = @sparse.not_nil!
        buf = Bytes.new(HEADER_SIZE + 4 + s.size * 3)
        MAGIC.copy_to(buf)
        buf[4] = @precision.to_u8
        buf[5] = MODE_SPARSE
        IO::ByteFormat::LittleEndian.encode(@sparse_threshold.to_u32, buf[6, 4])
        IO::ByteFormat::LittleEndian.encode(s.size.to_u32, buf[HEADER_SIZE, 4])
        pos = HEADER_SIZE + 4
        s.each do |idx, rho|
          IO::ByteFormat::LittleEndian.encode(idx, buf[pos, 2])
          buf[pos + 2] = rho
          pos += 3
        end
        buf
      end
    end

    # Deserializes a sketch from bytes produced by `#serialize`.
    def self.deserialize(bytes : Bytes) : Sparse
      if bytes.size < HEADER_SIZE
        raise Error.new("Truncated HyperLogLog::Sparse header: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
      end
      unless bytes[0, 4] == MAGIC
        raise Error.new("Invalid HyperLogLog::Sparse magic header")
      end

      precision = bytes[4].to_i32
      unless MIN_PRECISION <= precision <= MAX_PRECISION
        raise Error.new("Invalid HyperLogLog::Sparse precision: #{precision}")
      end
      mode = bytes[5]
      threshold = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[6, 4]).to_i32
      num_registers = 1 << precision

      case mode
      when MODE_DENSE
        expected = HEADER_SIZE + num_registers
        unless bytes.size == expected
          raise Error.new("Invalid HyperLogLog::Sparse dense payload length: expected #{expected}, got #{bytes.size}")
        end
        buf = Pointer(UInt8).malloc(num_registers)
        Intrinsics.memcpy(buf.as(Void*), (bytes.to_unsafe + HEADER_SIZE).as(Void*), num_registers.to_u64, false)
        new(precision, threshold, nil, Bytes.new(buf, num_registers))
      when MODE_SPARSE
        if bytes.size < HEADER_SIZE + 4
          raise Error.new("Truncated HyperLogLog::Sparse sparse count")
        end
        count = IO::ByteFormat::LittleEndian.decode(UInt32, bytes[HEADER_SIZE, 4]).to_i32
        expected = HEADER_SIZE + 4 + count * 3
        unless bytes.size == expected
          raise Error.new("Invalid HyperLogLog::Sparse sparse payload length: expected #{expected}, got #{bytes.size}")
        end
        sparse = Hash(UInt16, UInt8).new(initial_capacity: count)
        pos = HEADER_SIZE + 4
        count.times do
          idx = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[pos, 2])
          rho = bytes[pos + 2]
          if idx.to_i32 >= num_registers
            raise Error.new("Out-of-range HyperLogLog::Sparse register index #{idx}")
          end
          sparse[idx] = rho if rho > 0_u8
          pos += 3
        end
        new(precision, threshold, sparse, nil)
      else
        raise Error.new("Unknown HyperLogLog::Sparse mode: #{mode}")
      end
    end

    # Promotes the sketch from sparse to dense mode if currently sparse.
    def promote_to_dense! : Nil
      return if @dense
      regs = Slice(UInt8).new(@num_registers, 0_u8)
      if s = @sparse
        s.each { |idx, val| regs[idx] = val }
      end
      @dense = regs
      @sparse = nil
    end

    @[AlwaysInline]
    private def set_register(idx : UInt16, rho : UInt8) : Bool
      if d = @dense
        ptr = d.to_unsafe
        if rho > ptr[idx]
          ptr[idx] = rho
          return true
        end
        false
      else
        s = @sparse.not_nil!
        existing = s[idx]? || 0_u8
        return false unless rho > existing
        s[idx] = rho
        promote_to_dense! if s.size >= @sparse_threshold
        true
      end
    end
  end
end
