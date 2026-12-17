/*! license: kept verbatim */
/**
 * Big doc block
 * @license MIT also kept
 */
// plain comment dropped
var out = []
var log = function (k, v) { out.push(k + "=" + JSON.stringify(v)) }

// ASI: prefix ++ on the next line, return/break/continue/throw restricted productions
var a = 1
var b = a
++b
log("asi-prefix", [a, b])
function ret() {
  return
  42
}
log("asi-return", ret())
var arr = [1, 2]
var s = function () { return "tagged" }
;[3, 4].forEach(function (v) { arr.push(v) })
log("asi-leading-bracket", arr)
var tpl = s
`not a tag`
log("no-asi-before-template", typeof tpl)
var g = function () { return 7 }
var h = g
(function () { return 0 })
log("no-asi-call", h)
var i = 0
outer: for (var j = 0; j < 3; j++) {
  for (var k = 0; k < 3; k++) {
    if (k === 1) continue outer
    if (j === 2) break outer
    i++
  }
}
log("labels", i)

// regex after ), regex vs division, division of regex, comment-like sequences
var re = /[/\]]+/g.test("a/]") ? /=x/.source : 0
var div = 10 / 2 / 1
var x1 = 4, y1 = 2
var div2 = x1 /y1/ 1
log("regex", [re, div, div2, "a//b".replace(/\/\//, "-")])
if (/a/.test("a")) log("regex-after-paren", /b/i.flags)
var inc = 1; var dec = 5
var pp = inc + +inc - -dec + ++inc - --dec
log("plus-plus", [pp, inc, dec])
var lt = 1 < !0, gt = dec-- > 1
log("html-like", [lt, gt])

// templates, nested and tagged
var who = "w"
var nested = `a${`b${who}c${`d${1 + 1}`}`}e`
function tag(strs) { return strs.raw.join("|") + arguments.length }
log("template", [nested, tag`x${1}y\n${2}`, `${who}${who}`])

// getters, setters, methods, computed keys, shorthand
function objects(value, other) {
  var key = "k"
  var o = { value, other, [key + 1]: 1, get g() { return value * 2 }, set g(v) { value = v }, m() { return other }, async: 1, get: 2, set: 3 }
  o.g = 5
  return [o.value, o.other, o.k1, o.g, o.m(), o.async, o.get, o.set, Object.keys(o)]
}
log("objects", objects(3, "o"))

// destructuring with defaults, default params referencing other params and outer names
var outerName = "outer"
function defaults(p, q = p + 1, { r = q * 2, s: { t = outerName } = {} } = {}, [u = r, ...rest] = [], ...more) {
  var outerName = "shadow"
  return [p, q, r, t, u, rest, more, outerName]
}
log("defaults", defaults(1))
log("defaults2", defaults(1, 5, { r: 3, s: { t: "T" } }, [9, 8, 7], "m"))
function paramScope(v, f = function () { return v }) { var v = 2; return [v, f()] }
log("param-scope", paramScope(1))

// shadowing, TDZ, closures in loops
function shadow(n) {
  var res = []
  { let n = "inner"; res.push(n) }
  res.push(n)
  try { tdz(); } catch (e) { res.push(e instanceof ReferenceError) }
  let late = 1
  function tdz() { return late2 }
  let late2 = late
  res.push(tdz())
  return res
}
log("shadow-tdz", shadow("outer"))
function loops() {
  var fs = []
  for (let i = 0; i < 3; i++) fs.push(() => i)
  var gs = []
  for (var j = 0; j < 3; j++) gs.push(() => j)
  var hs = []
  for (const key of ["a", "b"]) hs.push(() => key)
  return [fs.map((f) => f()), gs.map((f) => f()), hs.map((f) => f())]
}
log("loops", loops())

// named function expressions and Function.name
var anon = function () {}
var Named = function Inner() { return typeof Inner }
function names() {
  const Component = () => null
  const helper = () => null
  function LocalDecl() {}
  class LocalClass {}
  const Klass = class {}
  let lower = function () {}
  return [Component.name, LocalDecl.name, LocalClass.name, Klass.name, typeof helper, typeof lower]
}
log("fn-names", [anon.name, Named.name, Named(), names()])

// catch bindings
function catches() {
  var r = []
  try { throw new Error("boom") } catch (err) { r.push(err.message) }
  try { throw { code: 7 } } catch ({ code }) { r.push(code) }
  try { throw 1 } catch { r.push("no-binding") }
  try { throw 2 } catch (e) { var e = 3; r.push(e) }
  r.push(typeof e)
  return r
}
log("catch", catches())

// classes: fields, static, private, getters, static blocks, super
class Base { constructor(v) { this.v = v } get double() { return this.v * 2 } static make(v) { return new this(v) } }
class Derived extends Base {
  #secret = 5
  field = this.v + 1
  static count = 0
  static { Derived.count = 10 }
  get secret() { return this.#secret }
  has(o) { return #secret in o }
  constructor(v) { super(v); Derived.count++ }
}
var dd = Derived.make(2)
log("classes", [dd.double, dd.field, dd.secret, dd.has(dd), Derived.count, Derived.name])

// optional chaining, nullish, numeric separators, exponent, bigint, dot after number
var maybe = null
var big = 1_000_000
log("modern", [maybe?.a?.b, maybe ?? "dflt", big, 2 ** 10, (-2) ** 2, 10n + 1n === 11n ? "big" : 0, 1 .toString(), 1.5.toFixed(1), 0x10.toString()])
var cond = true ? .5 : 1
log("ternary-dot", cond)

// directives inside functions
function strictFn() { "use strict"; return this === undefined }
log("directive", strictFn())

// sloppy block function (Annex B), arguments, typeof undeclared
function annexB() {
  var r = []
  { function blockFn() { return "b" } }
  r.push(typeof blockFn)
  return r
}
log("annexB", annexB())
function args(a1, a2) { arguments[0] = "changed"; return [a1, arguments.length] }
log("arguments", args("orig", 2))
log("typeof-undeclared", typeof notDeclaredAnywhere)

// switch lexical scope, generators, async, closures over renamed names
function sw(v) {
  switch (v) {
    case 1: { let msg = "one"; return msg }
    case 2: const two = "two"; return two
    default: return "other"
  }
}
log("switch", [sw(1), sw(2), sw(3)])
function* gen(n) { let i = 0; while (i < n) yield i++ }
log("generator", [...gen(3)])
var asyncFn = async function (v) { const w = await v; return w }
log("async", typeof asyncFn)

// keyword-ish identifiers and in/instanceof spacing
var of = [1], get = 2, set = 3, async = 4, let_ = 5
for (var ofv of of) log("of", ofv)
log("in", ["a" in { a: 1 }, [] instanceof Array, typeof "s", void 0])

// empty statements must keep their `;` even before `}`
function emptyBodies(n) { var c = 0; for (; c < n; c++); if (c) ; else c = -1; while (false); { ; } return c }
log("empty-statements", emptyBodies(3))

// `var` redeclaring a catch parameter: the initializer writes the parameter, the var is the function's
function catchVar() { var longName = 5; try { throw 1 } catch (e) { var e = 2; longName = e } return [longName, String(e)] }
log("catch-var", catchVar())
try { throw 1 } catch (topCaught) { var topCaught = 3 }
log("catch-var-top", Object.prototype.hasOwnProperty.call(globalThis, "topCaught"))

// Annex B blocked by a parameter, a lexical clash or a destructured catch parameter: no function-level var
function annexParam(d = 5) { if (d) { function d() {} } return typeof d }
log("annexB-param", annexParam())
function annexClash() { var r = []; { let clash = 1; { function clash() {} } r.push(clash) } r.push(typeof clash); return r }
log("annexB-clash", annexClash())
function annexCatch() { try { throw [1] } catch ([caught]) { { function caught() {} } } return typeof caught }
log("annexB-catch", annexCatch())
function annexLabel() { { lbl: function labelled() { return 1 } } if (true) function inIf() {} return [typeof labelled, typeof inIf] }
log("annexB-label-if", annexLabel())

// globals written and read through window-like this
var globalCounter = 0
function bump() { globalCounter++ }
bump()
log("global", globalCounter)
//# sourceURL=torture.js
