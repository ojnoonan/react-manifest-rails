require "test_helper"
require_relative "../fixtures/transform/_harness"

class TransformTest < Minitest::Test
  H = TransformHarness
  T = ReactManifest::Transform

  # Babel 5 (react-rails' transformer) cannot parse these; they are left out of the Babel 5 comparison.
  BABEL5_UNSUPPORTED = %w[class_fields optional_nullish fragments].freeze
  # Babel 5 compiles exports to CommonJS, which has no `exports` object in a browser global scope.
  BABEL5_NOT_COMPARABLE = %w[export_forms].freeze
  EXPECTED_ERRORS = { "syntax_error.jsx" => /:3:/, "import_error.js" => /import_error\.js:1:0/ }.freeze
  # Host files that are not browser globals: they use import/export.
  HOST_EXPECTED_FAILURES = /import|export/

  def setup
    skip "react-rails vendored React not found" unless H.react_source
  end

  def transformed(path)
    T.transform(File.binread(path).force_encoding("UTF-8"), path: path)
  end

  # rubocop:disable Style/DocumentDynamicEvalDefinition
  def assert_classic_script(code, label)
    ctx = MiniRacer::Context.new
    ctx.eval("new Function(#{JSON.generate(code)})")
  rescue MiniRacer::Error => e
    flunk "#{label}: not a classic script: #{e.message}"
  end

  # rubocop:enable Style/DocumentDynamicEvalDefinition

  H.fixture_paths.each do |path|
    name = File.basename(path)
    next if EXPECTED_ERRORS.key?(name)

    define_method("test_golden_#{name.tr('.', '_')}") do
      source = File.binread(path).force_encoding("UTF-8")
      component, props = H.render_spec(source)
      output = transformed(path)
      assert_classic_script(output.code, name)
      html, = H.evaluate(output.code, component, props || "{}")
      next unless component

      refute_empty html.to_s
      next if !H::Babel5.available? || (BABEL5_UNSUPPORTED + BABEL5_NOT_COMPARABLE).include?(name.split(".").first)

      b5_html, = H.evaluate(H::Babel5.transform(source.delete_prefix("\uFEFF")), component, props)
      assert_equal b5_html, html, "#{name}: differs from Babel 5"
    end

    define_method("test_reeval_idempotent_#{name.tr('.', '_')}") do
      ctx = H.new_react_context
      code = transformed(path).code
      2.times { ctx.eval(code) }
    rescue MiniRacer::Error => e
      flunk "#{name}: second evaluation raised #{e.message}"
    end
  end

  EXPECTED_ERRORS.each do |name, location|
    define_method("test_error_#{name.tr('.', '_')}") do
      path = File.join(H::FIXTURES, name)
      e = assert_raises(T::Error, name) { transformed(path) }
      assert_match location, e.message, name
      assert_includes e.message, name
    end
  end

  def test_babel5_unsupported_list_is_accurate
    skip "babel-source not installed" unless H::Babel5.available?
    H.fixture_paths.each do |path|
      stem = File.basename(path).split(".").first
      src = File.read(path, encoding: "UTF-8").delete_prefix("\uFEFF")
      next if EXPECTED_ERRORS.key?(File.basename(path)) || BABEL5_NOT_COMPARABLE.include?(stem) || !H.render_spec(src)

      ok = begin
        H::Babel5.transform(src) && true
      rescue MiniRacer::Error
        false
      end
      assert_equal !BABEL5_UNSUPPORTED.include?(stem), ok, "#{stem}: BABEL5_UNSUPPORTED out of date"
    end
  end

  def test_directives_preserved
    lines = transformed(File.join(H::FIXTURES, "sprockets_directives.js.jsx")).code.lines.map(&:strip)
    assert_equal ["//= require react", "//= require_tree ./helpers"], lines.first(2)
  end

  def test_lexical_declarations_become_var_only_at_top_level
    src = "const a = 1;\nlet {b, c} = x;\nclass Foo extends Bar {}\nfunction f() { const k = 1; class L {} }\n" \
          "export default function Q() {}\nexport const Z = 2;\n"
    out = T.transform(src, path: "x.js").code
    assert_equal "var a = 1;\nvar {b, c} = x;\nvar Foo = class Foo extends Bar {};\n" \
                 "function f() { const k = 1; class L {} }\nfunction Q() {}\nvar Z = 2;\n", out
  end

  # `var history` would write window.history (a getter with no setter) and `var name` would coerce to a string.
  # `var history = ...` writes window.history, which ignores it; `const history` shadows it, as in a plain script.
  def test_names_the_browser_keeps_for_itself_stay_lexical
    src = "const history = { push: 1 };\nlet name = { first: 1 };\nconst open = 1;\n"
    code = T.transform(src, path: "a.js").code
    assert_equal "const history = { push: 1 };\nlet name = { first: 1 };\nvar open = 1;\n", code

    ctx = MiniRacer::Context.new
    ctx.eval("Object.defineProperty(this, 'history', { get: function () { return {}; }, configurable: true });")
    ctx.eval(code)
    ctx.eval("var after = history.push + name.first;")
    assert_equal 2, ctx.eval("after")
    again = ctx.eval("(0, eval)('const history = { push: 5 }; history.push')")
    assert_equal 5, again, "a hot swap can run the file again"
  end

  def test_a_name_no_script_can_declare_is_an_error_at_its_line
    error = assert_raises(T::Error) { T.transform("var a = 1;\nconst { location } = props;\n", path: "a.js") }
    assert_equal ["a.js", 2], [error.path, error.line]
    assert_match(/location is the browser's own/, error.reason)
  end

  def test_removed_export_clause_keeps_the_next_statement_apart
    src = "const make = () => () => 1\nconst h = make()\nexport { h }\n(function () { globalThis.ran = true })()\n"
    ctx = MiniRacer::Context.new
    ctx.eval(T.transform(src, path: "a.js").code)
    assert ctx.eval("globalThis.ran")
  end

  def test_offsets_survive_astral_characters
    out = T.transform("var s = \"\u{1F600}\u{1F600}\"; const A = 1;\n", path: "x.js").code
    assert_equal "var s = \"\u{1F600}\u{1F600}\"; var A = 1;\n", out
  end

  def test_sloppy_script_passes_through
    out = T.transform("var o = 010; with (a) { b }; const C = 1;", path: "x.js").code
    assert_equal "var o = 010; with (a) { b }; var C = 1;", out
  end

  def test_empty_file_yields_empty_script
    assert_equal "", T.transform("", path: "e.js").code.strip
  end

  def test_host_app_corpus
    skip "HOST_APP_PATH not set" unless H::HOST_JS_ROOT && Dir.exist?(H::HOST_JS_ROOT)
    failures = []
    H.host_files.each do |path|
      source = File.binread(path).force_encoding("UTF-8")
      begin
        assert_classic_script(T.transform(source, path: path).code, path)
      rescue T::Error => e
        failures << [path, e.message] unless e.message.match?(HOST_EXPECTED_FAILURES)
      end
    end
    assert_empty failures
  end

  # JSX lowering edge cases: each output runs against a React that records createElement.
  LOWERING_CASES = [
    "<div>\thello\t</div>", "<div> \t a \t </div>", "<div>a\tb</div>", "<div>\n\t\n\tz</div>", "<div>a\rb</div>",
    "<div>a\r\n  b\r\n</div>", "<div a=\"x\n   y\"/>", "<div a=\"x\n\n y\"/>", "<div a=\"t\tb\" b='q\"r'/>",
    "<div>a &amp; b &nbsp;&copy; &bogus;</div>", "<div>&#169; x</div>", "<div a=\"&#169;\n y\"/>", "<><></><b/>t</>",
    "<Foo.Bar.Baz {...p} k=\"1\">{n}\n  {n}</Foo.Bar.Baz>", "<div {...p} key=\"k\">{/* c */}{ /* d */ n }</div>",
    "<div /* c */ a=\"1\" // x\n b={2}>t</ div >", "<my-el foo-bar=\"1\" aria-x/>",
    "<a>\n  <h1>t</h1>\n  <p>\n    para &amp; more\n  </p>\n</a>", "<div>\u00e9\u{1F600} \t x</div>"
  ].freeze

  def lowering_trace(code)
    ctx = MiniRacer::Context.new
    ctx.eval("var n = 1, p = {x: 1}, kids = ['k'], Foo = {Bar: {Baz: 'Baz'}}, React = {Fragment: 'F', createElement: " \
             "function (t, p) { return {t: t, p: p, c: [].slice.call(arguments, 2)}; }};")
    ctx.eval(code)
    ctx.eval("JSON.stringify(__r)")
  ensure
    ctx&.dispose
  end

  def test_jsx_lowering_cases_evaluate
    LOWERING_CASES.each do |jsx|
      trace = lowering_trace(T.transform("const __r = (#{jsx});\n", path: "a.jsx").code)

      assert_kind_of Hash, JSON.parse(trace), jsx
    end
  end

  def test_jsx_text_keeps_tabs
    code = T.transform("const A = () => <div>\t a \t</div>;\n", path: "a.jsx").code

    assert_includes code, '"\t a \t"'
  end

  def test_sucrase_backend_id_is_the_bundle_digest
    assert_equal "sucrase@#{T::Sucrase::VERSION}+#{ReactManifest::AstExtractor.engine_digest}", T::Sucrase.new.id
  end
end
