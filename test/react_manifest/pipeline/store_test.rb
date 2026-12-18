require "test_helper"

class PipelineStoreTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rm_store")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_miss_runs_the_block_and_hit_does_not
    store = ReactManifest::Pipeline::Store.new(@dir)
    calls = 0
    2.times { assert_equal "code", store.fetch_file("d1", "sucrase@1", "jsx") { (calls += 1) && "code" } }

    assert_equal 1, calls
  end

  def test_a_new_store_on_the_same_dir_is_a_restart_and_transforms_nothing
    ReactManifest::Pipeline::Store.new(@dir).fetch_file("d1", "b") { "code" }

    assert_equal "code", ReactManifest::Pipeline::Store.new(@dir).fetch_file("d1", "b") { flunk "transformed again" }
  end

  def test_key_covers_digest_and_backend_id
    store = ReactManifest::Pipeline::Store.new(@dir)
    store.fetch_file("d1", "b1") { "one" }

    assert_equal "two", store.fetch_file("d1", "b2") { "two" }
    assert_equal "three", store.fetch_file("d2", "b1") { "three" }
  end

  def test_bundles_round_trip_and_leave_no_temp_files
    store = ReactManifest::Pipeline::Store.new(@dir)
    store.fetch_bundle("page", "abc") { "bundle" }

    assert_equal "bundle", ReactManifest::Pipeline::Store.new(@dir).read_bundle("page", "abc")
    assert_nil store.read_bundle("page", "missing")
    assert_empty Dir.glob(File.join(@dir, "**/*.tmp"))
  end

  def store(dir = @dir) = ReactManifest::Pipeline::Store.new(dir)

  def hit?(dir, key) = catch(:miss) { store(dir).fetch_file(key) { throw :miss } }

  def test_a_flipped_value_byte_loses_only_that_record_and_survives_a_later_write
    s = store
    10.times { |i| s.fetch_file("k#{i}") { "value-#{i}-#{'x' * 50}" } }
    data = File.binread(File.join(@dir, "file.pack"))
    record = 44 + "value-0-".size + 50
    data.setbyte((3 * record) + 44 + 2, data.getbyte((3 * record) + 46) ^ 1)
    File.binwrite(File.join(@dir, "file.pack"), data)

    store.fetch_file("new") { "n" }

    assert_equal(9, (0...10).count { |i| hit?(@dir, "k#{i}") })
    refute hit?(@dir, "k3")
    assert hit?(@dir, "new")
  end

  def test_a_stale_writer_does_not_truncate_a_pack_another_process_rebuilt
    pack = File.join(@dir, "file.pack")
    a = store
    3.times { |i| a.fetch_file("a#{i}") { "A#{i}" * 20 } }
    File.delete(pack)
    b = store
    8.times { |i| b.fetch_file("b#{i}") { "B#{i}" * 40 } }

    a.fetch_file("a_new") { "ANEW" }

    assert_equal(8, (0...8).count { |i| hit?(@dir, "b#{i}") })
    assert hit?(@dir, "a_new")
  end

  def test_a_wipe_in_place_is_noticed_even_when_the_rebuild_is_larger
    a = store
    a.fetch_file("a") { "A" * 20 }
    File.truncate(File.join(@dir, "file.pack"), 0)
    8.times { |i| store.fetch_file("b#{i}") { "B#{i}" * 40 } }

    a.fetch_file("a2") { "A2" }

    assert_equal(8, (0...8).count { |i| hit?(@dir, "b#{i}") })
  end

  def test_a_torn_tail_is_never_served_and_is_truncated_by_the_next_writer
    store.fetch_file("a") { "AAAA" }
    pack = File.join(@dir, "file.pack")
    File.open(pack, "ab") { |f| f.write("RMP1\0\0\1\0") }

    store.fetch_file("b") { "BBBB" }

    assert hit?(@dir, "a")
    assert hit?(@dir, "b")
  end

  def test_a_cache_dir_that_cannot_be_written_still_serves_the_bundle_from_memory
    dir = File.join(@dir, "ro")
    FileUtils.mkdir_p(dir)
    File.chmod(0o555, dir)
    store = ReactManifest::Pipeline::Store.new(dir)

    assert_equal "bundle", store.fetch_bundle("page", "abc") { "bundle" }
    assert_equal "bundle", store.fetch_bundle("page", "abc") { flunk "rebuilt" }
  ensure
    File.chmod(0o755, dir)
  end

  def test_the_bundle_dir_keeps_the_newest_files_only
    store = ReactManifest::Pipeline::Store.new(@dir)
    limit = ReactManifest::Pipeline::Store::BUNDLE_LIMIT
    (limit + 5).times { |i| store.fetch_bundle("page", format("%016x", i)) { "b#{i}" } }

    assert_equal limit, Dir.children(File.join(@dir, "bundle")).size
    newest = format("%016x", limit + 4)

    assert_equal "b#{limit + 4}", ReactManifest::Pipeline::Store.new(@dir).read_bundle("page", newest)
  end

  # A batch belongs to the thread that opened it: another request's thread neither writes into it nor ends it.
  def test_a_batch_is_per_thread
    store = ReactManifest::Pipeline::Store.new(@dir)
    inside = Queue.new
    done = Queue.new
    batching = Thread.new do
      store.batch do
        inside << true
        done.pop
      end
    end
    inside.pop
    store.fetch_file("other-thread") { "v" }

    assert hit?(@dir, "other-thread"), "written at once, not left in the other thread's open batch"
  ensure
    done << true
    batching.join
  end
end
