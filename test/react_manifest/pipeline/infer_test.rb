# rubocop:disable Layout/LineLength -- view and JS snippets as strings
require "test_helper"
require_relative "../../fixtures/pipeline/_harness"
require "react_manifest/pipeline"

class PipelineInferTest < Minitest::Test
  include PipelineHarness

  Infer = ReactManifest::Pipeline::Infer
  P = ReactManifest::Pipeline

  def calls(dir, files)
    Infer.vendor_calls(File.realpath(dir), files.map { |f| File.join(File.realpath(dir), f) })
  end

  def test_vendor_calls_name_lazy_globals_from_views_and_erb
    with_pipeline_app do |dir, _config|
      write(dir, "app/views/layouts/x.html.erb", %(<%= react_vendor_tag "Babel" %>))
      write(dir, "app/assets/javascripts/p.js.erb", %(var U = "<%= react_vendor_path('XLSX') %>";))
      write(dir, "app/helpers/h.rb", "def x = react_vendor_path(:Chart)")

      found = calls(dir, %w[app/views/layouts/x.html.erb app/assets/javascripts/p.js.erb app/helpers/h.rb])

      assert_equal %w[Babel Chart XLSX], found.keys.sort
    end
  end

  def test_a_call_in_an_erb_html_or_ruby_comment_is_not_a_declaration
    with_pipeline_app do |dir, _config|
      write(dir, "app/views/a.html.erb", %(<%# react_vendor_tag "ErbComment" %>\n<!-- <%= react_vendor_tag "HtmlComment" %> -->))
      write(dir, "app/views/b.html.erb", %(<% # react_vendor_tag "RubyComment" %>\n<%= react_vendor_tag "Real" %> <%# x %>))
      write(dir, "app/helpers/h.rb", %(# react_vendor_path("RbComment")\ndef x = react_vendor_path("RbReal") # why\n))

      assert_equal %w[RbReal Real], calls(dir, %w[app/views/a.html.erb app/views/b.html.erb app/helpers/h.rb]).keys.sort
    end
  end

  def test_the_graph_treats_an_inferred_name_as_lazy_and_a_page_library_as_kept
    with_pipeline_app do |dir, config|
      write(dir, "public/vendor/lib_x.js", "window.LibX = {};")
      write(dir, "public/vendor/turbolinks.js", "window.Turbolinks = { start: function () {} };")
      config.lazy_vendor = %w[Other]
      graph = P::Graph.build(config, nil, lazy: %w[LibX])

      assert_equal %w[Other LibX], graph.lazy_names
      assert_equal %w[Turbolinks], graph.keep
      assert(graph.lazy_files.any? { |p| p.end_with?("lib_x.js") })
      refute(graph.closure([])[:vendor].any? { |p| p.end_with?("lib_x.js") }, "a lazy library never joins a page")
      assert(graph.closure([])[:vendor].any? { |p| p.end_with?("turbolinks.js") }, "a kept library is in every page")
    end
  end

  def test_shell_candidates_reads_a_file_once_whatever_the_number_of_names
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/many.jsx", (0...1500).map { |i| "function C#{i}() {\n#{"  y();\n" * 20}}\n" }.join)
      graph = P::Graph.build(config)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Infer.shell_candidates(graph, [])

      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.0
    end
  end

  def shell_names(config, rendered)
    Infer.shell_candidates(P::Graph.build(config), rendered)
  end

  def test_a_provider_that_reads_children_and_no_view_renders_is_a_shell_candidate
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/shell.jsx", "const Ctx = React.createContext(1);\nconst Frame = ({children}) => <Ctx.Provider value={1}>{children}</Ctx.Provider>;")

      assert_equal %w[Frame], shell_names(config, [])
      assert_empty shell_names(config, %w[Frame]), "a component a view renders is a page"
    end
  end

  def test_comments_and_plain_wrappers_are_not_shells
    with_pipeline_app do |dir, config|
      write(dir, "app/assets/javascripts/a.jsx", "// children .Provider\nconst Plain = ({children}) => <div>{children}</div>;")
      write(dir, "app/assets/javascripts/b.jsx", "const Ctx = React.createContext(1);\nconst Uses = () => <Ctx.Provider value={1}/>;")

      assert_empty shell_names(config, [])
    end
  end

  def test_unset_pipeline_is_native_only_without_sprockets_and_set_wins
    config = ReactManifest::Configuration.new
    P.instance_variable_set(:@native, nil)
    sprockets = Object.send(:remove_const, :Sprockets) if defined?(::Sprockets)

    assert P.native?(config), "no Sprockets loaded"
    config.pipeline = :sprockets

    refute P.native?(config)
    Object.const_set(:Sprockets, Module.new)
    config.pipeline = nil

    refute P.native?(config), "Sprockets loaded: the app keeps running as it did"
    config.pipeline = :native

    assert P.native?(config)
  ensure
    Object.send(:remove_const, :Sprockets) if defined?(::Sprockets)
    Object.const_set(:Sprockets, sprockets) if sprockets
  end
end
# rubocop:enable Layout/LineLength
