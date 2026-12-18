// Random programs, each run as written and minified (__astExtractor.minify) in this realm, logs compared.
// __fuzz(seed, n) resolves to { cases, invalid, fallbacks: [{ src, why }], failures: [{ src, error }], diffs: [{ src, code, a, b }] }.
// Loaded by test/react_manifest/minify_test.rb (mini_racer); node runs it the same way through node:vm.
var __fuzz = (function () {
  var realEval = eval;
  var seed = 1;
  var rnd = function () {
    seed = (seed + 0x6D2B79F5) | 0;
    var t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  var pick = function (a) { return a[Math.floor(rnd() * a.length)]; };
  var chance = function (p) { return rnd() < p; };
  // short names collide with the minifier's own; e/t/n/r/_/$ are also globals the prologue sets
  var NAMES = ["a", "b", "c", "d", "e", "x", "y", "z", "o", "s", "alpha", "beta", "F", "G", "t", "r", "n", "_", "$", "e1"];
  var GLOBALS = ["gA", "gB", "e", "t", "n", "r", "_", "$"];
  var TOP = ["TopA", "topB", "tc", "e", "gA"]; // names a first file defines at top level and a second file reads
  var id = function () { return pick(NAMES); };
  var strict = false;

  var params = function () {
    var used = {}, pid = function () { var v = id(); while (used[v]) v = id(); used[v] = 1; return v; };
    var forms = [
      function () { return pid(); },
      function () { return pid() + " = " + expr(4); },
      function () { return pid() + " = () => " + id(); },
      function () { return "{" + pid() + ", " + id() + ": " + pid() + "}"; },
      function () { return "[" + pid() + ", " + pid() + "]"; },
      function () { return "{" + id() + ": {" + pid() + " = " + expr(4) + "} = {}}"; },
      function () { return "[" + pid() + ", [" + pid() + " = 1] = []]"; }
    ];
    var n = rnd() * 3 | 0, ps = [];
    for (var i = 0; i < n; i++) ps.push(pick(forms)());
    if (chance(0.15)) ps.push("..." + pid());
    return ps.join(", ");
  };
  var pat = function () {
    switch (rnd() * 8 | 0) {
      case 0: return "{" + id() + ", " + id() + "}";
      case 1: return "[" + id() + ", " + id() + "]";
      case 2: return "{" + id() + " = " + expr(4) + "}";
      case 3: return "{" + id() + ": [" + id() + " = " + expr(4) + "] = [], ..." + id() + "}";
      case 4: return "[, " + id() + " = " + id() + ", ..." + id() + "]";
      default: return id();
    }
  };
  var key = function () { return pick([id(), "[" + expr(4) + "]", "'k'", "1"]); };
  var member = function (d) {
    switch (rnd() * 9 | 0) {
      case 0: return key() + "(" + params() + "){ " + stmts(d + 1, 2) + " return " + expr(d + 1) + " }";
      case 1: return "static " + key() + " = " + expr(d + 1);
      case 2: return key() + " = " + expr(d + 1);
      case 3: return "#p = " + expr(d + 1) + "; get pv(){ return this.#p }";
      case 4: return "get " + key() + "(){ return " + expr(d + 1) + " }";
      case 5: return "set " + key() + "(" + id() + "){ log(" + expr(d + 1) + ") }";
      case 6: return "static { " + stmts(d + 1, 2) + " }";
      case 7: return "*gen(" + params() + "){ yield (" + expr(d + 1) + ") }";
      default: return "constructor(" + params() + "){ " + stmts(d + 1, 2) + " log(new.target === undefined) }";
    }
  };
  var classBody = function (d) {
    var m = [], n = rnd() * 4 | 0;
    for (var i = 0; i < n; i++) m.push(member(d));
    return m.join("\n");
  };
  var fnBody = function (d) { return stmts(d + 1, 3) + (chance(0.7) ? " return " + expr(d + 1) + ";" : ""); };

  var expr = function (d) {
    var k = d > 3 ? rnd() * 6 | 0 : rnd() * 40 | 0;
    switch (k) {
      case 0: case 1: return id();
      case 2: return String(rnd() * 10 | 0);
      case 3: return JSON.stringify(pick(["s", "t", "ab"]));
      case 4: return "typeof " + pick([id(), "undeclared" + (rnd() * 3 | 0)]);
      case 5: return pick(GLOBALS);
      case 6: return "(" + expr(d + 1) + " + " + expr(d + 1) + ")";
      case 7: return id() + " " + pick(["=", "+=", "||=", "??="]) + " " + expr(d + 1);
      case 8: return "(" + params() + ") => " + expr(d + 1);
      case 9: return "(function " + (chance(0.5) ? id() : "") + "(" + params() + "){ " + fnBody(d) + " })";
      case 10: return "call(" + id() + ", " + expr(d + 1) + ")";
      case 11: return "({" + id() + ", " + key() + ": " + expr(d + 1) + ", [" + expr(d + 1) + "]: 1, ..." + id() + ", get " + key() + "(){ return " +
        expr(d + 1) + " }, set q(" + id() + "){ log(" + id() + ") }, m(" + params() + "){ return " + expr(d + 1) + " }})";
      case 12: return "[" + id() + ", ..." + pick(["[1, " + id() + "]", "'ab'", "[]"]) + ", " + expr(d + 1) + "]";
      case 13: return "(" + expr(d + 1) + " ? " + expr(d + 1) + " : " + expr(d + 1) + ")";
      case 14: return "`t${" + expr(d + 1) + "}${`n${" + expr(d + 1) + "}`}`";
      case 15: return "(class " + (chance(0.5) ? id() : "") + (chance(0.3) ? " extends Object" : "") + " { " + classBody(d) + " })";
      case 16: return "(" + id() + "++, " + id() + ")";
      case 17: return pick([id() + "?.p", id() + "?.[" + expr(d + 1) + "]", id() + "?.(" + expr(d + 1) + ")", id() + "?.p?.q"]);
      case 18: return "(" + expr(d + 1) + ") / (" + expr(d + 1) + ") / 2";
      case 19: return strict ? "1" : "(" + expr(d + 1) + " < !--" + id() + ")";
      case 20: return "arguments.length";
      case 21: return "(" + id() + " ?? " + expr(d + 1) + ")";
      case 22: return "[...(function* (" + params() + "){ yield (" + expr(d + 1) + "); yield* [" + id() + "]; })(" + expr(d + 1) + ")]";
      case 23: return "(async (" + params() + ") => { " + stmts(d + 1, 2) + " await null; log(" + expr(d + 1) + "); return " + expr(d + 1) + " })(" + expr(d + 1) + ").then(log, (q) => log('R' + q.name))";
      case 24: return "call(" + id() + ", ...[" + expr(d + 1) + "])";
      case 25: return "(arguments[0] = " + expr(d + 1) + ", " + id() + ")";
      case 26: return "new.target";
      case 27: return strict || chance(0.9) ? "eval" : "eval(" + JSON.stringify(pick(["typeof a", "x", "1"])) + ")";
      case 28: return "tag`a${" + expr(d + 1) + "}b`";
      case 29: return "new (function " + id() + "(" + params() + "){ this.v = new.target === undefined; " + stmts(d + 1, 1) + " })(" + expr(d + 1) + ").v";
      case 30: return "((" + params() + ") => { " + fnBody(d) + " })(" + expr(d + 1) + ")";
      case 31: return "(" + pat() + " = " + expr(d + 1) + ")";
      case 32: return "!" + id();
      case 33: return "/a/" + pick(["g", ""]) + ".test(" + id() + ")";
      default: return id();
    }
  };

  var loopGuard = function () { return "tick() && "; };
  var stmt = function (d) {
    var k = rnd() < 0.3 ? 100 + (rnd() * 4 | 0) : d > 3 ? rnd() * 5 | 0 : rnd() * 40 | 0;
    switch (k) {
      case 0: case 1: return "log(" + expr(d) + ");";
      case 2: return "var " + pat() + " = " + expr(d) + ";";
      case 3: return pick(["let", "const"]) + " " + pat() + " = " + expr(d) + ";";
      case 4: return id() + " = " + expr(d) + ";";
      case 5: return pick(["function ", "function* ", "async function "]) + id() + "(" + params() + "){ " + fnBody(d) + " }";
      case 6: return "{ " + stmts(d + 1, 3) + " }";
      case 7: return "if (" + expr(d) + ") { " + stmts(d + 1, 2) + " } else { " + stmts(d + 1, 2) + " }";
      case 8: return "for (" + pick(["var", "let", ""]) + " " + id() + " = 0; " + loopGuard() + id() + " < 2; " + id() + "++) { " + stmts(d + 1, 2) + " }";
      case 9: return "for (" + pick(["var", "let", "const", ""]) + " " + id() + " of [1, 2]) { " + stmts(d + 1, 2) + " }";
      case 10: return "for (" + pick(["var", "let"]) + " " + pick([id(), "[" + id() + ", " + id() + "]"]) + " in {p: 1, q: 2}) { " + stmts(d + 1, 2) + " }";
      case 11: case 12: return "try { " + stmts(d + 1, 2) + " throw " + expr(d + 1) + "; } catch " + (chance(0.85) ? "(" + pat() + ")" : "") + " { " + stmts(d + 1, 3) + " } " +
        (chance(0.3) ? "finally { " + stmts(d + 1, 1) + " }" : "");
      case 13: return "switch (" + expr(d) + ") { case 1: " + stmts(d + 1, 2) + " case " + id() + ": { " + stmts(d + 1, 1) + " } default: " + stmts(d + 1, 2) + " case 3: " + stmts(d + 1, 2) + " }";
      case 14: return "class " + id() + (chance(0.3) ? " extends " + pick(["Object", "Array", id()]) : "") + " { " + classBody(d) + " }";
      case 15: return "l" + d + ": for (var " + id() + " = 0; " + loopGuard() + id() + " < 2; " + id() + "++) { " + stmts(d + 1, 1) + " if (" + expr(d) + ") continue l" + d + "; break l" + d + "; }";
      case 16: return "(" + pat() + " = " + expr(d) + ");";
      case 17: return "var " + id() + ";";
      case 18: return id() + "\n++" + id() + ";\n";
      case 19: return strict ? "" : "if (" + expr(d) + ") function " + id() + "(){ return 1 }";
      case 20: return "{ function " + id() + "(" + params() + "){ " + stmts(d + 1, 2) + " } }";
      case 21: return "do { " + stmts(d + 1, 1) + " } while (" + loopGuard() + "0)\n";
      case 22: return "log(" + id() + "\n/ 2 / 1);";
      case 23: return "var " + id() + " = function " + id() + "(" + params() + ") { " + fnBody(d) + " };";
      case 24: return "(function(" + params() + "){ " + stmts(d + 1, 3) + " })(" + expr(d) + ");";
      case 25: return "try { log(" + expr(d) + "); } catch (" + id() + ") { var " + id() + " = " + expr(d) + "; log(" + id() + "); }";
      case 26: return strict || chance(0.9) ? "" : "with (" + pick(["{" + id() + ": 1}", id()]) + ") { " + stmts(d + 1, 2) + " }";
      case 27: return "lb" + d + ": { " + stmts(d + 1, 1) + " if (" + expr(d) + ") break lb" + d + "; " + stmts(d + 1, 1) + " }";
      case 28: return strict ? "" : "lf" + d + ": function " + id() + "(){ return " + expr(d) + " }";
      case 29: return "switch (" + expr(d) + ") { case 0: let " + id() + " = 1; case 1: log(" + id() + "); function " + id() + "(){} default: log(typeof " + id() + ") }";
      case 30: return chance(0.9) ? "" : "eval(" + JSON.stringify("var " + id() + " = 3") + "); log(" + id() + ");";
      case 31: return "while (" + loopGuard() + expr(d) + ") { " + stmts(d + 1, 1) + " if (" + expr(d) + ") continue; break; }";
      case 100: case 101: return "try { log(" + id() + "); } catch (q) { log('E' + q.name); }";
      case 102: return "try { log(call(" + id() + ", " + id() + ")); } catch (q) { log('E' + q.name); }";
      case 103: return "try { log(typeof " + id() + " + " + id() + "); } catch (q) { log('E' + q.name); }";
      default: return "log(" + expr(d) + ");";
    }
  };
  var stmts = function (d, max) {
    var n = rnd() * (max + 1) | 0, s = "";
    for (var i = 0; i < n; i++) s += stmt(d) + (chance(0.5) ? "\n" : " ");
    return s;
  };
  var program = function () {
    strict = chance(0.3);
    var top = "";
    for (var i = 0, n = rnd() * 3 | 0; i < n; i++) top += chance(0.5) ? "var " + pick(TOP) + " = " + expr(2) + ";\n" : "function " + pick(TOP) + "(" + params() + "){ " + fnBody(1) + " }\n";
    return (strict ? '"use strict";\n' : "") + top + "function main(" + params() + "){ " + stmts(0, 7) + " " + stmts(0, 6) + " }\n" +
      "try { log(main(1, 2)) } catch (err) { log('ERR ' + err.name) }";
  };
  var reader = function () { // a second file: reads the first file's top-level names, minified on its own
    return TOP.map(function (t) { return "try { log(typeof " + t + " === 'function' ? " + t + "(1) : " + t + ") } catch (q) { log('E' + q.name) }"; }).join("\n");
  };

  var g = globalThis, out = [], ticks = 0;
  var show = function (v) {
    try {
      if (typeof v === "function") return "fn:" + v.length; // name and source text are what renaming changes
      if (typeof v === "symbol") return "sym";
      return typeof v === "object" && v ? JSON.stringify(v) : String(v);
    } catch (e) { return "unprintable"; }
  };
  var prologue = {
    log: function (v) { if (out.length < 300) out.push(show(v)); },
    call: function (f, a) { tick(); try { return typeof f === "function" ? f(a) : f; } catch (e) { return "CE:" + e.name; } },
    tag: function (s, v) { return s.raw.join("|") + show(v); },
    tick: function () { if (++ticks > 2000) throw new Error("ticks"); return true; },
    gA: 1, gB: 2, e: "ge", t: "gt", n: "gn", r: "gr", _: "gu", $: "gd"
  };
  var tick = prologue.tick;
  Function.prototype.toString = function () { return "fn"; };
  Error.prototype.toString = function () { return this.name; }; // messages quote local names
  var base = new Set(Object.getOwnPropertyNames(g).concat(Object.keys(prologue)));
  var reset = function () {
    Object.getOwnPropertyNames(g).forEach(function (k) { if (!base.has(k)) delete g[k]; });
    Object.keys(prologue).forEach(function (k) { g[k] = prologue[k]; });
    out = []; ticks = 0;
  };
  var run = async function (files) {
    reset();
    var err = null;
    try { files.forEach(function (f) { realEval(f); }); } catch (e) { err = (e && e.name) || String(e); }
    for (var i = 0; i < 20; i++) await null;
    return { err: err, log: out.join("\n") };
  };

  return async function (s, n) {
    seed = s;
    var res = { cases: 0, invalid: 0, fallbacks: [], failures: [], diffs: [] };
    for (var i = 0; i < n; i++) {
      var files = [program()];
      if (!strict && chance(0.3)) files.push(reader());
      var a = await run(files);
      if (a.err === "SyntaxError") { res.invalid++; continue; }
      res.cases++;
      var mins = files.map(function (f) { return __astExtractor.minify(f); });
      var bad = mins.find(function (m) { return !m.success; });
      if (bad) { res.failures.push({ src: files, error: bad.error }); continue; }
      mins.forEach(function (m, j) { if (m.fallback) res.fallbacks.push({ src: files[j], why: m.fallback }); });
      var code = mins.map(function (m) { return m.code; });
      var b = await run(code);
      if (a.err !== b.err || a.log !== b.log) res.diffs.push({ src: files, code: code, a: a, b: b });
    }
    return res;
  };
})();
