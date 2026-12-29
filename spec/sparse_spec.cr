require "./spec_helper"

describe HyperLogLog::Sparse do
  it "starts sparse, tracks changed state, and promotes seamlessly to dense" do
    hll = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 64)
    hll.empty?.should be_true
    hll.sparse?.should be_true
    hll.dense?.should be_false
    hll.estimate.should eq 0.0

    hll.add("alpha").should be_true
    hll.add("alpha").should be_false
    hll.empty?.should be_false
    hll.sparse?.should be_true
    hll.estimate.should be_close(1.0, 0.2)

    200.times { |i| hll.add("item-#{i}") }
    hll.dense?.should be_true
    hll.sparse?.should be_false
    hll.estimate.should be_close(201.0, 15.0)
  end

  it "produces identical Ertl (2017) estimates across sparse and dense representations" do
    hll = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 1024)
    300.times { |i| hll.add("user-#{i}") }
    hll.sparse?.should be_true
    sparse_est = hll.estimate

    dense_copy = hll.dup
    dense_copy.promote_to_dense!
    dense_copy.dense?.should be_true
    dense_est = dense_copy.estimate

    sparse_est.should be_close(dense_est, 1e-9)
    (hll == dense_copy).should be_true
  end

  it "maintains high accuracy across medium and large cardinalities" do
    hll = HyperLogLog::Sparse.new(precision: 14)
    50_000_u64.times { |i| hll.add(i) }
    hll.dense?.should be_true
    rel_err = (hll.estimate - 50_000.0).abs / 50_000.0
    rel_err.should be < 0.03
  end

  it "merges sparse+sparse, sparse+dense, and dense+dense accurately" do
    a = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 1024)
    b = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 1024)
    50.times { |i| a.add("a-#{i}") }
    50.times { |i| b.add("b-#{i}") }

    a.merge(b)
    a.sparse?.should be_true
    a.estimate.should be_close(100.0, 10.0)

    c = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 64)
    500.times { |i| c.add("c-#{i}") }
    c.dense?.should be_true

    a.merge(c)
    a.dense?.should be_true
    a.estimate.should be_close(600.0, 35.0)

    wrong_p = HyperLogLog::Sparse.new(precision: 12)
    expect_raises(ArgumentError) { a.merge(wrong_p) }
  end

  it "round-trips both sparse and dense sketches through binary serialization" do
    sparse = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 512)
    40.times { |i| sparse.add("k-#{i}") }
    s_bytes = sparse.serialize
    s_bytes.size.should be < 200
    restored_s = HyperLogLog::Sparse.deserialize(s_bytes)
    restored_s.sparse?.should be_true
    restored_s.should eq sparse

    dense = HyperLogLog::Sparse.new(precision: 14, sparse_threshold: 32)
    200.times { |i| dense.add("d-#{i}") }
    d_bytes = dense.serialize
    restored_d = HyperLogLog::Sparse.deserialize(d_bytes)
    restored_d.dense?.should be_true
    restored_d.should eq dense

    expect_raises(HyperLogLog::Error) { HyperLogLog::Sparse.deserialize(Bytes[1, 2, 3]) }
  end

  it "supports clear and validates constructor parameters" do
    hll = HyperLogLog::Sparse.new(precision: 12, sparse_threshold: 16)
    100.times { |i| hll.add(i.to_i64) }
    hll.dense?.should be_true
    hll.clear
    hll.sparse?.should be_true
    hll.empty?.should be_true

    expect_raises(ArgumentError) { HyperLogLog::Sparse.new(precision: 3) }
    expect_raises(ArgumentError) { HyperLogLog::Sparse.new(precision: 17) }
    expect_raises(ArgumentError) { HyperLogLog::Sparse.new(sparse_threshold: -1) }
  end
end
