require "test_helper"
require "open3"
require_relative "../../fixtures/pipeline/_harness"

# Engine failure modes: racy stats, build identity, forked workers.
class PipelineEngineHardeningTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline
  A = ReactManifest::AstExtractor

  def test_an_edit_in_the_same_second_with_the_same_size_and_mtime_is_seen_after_a_restart
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/racy.js", "function racyA() {}\n")
      mtime = File.mtime(path)
      P::Sources.scan(config)
      P::Ledger.flush

      refute_includes File.read(P::Ledger.path), "racy.js" # stat younger than RACY: never persisted
      File.write(path, "function racyB() {}\n") # same size
      File.utime(mtime, mtime, path)
      P::Sources::CACHE.clear
      P::Ledger.reset!

      assert_equal ["racyB"], P::Sources.scan(config)[path].definitions
    end
  end

  def test_tree_does_not_trust_a_listing_taken_in_the_same_second_as_the_directory_change
    Dir.mktmpdir("rm_tree") do |dir|
      File.write(File.join(dir, "a.js"), "1")
      mtime = File.mtime(dir)
      P::Tree.files(dir)
      File.write(File.join(dir, "b.js"), "1")
      File.utime(mtime, mtime, dir) # a coarse clock: the directory stat did not move

      assert_includes P::Tree.files(dir), File.join(dir, "b.js")
    end
  end

  def test_backend_id_and_ledger_id_follow_the_bundle_bytes
    digest = Digest::SHA256.file(A::VENDOR_SCRIPT).hexdigest[0, 12]

    assert_equal digest, A.engine_digest
    assert_includes ReactManifest::Transform::Sucrase.new.id, digest
    assert_includes P::Ledger.engine_id, digest
  end

  # In a process of its own: mini_racer 0.9 to 0.16 crash the child on Linux when any V8 context is open at the fork,
  # and other tests leave theirs open.
  FORK_SCRIPT = <<~'RUBY'.freeze
    require "logger"
    require "react_manifest"
    A = ReactManifest::AstExtractor
    A.lower_source("const P = <i/>;\n", "/p.jsx") # the preload_app case: used before the fork
    pids = Array.new(3) do |w|
      fork do
        threads = Array.new(3) do
          Thread.new { Array.new(5) { |i| A.lower_source("const C#{w}#{i} = <b/>;\n", "/c.jsx")["success"] }.all? }
        end
        GC.start
        exit!(threads.all?(&:value) ? 0 : 3)
      end
    end
    deadline = Time.now + 20
    statuses = pids.map do |pid|
      status = nil
      status = Process.waitpid2(pid, Process::WNOHANG)&.last while status.nil? && Time.now < deadline && sleep(0.05)
      Process.kill("KILL", pid) && Process.wait(pid) unless status
      status&.exitstatus
    end
    parent = A.lower_source("const Q = <i/>;\n", "/q.jsx")["success"]
    puts "STATUS#{statuses.inspect} #{parent}"
  RUBY

  def test_forked_workers_build_their_own_context_instead_of_hanging_on_the_parents
    out, err, = Open3.capture3(RbConfig.ruby, "-I#{File.expand_path('../../../lib', __dir__)}", "-e", FORK_SCRIPT)

    assert_equal "[0, 0, 0] true", out[/^STATUS(.*)$/, 1], err.lines.first(5).join
  end

  def test_a_fork_waits_until_no_thread_is_inside_v8
    inside = Queue.new
    order = []
    thread = Thread.new do
      ReactManifest::V8_LOCK.synchronize do
        inside << 1
        sleep 0.2
        order << :v8_done
      end
    end
    inside.pop
    pid = fork { exit!(0) }
    order << :forked
    Process.wait(pid)
    thread.join

    assert_equal %i[v8_done forked], order
  end

  def test_a_planted_snapshot_file_cannot_crash_a_fresh_context
    Dir.mktmpdir("rm_snap") do |dir|
      with_rails_root(dir) do
        FileUtils.mkdir_p(File.join(dir, "tmp/cache/react_manifest_engine"))
        File.binwrite(File.join(dir, "tmp/cache/react_manifest_engine/#{'0' * 24}.snap"), "\0" * 4096)
        A.instance_variable_set(:@pid, nil) # as a new process would start

        assert A.lower_source("const S = <i/>;\n", "/s.jsx")["success"]
      end
    end
  end
end
