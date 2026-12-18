require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/sources"

# Stat-keyed Sources cache, symlink handling and the lexical rewrites that ride on the analysis parse.
class PipelineSourcesCacheTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def test_unchanged_stat_is_not_read_and_a_moved_stat_reuses_the_analysis_of_unchanged_bytes
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/stat.js", "function statFn() { return 1; }\n")
      P::Sources.scan(config)
      first = P::Sources::CACHE[[path, false]]
      File.expects(:binread).never
      P::Sources.scan(config)
      File.unstub(:binread)

      File.utime(Time.now + 60, Time.now + 60, path)
      ReactManifest::AstExtractor.expects(:process_source).never
      P::Sources.scan(config)
      moved = P::Sources::CACHE[[path, false]]

      refute_equal first[:sig], moved[:sig]
      assert_same first[:analysis], moved[:analysis]
    end
  end

  def test_same_size_rewrite_with_a_new_mtime_is_re_read
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/stat.js", "function aaa() { return 1; }\n")
      P::Sources.scan(config)
      File.write(path, "function bbb() { return 1; }\n")
      File.utime(Time.now + 60, Time.now + 60, path)

      assert_equal ["bbb"], P::Sources.scan(config)[path].definitions
    end
  end

  def test_symlinked_file_is_keyed_by_its_realpath_and_a_broken_link_is_skipped
    with_pipeline_app do |dir, config|
      target = write(dir, "elsewhere/linked.js", "function linkedFn() { return 1; }\n")
      FileUtils.ln_s(target, File.join(dir, "app/assets/javascripts/lib/linked.js"))
      FileUtils.ln_s(File.join(dir, "nope.js"), File.join(dir, "app/assets/javascripts/lib/broken.js"))
      files = P::Sources.scan(config)

      assert_equal ["linkedFn"], files[target].definitions
      refute(files.keys.any? { |f| f.end_with?("lib/linked.js") || f.end_with?("lib/broken.js") })
    end
  end

  def test_code_comes_from_the_analysis_parse_once_and_only_for_the_digest_it_was_made_from
    with_pipeline_app do |dir, config|
      path = write(dir, "app/assets/javascripts/lib/lex.js", "const lexFn = 1;\n")
      imp = write(dir, "app/assets/javascripts/lib/imp.js", "import x from 'y';\n")
      files = P::Sources.scan(config)

      assert_nil P::Sources.take_code(path, "stale")
      assert_equal "var lexFn = 1;\n", P::Sources.take_code(path, files[path].digest)
      assert_nil P::Sources.take_code(path, files[path].digest), "taken once"
      assert_nil P::Sources.take_code(imp, files[imp].digest), "import-like: Transform raises with the position"
    end
  end
end
