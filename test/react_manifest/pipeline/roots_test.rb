require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/roots"

class PipelineRootsTest < Minitest::Test
  include PipelineHarness

  Roots = ReactManifest::Pipeline::Roots

  def test_static_scans_erb_haml_slim_and_helpers
    with_pipeline_app do |_dir, config|
      roots = Roots.static(config)
      assert_equal %w[Panel UsersIndex], roots["users#index"]
      assert_equal %w[UsersShow], roots["users#show"]
      assert_equal %w[Button], roots["users#*"], "a partial belongs to every action of its controller"
      assert_equal %w[Mixed], roots["shared#page"]
      assert_equal %w[Packed Toast], roots["*"], "layouts and helpers apply to every page"
    end
  end

  def test_record_dedupes_and_recorded_unions
    with_pipeline_app do |_dir, config|
      assert_equal({}, Roots.recorded(config))
      Roots.record!(config, "users#index", %w[B A])
      Roots.record!(config, "users#index", %w[A B])
      Roots.record!(config, "users#index", %w[A])
      Roots.record!(config, "users#index", %w[C])
      Roots.record!(config, "tasks#index", %w[T])
      assert_equal 3, File.readlines(Roots.record_path(config)).size
      assert_equal({ "users#index" => %w[A B C], "tasks#index" => %w[T] }, Roots.recorded(config))
    end
  end

  def test_recorded_skips_corrupt_lines
    with_pipeline_app do |_dir, config|
      Roots.record!(config, "a#b", %w[X])
      File.open(Roots.record_path(config), "a") { |f| f.puts "{not json" }
      assert_equal({ "a#b" => %w[X] }, Roots.recorded(config))
    end
  end
end
