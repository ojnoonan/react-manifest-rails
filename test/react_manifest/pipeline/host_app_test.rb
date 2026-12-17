require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline/graph"
require "react_manifest/pipeline/roots"

# Smoke test against the real host app (read only). Skipped when HOST_APP_PATH is unset.
class PipelineHostAppTest < Minitest::Test
  include PipelineHarness

  P = ReactManifest::Pipeline

  def timed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - start]
  end

  def test_graph_build_is_fast_cold_and_near_free_warm_and_every_page_closure_resolves
    skip "host app not present" unless host_dir?("app/assets/javascripts")
    with_rails_root(HOST) do |config|
      P::Sources::CACHE.clear
      P::Vendor::CACHE.clear
      graph, cold = timed { P::Graph.build(config) }
      _, warm = timed { P::Graph.build(config) }
      report = "host graph: #{graph.files.size} files, cold #{(cold * 1000).round}ms, warm #{(warm * 1000).round}ms"
      puts report if ENV["PIPELINE_TIMINGS"]
      assert_operator cold, :<, 10 # 2.3 s on Ruby 3.4, 3.3 s on 3.0, V8's start included
      assert_operator warm, :<, 0.25

      roots = P::Roots.static(config)
      names = roots.values.flatten.uniq
      refute_empty names
      assert_empty graph.unresolved(names), "react_component names with no definition"
      roots.each_value { |page| assert_closed(graph, graph.closure(page), page) }
    end
  end

  # Every name a closed file uses that some file defines must have its definers in the closure.
  def assert_closed(graph, closure, roots)
    included = (closure[:app] + closure[:vendor]).to_set
    roots.each { |name| assert_includes included, graph.defined_in(name), name }
    included.each do |path|
      graph.files[path].usages.each do |name|
        definers = graph.duplicates.fetch(name) { [graph.defined_in(name)].compact }
        next if definers.empty?

        assert(definers.any? { |d| included.include?(d) }, "#{path} uses #{name} but no definer is in the closure")
      end
    end
  end
end
