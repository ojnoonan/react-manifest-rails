require "fileutils"
require "tmpdir"

# Copies test/fixtures/pipeline/{app,public} into a temp Rails.root and yields a configuration pointing at it.
module PipelineHarness
  FIXTURES = File.expand_path(__dir__)
  HOST = ENV.fetch("HOST_APP_PATH", "") # the host app checkout; empty skips every test that reads it

  def host_dir?(rel)
    !HOST.empty? && File.directory?(File.join(HOST, rel))
  end

  def with_pipeline_app
    Dir.mktmpdir("react_manifest_pipeline") do |dir|
      %w[app public].each { |d| FileUtils.cp_r(File.join(FIXTURES, d), dir) }
      with_rails_root(dir) { |config| yield dir, config }
    end
  end

  def with_rails_root(dir)
    Rails.root = dir
    ReactManifest.reset!
    ledger = ReactManifest::Pipeline::Ledger
    ledger.stubs(:path).returns(nil) if dir == HOST # the host app is read only, its tmp/cache included
    yield ReactManifest.configuration
  ensure
    ledger.reset! if dir == HOST # nothing left for the at_exit write
  end

  def write(dir, rel, content)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.realpath(path)
  end

  def fx(rel)
    File.join(FIXTURES, rel)
  end
end
