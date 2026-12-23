require "./spec_helper"

describe HyperLogLog do
  it "exposes version, error type, and constants" do
    HyperLogLog::VERSION.should eq("0.1.0")
    HyperLogLog::PRECISION.should eq(12)
    HyperLogLog::REGISTERS.should eq(4096)
    HyperLogLog::Q_BITS.should eq(52)

    err = HyperLogLog::Error.new("invalid state")
    err.should be_a(Exception)
    err.message.should eq("invalid state")
  end

  it "starts empty with estimate 0.0" do
    hll = HyperLogLog.new
    hll.empty?.should be_true
    hll.estimate.should eq(0.0)
    hll.registers.size.should eq(HyperLogLog::REGISTERS)
  end

  it "accurately estimates small cardinalities (linear counting regime: 10..1k)" do
    [10, 50, 200, 1_000].each do |n|
      hll = HyperLogLog.new
      n.times { |i| hll.add(i.to_i64) }
      hll.empty?.should be_false
      est = hll.estimate
      rel_err = (est - n.to_f64).abs / n.to_f64
      rel_err.should be < 0.08
    end
  end

  it "accurately estimates medium and large cardinalities (10k..1M)" do
    [10_000, 100_000, 1_000_000].each do |n|
      hll = HyperLogLog.new
      n.times { |i| hll.add(i.to_u64) }
      est = hll.estimate
      rel_err = (est - n.to_f64).abs / n.to_f64
      # p = 12 => RSE ~= 1.625%; 3-sigma ~= 4.9%
      rel_err.should be < 0.05
    end
  end

  it "is invariant to duplicate insertions" do
    hll = HyperLogLog.new
    20.times do
      500.times { |i| hll.add("user-#{i}") }
    end
    rel_err = (hll.estimate - 500.0).abs / 500.0
    rel_err.should be < 0.06

    single = HyperLogLog.new
    500.times { |i| single.add("user-#{i}") }
    hll.should eq(single)
    hll.estimate.should eq(single.estimate)
  end

  it "supports all value overloads and clear/dup" do
    hll = HyperLogLog.new
    hll.add("hello")
    hll.add(Bytes[1_u8, 2_u8, 3_u8])
    hll.add(-42_i64)
    hll.add(42_u64)
    hll.add(3.14159_f64)
    hll.add(true)
    hll.add(false)
    hll.add_hash(0xDEADBEEFCAFEBABE_u64)

    hll.estimate.should be_close(8.0, 2.0)

    copy = hll.dup
    copy.should eq(hll)
    copy.clear
    copy.empty?.should be_true
    copy.estimate.should eq(0.0)
    hll.empty?.should be_false
  end

  it "produces byte-for-byte identical registers for scalar fast paths and raw little-endian bytes" do
    buf = Bytes.new(8)

    # Int64
    h_fast = HyperLogLog.new
    h_bytes = HyperLogLog.new
    [Int64::MIN, -1_i64, 0_i64, 1_i64, 42_i64, Int64::MAX].each do |v|
      h_fast.add(v)
      IO::ByteFormat::LittleEndian.encode(v, buf)
      h_bytes.add(buf)
    end
    h_fast.should eq(h_bytes)

    # UInt64
    h_fast.clear
    h_bytes.clear
    [0_u64, 1_u64, 42_u64, 0x0123_4567_89AB_CDEF_u64, UInt64::MAX].each do |v|
      h_fast.add(v)
      IO::ByteFormat::LittleEndian.encode(v, buf)
      h_bytes.add(buf)
    end
    h_fast.should eq(h_bytes)

    # Float64
    h_fast.clear
    h_bytes.clear
    [-0.0_f64, 0.0_f64, 1.5_f64, -3.141592653589793_f64, Float64::MAX, Float64::INFINITY].each do |v|
      h_fast.add(v)
      IO::ByteFormat::LittleEndian.encode(v, buf)
      h_bytes.add(buf)
    end
    h_fast.should eq(h_bytes)
  end

  it "satisfies merge associativity, commutativity, idempotence, and exact partition equivalence" do
    a = HyperLogLog.new
    b = HyperLogLog.new
    c = HyperLogLog.new
    whole = HyperLogLog.new

    (0...5_000).each do |i|
      key = "key-#{i}"
      whole.add(key)
      case i % 3
      when 0 then a.add(key)
      when 1 then b.add(key)
      else        c.add(key)
      end
    end

    # Commutativity: a ∪ b == b ∪ a
    ab = a.dup.merge(b)
    ba = b.dup.merge(a)
    ab.should eq(ba)

    # Associativity: (a ∪ b) ∪ c == a ∪ (b ∪ c)
    left = a.dup.merge(b).merge(c)
    right = a.dup.merge(b.dup.merge(c))
    left.should eq(right)

    # Exact equivalence to single-pass sketch
    left.should eq(whole)
    left.estimate.should eq(whole.estimate)

    # Idempotence: a ∪ a == a
    a.dup.merge(a).should eq(a)
  end

  it "handles extreme hash values (rho = 1 and rho = Q_BITS + 1)" do
    hll = HyperLogLog.new
    hll.add_hash(0_u64) # idx = 0, rho = 53 (Q_BITS + 1)
    hll.registers[0].should eq((HyperLogLog::Q_BITS + 1).to_u8)
    hll.estimate.should be > 0.0

    hll.add_hash(UInt64::MAX) # idx = 4095, rho = 1
    hll.registers[HyperLogLog::REGISTERS - 1].should eq(1_u8)
    hll.estimate.should be_close(2.0, 1.0)
  end

  it "round-trips through binary serialization and merge_registers" do
    hll = HyperLogLog.new
    2_500.times { |i| hll.add("item-#{i}") }

    raw = hll.serialize
    raw.size.should eq(HyperLogLog::REGISTERS)

    restored = HyperLogLog.deserialize(raw)
    restored.should eq(hll)
    restored.estimate.should eq(hll.estimate)

    # Mutating restored does not affect original
    restored.add("brand-new-element")
    target = HyperLogLog.new
    target.merge_registers(raw)
    target.should eq(hll)
  end

  it "rejects malformed inputs and invalid register lengths" do
    expect_raises(ArgumentError) { HyperLogLog.new(Bytes.empty) }
    expect_raises(ArgumentError) { HyperLogLog.new(Bytes.new(10)) }
    expect_raises(ArgumentError) { HyperLogLog.new(Bytes.new(4097)) }

    expect_raises(ArgumentError) { HyperLogLog.deserialize(Bytes.empty) }
    expect_raises(ArgumentError) { HyperLogLog.deserialize(Bytes.new(100)) }
    expect_raises(ArgumentError) { HyperLogLog.deserialize(Bytes.new(4095)) }
    expect_raises(ArgumentError) { HyperLogLog.deserialize(Bytes.new(4097)) }

    expect_raises(ArgumentError) { HyperLogLog.new.merge_registers(Bytes.empty) }
    expect_raises(ArgumentError) { HyperLogLog.new.merge_registers(Bytes.new(4095)) }
    expect_raises(ArgumentError) { HyperLogLog.new.merge_registers(Bytes.new(4097)) }
  end
end
