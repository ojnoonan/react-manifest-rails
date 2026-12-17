# rubocop:disable Layout/LineLength, Style/DocumentDynamicEvalDefinition -- JS snippets as strings
require "test_helper"
require "json"
require "mini_racer"

# lib/react_manifest/runtime/heal.js in MiniRacer: the global object is the window, <script> injection is an indirect
# eval and XMLHttpRequest answers from a table, which is all the runtime touches. The page's own eval and Function throw
# (what a nonce-only Content-Security-Policy does); only the browser's inline-script execution, realEval, still runs.
class RuntimeHealTest < Minitest::Test
  RUNTIME = File.expand_path("../../../lib/react_manifest/runtime/heal.js", __dir__)
  URL = "/rm-assets/heal-%-ffff.js".freeze

  HARNESS = <<~JS.freeze
    var window = this, log = [], requests = [], files = {}, attrs = {}, realEval = eval;
    this.eval = this.Function = function () { throw new EvalError("Code generation from strings disallowed"); };
    var document = { currentScript: { nonce: "n0nce", getAttribute: function (k) { return attrs[k] === undefined ? null : attrs[k]; } }, createElement: function () { return {}; },
      head: { appendChild: function (el) { log.push("nonce=" + el.nonce); (0, realEval)(el.text); el.parentNode = this; return el; }, removeChild: function () {} } };
    var console = { warn: function (m) { log.push("warn: " + m); }, error: function (m) { log.push("error: " + m); } };
    function XMLHttpRequest() {}
    XMLHttpRequest.prototype.open = function (m, url, async) { this.url = url; if (async !== false) throw new Error("async"); };
    XMLHttpRequest.prototype.send = function () {
      requests.push(this.url);
      var f = files[this.url]; this.status = f === undefined ? 404 : 200; this.responseText = f || "";
    };
  JS

  def start(map, setup = "")
    ctx = MiniRacer::Context.new
    ctx.eval(HARNESS)
    ctx.eval(setup)
    ctx.eval("window.__rmH = #{JSON.generate(map)};")
    ctx.eval(File.read(RUNTIME))
    ctx
  end

  def js(ctx, script)
    JSON.parse(ctx.eval("JSON.stringify((function(){ #{script} })())") || "null")
  end

  def test_a_missed_name_loads_its_chunk_synchronously_once_and_warns_once
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } }, %(files["/rm-assets/heal-aa-ffff.js"] = "//#rm:aa\\nfunction Foo() { return 1; }";))

    assert_equal [true, 1], js(ctx, "return [typeof Foo === 'function', Foo()]")
    assert_equal [true, 1], js(ctx, "return [Foo === window.Foo, Foo()]")
    assert_equal ["/rm-assets/heal-aa-ffff.js"], js(ctx, "return requests")
    assert_equal 1, js(ctx, "return log.filter(function (l) { return /^warn: .*Foo.*static scan missed/.test(l); }).length")
    assert_equal ["nonce=n0nce"], js(ctx, "return log.filter(function (l) { return /^nonce/.test(l); })")
  end

  def test_the_chunk_is_asked_for_under_the_prefix_the_script_was_served_from
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } }, %(attrs.src = "https://cdn.test/sub/rm-assets/heal-ffff.js"; files["/sub/rm-assets/heal-aa-ffff.js"] = "//#rm:aa\\nfunction Foo() { return 1; }";))

    assert_equal 1, js(ctx, "return Foo()")
    assert_equal ["/sub/rm-assets/heal-aa-ffff.js"], js(ctx, "return requests")
  end

  def test_the_accessor_is_not_enumerable_so_walking_window_fetches_nothing
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } })

    assert_equal [false, 0], js(ctx, "var n = 0; for (var k in window) n += (k === 'Foo'); return [Object.keys(window).indexOf('Foo') >= 0, n + requests.length]")
  end

  def test_a_second_run_drops_the_accessors_of_files_the_new_page_carries
    ctx = start({ u: URL, f: { "aa" => %w[Foo], "bb" => %w[Bar] } })
    ctx.eval("attrs['data-rm-files'] = 'aa';")
    ctx.eval(File.read(RUNTIME))

    assert_equal ["undefined", false, true, 0], js(ctx, "return [typeof Foo, 'Foo' in window, 'Bar' in window, requests.length]")
  end

  def test_names_already_on_the_page_or_whose_file_ran_get_no_accessor
    ctx = start({ u: URL, f: { "aa" => %w[Here], "bb" => %w[Ran] } }, "window.Here = 1; window.__rmR = ['bb'];")

    assert_equal [1, true], js(ctx, "return [window.Here, Object.getOwnPropertyDescriptor(window, 'Ran') === undefined]")
    assert_empty js(ctx, "return requests")
  end

  def test_a_write_defines_a_plain_property_and_fetches_nothing
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } })

    assert_equal [5, 0], js(ctx, "window.Foo = 5; return [Foo, requests.length]")
  end

  def test_the_chunk_runs_only_files_the_page_has_not_run
    chunk = "//#rm:dep\\nwindow.depRuns = (window.depRuns || 0) + 1;\\n;\\n//#rm:aa\\nvar Foo = function () { return window.depRuns; };"
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } }, %(window.__rmR = ["dep"]; files["/rm-assets/heal-aa-ffff.js"] = "#{chunk}";))

    assert_equal ["undefined", true], js(ctx, "return [typeof Foo(), window.__rmR.indexOf('aa') >= 0]")
  end

  def test_the_pages_own_chunk_replaces_the_accessor_so_nothing_is_fetched
    ctx = start({ u: URL, f: { "aa" => %w[Fn Va Pl] } })

    assert_equal [7, 3, 9, 0], js(ctx, "(0, realEval)('function Fn() { return 7; } var Va = 3; Pl = 9;'); return [Fn(), Va, Pl, requests.length]")
  end

  def test_a_file_reading_a_name_of_its_own_while_it_loads_gets_undefined_and_fetches_nothing
    ctx = start({ u: URL, f: { "aa" => %w[Ns] } })

    assert_equal ["undefined", 0], js(ctx, "__rmR.push('aa'); return [typeof Ns, requests.length]")
  end

  def test_a_failed_fetch_logs_a_named_error_once_and_reads_as_undefined
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } })

    assert_equal ["undefined", "undefined", 1], js(ctx, "return [typeof Foo, typeof Foo, requests.length]")
    assert_match(/error: .*Foo is not on the page.*heal-aa-ffff\.js answered 404/, js(ctx, "return log.join('\\n')"))
    assert_equal 1, js(ctx, "return log.filter(function (l) { return /^error/.test(l); }).length")
  end

  def test_a_chunk_that_defines_nothing_names_the_throw_and_the_csp
    ctx = start({ u: URL, f: { "aa" => %w[Foo] } }, %(files["/rm-assets/heal-aa-ffff.js"] = "//#rm:aa\\nvar unrelated = 1;";))

    assert_equal "undefined", js(ctx, "return typeof Foo")
    assert_match(/error: .*Foo.*did not define it \(it threw, or a Content-Security-Policy/, js(ctx, "return log.join('\\n')"))
  end

  def test_a_name_whose_file_this_pages_chunks_carry_gets_no_accessor_so_a_read_ahead_of_it_runs_nothing
    ctx = start({ u: URL, f: { "aa" => %w[Later], "bb" => %w[Missed] } }, %(attrs["data-rm-files"] = "zz,aa";))

    assert_equal [true, "undefined", 0], js(ctx, "return [Object.getOwnPropertyDescriptor(window, 'Later') === undefined, typeof Later, requests.length]")
    assert_equal ["function"], js(ctx, "return [typeof Object.getOwnPropertyDescriptor(window, 'Missed').get]")
  end

  # Healing under script-src 'nonce-...' without 'unsafe-eval': the read, the load, the second read and a global that
  # the file declared as a function or var all work without eval or Function.
  def test_healing_needs_no_unsafe_eval_under_a_nonce_csp
    chunk = "//#rm:aa\\nfunction Foo() { return 1; }\\n;\\n//#rm:bb\\nvar Bar = 2;"
    ctx = start({ u: URL, f: { "aa" => %w[Foo], "bb" => %w[Bar] } }, %(files["/rm-assets/heal-aa-ffff.js"] = "#{chunk}";))

    assert_raises(MiniRacer::RuntimeError) { ctx.eval("eval('1')") }
    assert_equal [1, 1, 2, 1], js(ctx, "return [Foo(), Foo(), Bar, requests.length]")
    assert_empty js(ctx, "return log.filter(function (l) { return /^error/.test(l); })")
    assert_equal ["nonce=n0nce"], js(ctx, "return log.filter(function (l) { return /^nonce/.test(l); })").uniq
  end
end
# rubocop:enable Layout/LineLength, Style/DocumentDynamicEvalDefinition
