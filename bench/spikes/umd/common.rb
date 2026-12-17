# Shared helpers for the UMD spike scripts. Rerun any script with:
#   bundle exec ruby bench/spikes/umd/<x>.rb
Encoding.default_external = Encoding::UTF_8
require "json"
require "open3"
require "zlib"
require "mini_racer"
require "fileutils"

module Umd
  ROOT    = File.expand_path("../../..", __dir__)
  HERE    = __dir__
  OUT     = File.join(HERE, "out")
  ESBUILD = File.join(ROOT, "lib/react_manifest/vendor/build/node_modules/@esbuild/darwin-arm64/bin/esbuild")
  NODE_MODULES = File.join(ROOT, "lib/react_manifest/vendor/build/node_modules")
  HOST    = ENV.fetch("HOST_APP_PATH", "").then { |p| p.empty? ? abort("set HOST_APP_PATH to the host app checkout") : p }
  VENDOR  = File.join(HOST, "public/vendor")
  APP_JS  = File.join(HOST, "app/assets/javascripts")
  REACT_RAILS = Dir[File.join(Gem.default_dir, "gems/react-rails-*")].max # not in the root bundle; installed via test/dummy
  SERVER_JS = File.join(REACT_RAILS, "lib/assets/react-source/production/react-server.js")
  CORPUS = %w[axios babel-standalone dayjs interact lodash material-ui minisearch react-dom
              react-draggable react regenerator-runtime turbolinks].freeze

  module_function

  def vendor(name) = File.read(File.join(VENDOR, "#{name}.js"), encoding: "UTF-8")
  def gz(s) = Zlib.gzip(s, level: 9).bytesize
  def kb(n) = format("%.1f KB", n / 1024.0)

  # Builds spike.js (acorn + acorn-jsx + analysis code) into out/spike.bundle.js with the repo's esbuild binary.
  def bundle
    FileUtils.mkdir_p(OUT)
    dest = File.join(OUT, "spike.bundle.js")
    src = File.join(HERE, "spike.js")
    return dest if File.exist?(dest) && File.mtime(dest) >= File.mtime(src)
    _o, e, st = Open3.capture3({ "NODE_PATH" => NODE_MODULES }, ESBUILD, src, "--bundle", "--format=iife",
                               "--global-name=Spike", "--outfile=#{dest}", "--log-level=warning")
    abort e unless st.success?
    dest
  end

  def spike_ctx
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(bundle))
    ctx
  end

  def median(a) = a.sort[a.size / 2]
end

module Umd
  # A fresh V8 context with React 18.2 + ReactDOMServer (react-rails react-server.js) and a ReactDOM shim:
  # the corpus has no server renderer, so MUI's `ReactDOM` external is a createPortal stub (SSR never mounts portals).
  def self.render_ctx
    ctx = MiniRacer::Context.new
    ctx.eval("var self=this, global=this;")
    ctx.eval(File.read(SERVER_JS, encoding: "UTF-8"))
    ctx.eval("var ReactDOM = { createPortal: function(c){ return c; }, flushSync: function(f){ return f(); }, version: React.version };")
    ctx
  end

  def self.run_cases(file, names, touched: false)
    ctx = render_ctx
    ctx.eval(File.read(file, encoding: "UTF-8"))
    ctx.eval(File.read(File.join(HERE, "cases.js")))
    r = JSON.parse(ctx.eval("JSON.stringify(runCases(MaterialUI, #{names.to_json}))"))
    touched ? r : r["out"]
  end
end
