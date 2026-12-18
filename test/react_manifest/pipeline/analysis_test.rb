require "test_helper"
require "react_manifest/ast_extractor"
require "react_manifest/symbol_extractor"

# Scope analysis in vendor/build/analysis.js: one parse -> exports, imports, weak imports, hazards.
class PipelineAnalysisTest < Minitest::Test
  def analysis(src)
    skip "AST engine unavailable" unless ReactManifest::SymbolExtractor.ast_engine_available?
    result = ReactManifest::AstExtractor.analyze_source(src)
    assert result["success"], result.inspect
    result
  end

  def imports(src) = analysis(src)["usages"].sort

  def exports(src) = analysis(src)["definitions"].sort

  def test_params_let_catch_and_function_names_shadow_globals
    assert_empty imports("function f(a, { b, c: [d] }, e = a, ...r) { return a + b + d + e + r; }")
    assert_empty imports("function f() { { let x = 1; x; } try { g(); } catch (err) { err; } function g() {} }")
    assert_equal %w[x], imports("function f() { { let x = 1; } return x; }"), "a block-scoped name does not leak"
    assert_empty imports("var fn = function inner() { return inner; };")
  end

  def test_var_and_function_declarations_hoist
    assert_empty imports("function f() { return v + h(); if (1) { var v = 1; } function h() {} }")
    assert_empty imports("use(late); var late = 1; function use() {}")
  end

  def test_closures_see_outer_bindings_and_free_names_pass_through
    assert_equal %w[Outer], imports("function a(x) { return function () { return x + Outer + (() => x)(); }; }")
  end

  def test_property_keys_labels_and_member_properties_are_not_references
    assert_equal %w[obj], imports("outer: for (;;) { obj.prop.deep; ({ key: 1, 'k': 2 }); break outer; }")
    assert_equal %w[comp], imports("({ [comp]: 1 })"), "computed keys are references"
  end

  def test_object_shorthand_and_destructuring_defaults_are_references
    assert_equal %w[Alpha Beta], imports("const o = { Alpha, b: Beta };")
    assert_equal %w[fallback src], imports("const { a = fallback } = src;")
  end

  def test_jsx_roots_are_references_and_intrinsics_attribute_names_are_not
    assert_equal %w[Foo Ns Plain], imports("const x = <div title={1}><Foo /><Ns.Deep.Leaf a={Plain} /></div>;")
    assert_empty imports("function f(Local) { return <Local.Inner />; }")
    assert_empty imports("const y = <span data-x='1' className='b' />;")
  end

  def test_member_reads_of_the_global_object_are_imports_with_static_names_only
    assert_equal %w[Gx Hx Ix], imports("window.Gx; globalThis['Hx']; self.Ix;")
    assert_equal %w[dyn], imports("window[dyn]"), "the expression is a reference; the access itself is a hazard"
  end

  def test_typeof_names_are_weak_unless_also_used_strongly
    a = analysis("if (typeof Opt !== 'undefined') {} typeof window.Wk; typeof Both; Both;")
    assert_equal %w[Wk Opt].sort, a["weak_imports"].sort
    assert_equal %w[Both], a["usages"]
    guarded = analysis("typeof Guarded === 'function' ? Guarded : 1")
    assert_equal %w[Guarded], guarded["weak_imports"], "a typeof-tested name is weak in its branches"
  end

  def test_exports_cover_every_top_level_binding_and_every_global_assignment_form
    src = "var a; let b; const c = 1, { d, e: [f] } = z; function g() {} class H {} if (1) { var hoisted; }\n" \
          "window.W1 = 1; globalThis.W2 = 2; self.W3 = 3; Object.assign(window, { O1, O2: 1 });\n" \
          "Object.defineProperty(window, 'D1', { value: 1 }); this.T1 = 1; implicit = 1;"
    assert_equal %w[D1 H O1 O2 T1 W1 W2 W3 a b c d f g hoisted implicit], exports(src)
    local = "var holder = function () { var inner; this.nope = 1; };"
    assert_equal %w[holder], exports(local), "locals and method `this` are not exports"
  end

  def test_hazards_report_kind_and_line
    src = "var a = window[k];\neval('1');\nnew Function('a');\nFunction('b');\nReactRailsUJS.getConstructor('X');\n" \
          "with (o) {}\ndocument.write('x');\nObject.assign(window, extra);\nObject.defineProperty(window, name, {});"
    kinds = analysis(src)["hazards"].map { |h| [h["line"], h["kind"]] }
    assert_equal [[1, "window[expr]"], [2, "eval"], [3, "Function"], [4, "Function"],
                  [5, "ReactRailsUJS.getConstructor"], [6, "with"], [7, "document.write"],
                  [8, "dynamic-global-export"], [9, "dynamic-global-export"]], kinds
  end

  def test_shadowed_eval_and_document_are_not_hazards
    assert_empty analysis("function f(eval, document) { eval('1'); document.write(1); }")["hazards"]
  end
end
