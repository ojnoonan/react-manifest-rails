# rubocop:disable Style/DocumentDynamicEvalDefinition
# Shared by test/react_manifest/transform_test.rb and the pipeline engine tests.
require "json"
require "mini_racer"
$LOAD_PATH.unshift File.expand_path("../../../lib", __dir__) unless $LOAD_PATH.include?(File.expand_path(
                                                                                          "../../../lib", __dir__
                                                                                        ))
require "react_manifest/transform"

module TransformHarness
  HOST_APP_PATH = ENV.fetch("HOST_APP_PATH", "") # empty skips the host corpus
  HOST_JS_ROOT = (File.join(HOST_APP_PATH, "app/assets/javascripts") unless HOST_APP_PATH.empty?)
  FIXTURES = File.expand_path(__dir__)

  module_function

  def gem_dir(name)
    Gem.path.flat_map { |p| Dir.glob(File.join(p, "gems", "#{name}-*")) }.max
  end

  def react_source
    dir = gem_dir("react-rails")
    dir && File.join(dir, "lib/assets/react-source/production/react-server.js")
  end

  # react-rails' own transformer: Babel 5 with its default options, run in mini_racer.
  # Equivalent to React::JSX.transform, which needs the whole Rails stack to load.
  module Babel5
    OPTIONS = { "blacklist" => ["spec.functionName", "validation.react", "strict"], "ast" => false }.freeze

    module_function

    def available?
      !TransformHarness.gem_dir("babel-source").nil?
    end

    def context
      @context ||= MiniRacer::Context.new.tap do |c|
        c.eval("var self = this; #{File.read(File.join(TransformHarness.gem_dir('babel-source'), 'lib/babel.js'))}")
        c.eval("function transform(code, options) { return babel.transform(code, options); }")
      end
    end

    def transform(code)
      context.call("transform", code, OPTIONS)["code"]
    end
  end

  def fixture_paths
    Dir.glob(File.join(FIXTURES, "*")).reject { |f| f.end_with?(".rb") }.sort
  end

  def render_spec(source)
    m = source.match(%r{^// render: (\w+) (\{.*\})}) or return nil
    [m[1], m[2]]
  end

  def new_react_context
    MiniRacer::Context.new.tap do |c|
      c.eval("var global = this, self = this, window = this;")
      c.eval(File.read(react_source))
    end
  end

  def global_names(ctx)
    ctx.eval("JSON.stringify(Object.getOwnPropertyNames(globalThis))").then { |j| JSON.parse(j) }
  end

  # => [html or nil, new global names]
  def evaluate(code, component = nil, props = "{}")
    ctx = new_react_context
    before = global_names(ctx)
    ctx.eval(code)
    if component
      html = ctx.eval("ReactDOMServer.renderToStaticMarkup(React.createElement(window.#{component}, #{props}))")
    end
    [html, (global_names(ctx) - before).sort]
  end

  def host_files
    return [] unless HOST_JS_ROOT

    Dir.glob(File.join(HOST_JS_ROOT, "**/*.{js,jsx,es6,es}")).reject { |f| f.include?("/ux_manifests/") }.sort
  end
end
# rubocop:enable Style/DocumentDynamicEvalDefinition
