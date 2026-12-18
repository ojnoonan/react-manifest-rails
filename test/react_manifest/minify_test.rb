require "test_helper"
require "react_manifest/ast_extractor"

class MinifyTest < Minitest::Test
  FIXTURES = File.expand_path("../fixtures/minify", __dir__)

  def run_log(code)
    MiniRacer::Context.new.tap { |ctx| ctx.eval(code) }.eval("JSON.stringify(out)")
  end

  def test_fixtures_log_the_same_after_minifying
    Dir[File.join(FIXTURES, "torture*.js")].each do |file|
      src = File.read(file)
      r = ReactManifest::AstExtractor.minify(src)
      assert r["success"], "#{file}: #{r['error']}"
      assert_nil r["fallback"], file
      assert_equal run_log(src), run_log(r["code"]), file
      assert_operator r["code"].bytesize, :<, src.bytesize * 0.8, file
    end
  end

  def test_renames_locals_only_and_keeps_component_names_and_licenses
    src = "/*! keep me */\n" \
          "var Top = function (props) { var counter = props.n; const Row = () => counter; return Row; };"
    r = ReactManifest::AstExtractor.minify(src)
    assert_includes r["code"], "/*! keep me */"
    assert_includes r["code"], "var Top="
    assert_includes r["code"], "const Row="
    refute_includes r["code"], "counter"
    refute_includes r["code"], "props"
  end

  def test_literals_come_out_ascii_with_the_same_values
    src = File.read(File.join(FIXTURES, "unicode.js"))
    r = ReactManifest::AstExtractor.minify(src)
    assert_nil r["fallback"]
    assert_equal run_log(src), run_log(r["code"])
    # what is left: identifiers (groups.é, ñ:) and the raw text of the two tagged templates
    assert_equal "éñééüññ", r["code"].scan(/[^\x00-\x7f]/).join
  end

  # The self-check reparses with the same scope analysis, so it cannot see a misread scope: run random programs
  # before and after instead (fixtures/minify/fuzz.js, seeded).
  def test_random_programs_run_the_same_after_minifying
    ctx = MiniRacer::Context.new
    ctx.eval(File.read(ReactManifest::AstExtractor::VENDOR_SCRIPT))
    ctx.eval(File.read(File.join(FIXTURES, "fuzz.js")))
    ctx.eval("__fuzz(7, 5000).then((r) => { globalThis.__result = JSON.stringify(r) })")
    r = JSON.parse(ctx.eval("__result"))
    assert_operator r["cases"], :>, 3500
    assert_empty r["failures"]
    assert_empty r["fallbacks"]
    assert_empty r["diffs"], -> { r["diffs"].first(2).map { |d| "#{d['src'].join}\n=>\n#{d['code'].join}" }.join("\n") }
  ensure
    ctx&.dispose
  end

  def test_unparseable_source_is_an_error_not_output
    refute ReactManifest::AstExtractor.minify("var = ;")["success"]
  end
end
