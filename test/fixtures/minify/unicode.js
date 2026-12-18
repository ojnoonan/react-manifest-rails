// non-ASCII in strings, regexps and untagged templates leaves as \u escapes; tagged template raw text and identifiers stay
var out = []
var log = function (k, v) { out.push(k + "=" + JSON.stringify(v)) }
function strings(prefix) { var a = "é😀", b = 'x\é\😀', c = "a\
b", d = "\\é"; return [prefix, a, b, c, c.length, d, d.length, a.length] }
log("strings", strings("p"))
function regexps(input) { var r1 = /[é-ü]+/g, r2 = /\é/, r3 = /😀/u, r4 = /(?<é>a)\k<é>/, r5 = /(?<ñ>b)/u, r6 = /^[😀]$/u, r7 = /\\é/
  return [input.match(r1), r2.test("é"), r3.test("😀"), r4.exec("aa").groups.é, r5.exec("b").groups.ñ, r6.test("😀"), r7.test("\\é")] }
log("regexps", regexps("café ü"))
function templates(value) { var tag = function (s) { return s.raw.join("|") + s.join("|") }
  return [`é${value}😀`, tag`é${value}\é`, String.raw`ü\n${value}`, `a\
b`] }
log("templates", templates(1))
function directive() { "ünïcode"; "use strict"; return this === undefined }
log("directive", directive())
var keys = { "é": 1, ñ: 2 }
log("keys", [keys["é"], keys.ñ, Object.keys(keys)])
