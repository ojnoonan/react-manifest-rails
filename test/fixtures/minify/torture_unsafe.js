// with and direct eval read bindings by name: nothing in this file may be renamed
var out = []
var log = function (k, v) { out.push(k + "=" + JSON.stringify(v)) }
function withScope(o) {
  var local = "local"
  with (o) { return [prop, local] }
}
log("with", withScope({ prop: "p" }))
function evals() {
  var hidden = "seen by eval"
  return eval("hidden")
}
log("eval", evals())
function indirect() { var q = 1; return (0, eval)("typeof q") }
log("indirect-eval", indirect())
