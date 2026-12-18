// Semantics-preserving minifier for classic scripts, built into ast_extractor.js (see README.md here).
// Drops comments and whitespace (token re-emission, explicit `;` wherever ASI ended a statement), then renames
// function-local bindings (never program-scope names, nothing in a file with `with` or direct eval). A binding that
// names a PascalCase function/class keeps its name (React displayName comes from Function.name).
import * as acorn from "acorn";

const RESERVED = new Set(("break case catch class const continue debugger default delete do else enum export extends false finally for " +
  "function if import in instanceof new null return super switch this throw true try typeof var void while with yield let static " +
  "implements interface package private protected public await arguments eval undefined NaN Infinity async of get set").split(" "));
// most frequent identifier characters of minified app code first: the short names gzip against the rest of the text
const FIRST = "etrnoaslicdupfmhgybvxkwRSCITFA_MPDBOLNHVjzKWqUGXJ$YQZ";
const REST = FIRST + "0123456789";
const nameAt = (i) => { let s = FIRST[i % FIRST.length]; i = Math.floor(i / FIRST.length); while (i > 0) { i--; s += REST[i % REST.length]; i = Math.floor(i / REST.length); } return s; };

const KEEP_COMMENT = /^!|@license|@preserve|^#\s*sourceURL=/;
const ASI = new Set(["ExpressionStatement", "VariableDeclaration", "ReturnStatement", "ThrowStatement", "BreakStatement", "ContinueStatement",
  "DebuggerStatement", "DoWhileStatement", "ImportDeclaration", "ExportAllDeclaration", "PropertyDefinition"]);
const isFnLike = (n) => n && (n.type === "FunctionExpression" || n.type === "ArrowFunctionExpression" || n.type === "ClassExpression") && !n.id;
const ID = /[\w$\\\u0080-￿#]/;

class Scope {
  constructor(parent, kind, strict) {
    this.parent = parent; this.kind = kind; this.strict = strict; // kind: top | fn | body | block | catch | name | class
    this.vars = new Map(); this.children = []; this.through = new Set();
    if (parent) parent.children.push(this);
  }
  varScope() { let s = this; while (s.kind !== "fn" && s.kind !== "body" && s.kind !== "top") s = s.parent; return s; }
}

export function analyzeScopes(ast, sourceType) {
  const top = new Scope(null, "top", sourceType === "module");
  const refs = []; // [Identifier, Scope]
  const namers = new Set(); // Identifier nodes whose binding names an anonymous function/class
  const shorthand = new Set(); // Identifier starts that are a shorthand property's key and value
  const fixed = new Set(); // names of bindings that keep their name outside the top scope
  let unsafe = sourceType === "module" ? "module" : null;

  const declare = (scope, id, extra) => {
    let b = scope.vars.get(id.name);
    if (!b) { b = { name: id.name, scope, refs: [], fixed: false, namesFn: false }; scope.vars.set(id.name, b); }
    Object.assign(b, extra);
    return b;
  };
  const keepName = (b) => { b.fixed = true; fixed.add(b.name); };
  const declareVar = (scope, id) => {
    // a body var that repeats a parameter is that parameter (sloppy) or is initialized from it: one binding either way
    const vs = scope.varScope();
    const b = (vs.kind === "body" && vs.parent.vars.get(id.name)) || declare(vs, id);
    // `catch (e) { var e = 1 }`: the var is the function's, its initializer writes the catch parameter. Two bindings
    // that one identifier stands for: both keep the name.
    for (let s = scope; s !== vs; s = s.parent) {
      const c = s.kind === "catch" && s.vars.get(id.name);
      if (c) { keepName(c); keepName(b); }
    }
  };
  const ref = (id, scope) => refs.push([id, scope]);
  const names = (p, cb) => { // binding identifiers of a pattern, nothing visited
    if (!p) return;
    if (p.type === "Identifier") cb(p);
    else if (p.type === "ObjectPattern") p.properties.forEach((q) => names(q.type === "RestElement" ? q.argument : q.value, cb));
    else if (p.type === "ArrayPattern") p.elements.forEach((e) => names(e, cb));
    else if (p.type === "AssignmentPattern") names(p.left, cb);
    else if (p.type === "RestElement") names(p.argument, cb);
  };

  const pattern = (p, scope, decl) => { // decl(id) declares; identifiers become refs either way
    if (!p) return;
    switch (p.type) {
      case "Identifier": if (decl) decl(p); ref(p, scope); return;
      case "ObjectPattern":
        for (const prop of p.properties) {
          if (prop.type === "RestElement") { pattern(prop.argument, scope, decl); continue; }
          if (prop.computed) visit(prop.key, scope);
          if (prop.shorthand) shorthand.add(prop.key.start);
          pattern(prop.value, scope, decl);
        }
        return;
      case "ArrayPattern": p.elements.forEach((e) => pattern(e, scope, decl)); return;
      case "AssignmentPattern":
        if (p.left.type === "Identifier" && isFnLike(p.right)) namers.add(p.left);
        pattern(p.left, scope, decl); visit(p.right, scope); return;
      case "RestElement": pattern(p.argument, scope, decl); return;
      default: visit(p, scope); // MemberExpression in an assignment target
    }
  };

  const hasUseStrict = (body) => {
    for (const s of body) { if (s.type !== "ExpressionStatement" || !s.directive) return false; if (s.directive === "use strict") return true; }
    return false;
  };

  // Annex B.3.3: a sloppy block function is also a var of the enclosing function, unless that var would clash with a
  // parameter or a lexical declaration on the way up. Every binding involved keeps the name: renaming the clashing
  // one would turn the var on.
  const annexB = (scope, id) => {
    keepName(declare(scope, id, { lexical: true }));
    const vs = scope.varScope();
    if (vs.kind === "top") return;
    const fs = vs.kind === "body" ? vs.parent : vs;
    if (fs.params?.has(id.name)) { keepName(fs.vars.get(id.name)); return; }
    for (let s = scope.parent; s !== vs.parent; s = s.parent) {
      const b = s.vars.get(id.name);
      if (b?.lexical) { keepName(b); return; }
    }
    keepName(declare(vs, id));
  };
  // Lexical declarations of a statement list go into `scope` before anything in it is visited (they are hoisted to its top).
  const hoistLexical = (list, scope) => {
    for (let s of list) {
      while (s.type === "LabeledStatement") s = s.body;
      if (s.type === "VariableDeclaration" && s.kind !== "var") s.declarations.forEach((d) => names(d.id, (id) => declare(scope, id, { lexical: true })));
      else if (s.type === "ClassDeclaration") declare(scope, s.id, { namesFn: true, lexical: true });
      else if (s.type === "FunctionDeclaration") {
        if (scope.kind === "block" && !scope.strict) annexB(scope, s.id);
        else declare(scope, s.id, { namesFn: true, lexical: scope.kind === "block" });
      }
    }
  };

  const fn = (n, scope) => {
    let outer = scope;
    if (n.type === "FunctionExpression" && n.id) { outer = new Scope(scope, "name", scope.strict); declare(outer, n.id, { namesFn: true }); ref(n.id, outer); }
    const strict = outer.strict || (n.body.type === "BlockStatement" && hasUseStrict(n.body.body));
    const f = new Scope(outer, "fn", strict);
    const simple = n.params.every((p) => p.type === "Identifier");
    f.params = new Set();
    n.params.forEach((p) => pattern(p, f, (id) => { declare(f, id); f.params.add(id.name); }));
    if (n.body.type !== "BlockStatement") { visit(n.body, f); return; }
    const body = simple ? f : new Scope(f, "body", strict);
    hoistLexical(n.body.body, body);
    n.body.body.forEach((s) => visit(s, body));
  };

  const block = (list, scope, kind = "block") => {
    const s = new Scope(scope, kind, scope.strict);
    hoistLexical(list, s);
    list.forEach((x) => visit(x, s));
  };

  const cls = (n, scope) => {
    if (n.type === "ClassDeclaration") ref(n.id, scope);
    const c = new Scope(scope, "class", true);
    if (n.type === "ClassExpression" && n.id) { declare(c, n.id, { namesFn: true }); ref(n.id, c); }
    visit(n.superClass, c);
    for (const m of n.body.body) {
      if (m.type === "StaticBlock") { block(m.body, c, "body"); continue; }
      if (m.computed) visit(m.key, c);
      if (m.value) visit(m.value, c);
    }
  };

  function visit(n, scope) {
    if (!n) return;
    switch (n.type) {
      case "Identifier": ref(n, scope); return;
      case "FunctionDeclaration": ref(n.id, scope); fn(n, scope); return;
      case "FunctionExpression": case "ArrowFunctionExpression": fn(n, scope); return;
      case "ClassDeclaration": case "ClassExpression": cls(n, scope); return;
      case "BlockStatement": block(n.body, scope); return;
      case "StaticBlock": block(n.body, scope, "body"); return;
      case "VariableDeclaration":
        for (const d of n.declarations) {
          if (d.id.type === "Identifier" && isFnLike(d.init)) namers.add(d.id);
          pattern(d.id, scope, n.kind === "var" ? (id) => declareVar(scope, id) : null);
          visit(d.init, scope);
        }
        return;
      case "ForStatement": case "ForInStatement": case "ForOfStatement": {
        const head = n.type === "ForStatement" ? n.init : n.left;
        const s = new Scope(scope, "block", scope.strict);
        if (head && head.type === "VariableDeclaration" && head.kind !== "var") head.declarations.forEach((d) => names(d.id, (id) => declare(s, id, { lexical: true })));
        if (head && head.type !== "VariableDeclaration" && n.type !== "ForStatement") pattern(head, s, null); else visit(head, s);
        visit(n.test, s); visit(n.update, s); visit(n.right, s); visit(n.body, s);
        return;
      }
      case "CatchClause": {
        const s = new Scope(scope, "catch", scope.strict);
        pattern(n.param, s, (id) => declare(s, id, { lexical: n.param.type !== "Identifier" })); // only `catch (e)` admits a var e
        block(n.body.body, s);
        return;
      }
      case "SwitchStatement": {
        visit(n.discriminant, scope);
        const s = new Scope(scope, "block", scope.strict);
        hoistLexical(n.cases.flatMap((c) => c.consequent), s);
        n.cases.forEach((c) => { visit(c.test, s); c.consequent.forEach((x) => visit(x, s)); });
        return;
      }
      case "AssignmentExpression":
        if (n.left.type === "Identifier" && n.operator === "=" && isFnLike(n.right)) namers.add(n.left);
        pattern(n.left, scope, null); visit(n.right, scope); return;
      case "MemberExpression": visit(n.object, scope); if (n.computed) visit(n.property, scope); return;
      case "Property":
        if (n.computed) visit(n.key, scope);
        if (n.shorthand) shorthand.add(n.key.start);
        visit(n.value, scope); return;
      case "MethodDefinition": case "PropertyDefinition": if (n.computed) visit(n.key, scope); visit(n.value, scope); return;
      case "LabeledStatement": visit(n.body, scope); return;
      case "IfStatement": // sloppy `if (x) function f() {}` is a block of its own (Annex B.3.4)
        visit(n.test, scope);
        for (const b of [n.consequent, n.alternate]) if (b && b.type === "FunctionDeclaration") block([b], scope); else visit(b, scope);
        return;
      case "BreakStatement": case "ContinueStatement": case "MetaProperty": case "PrivateIdentifier": case "Literal": case "ThisExpression": case "Super": return;
      case "WithStatement": unsafe = unsafe || "with"; break;
      case "CallExpression": if (n.callee.type === "Identifier" && n.callee.name === "eval") unsafe = unsafe || "eval"; break;
      case "ImportDeclaration": case "ExportNamedDeclaration": case "ExportDefaultDeclaration": case "ExportAllDeclaration": unsafe = unsafe || "module"; break;
      default: break;
    }
    for (const k in n) {
      if (k === "type" || k === "start" || k === "end") continue;
      const v = n[k];
      if (Array.isArray(v)) { for (const c of v) if (c && typeof c.type === "string") visit(c, scope); } else if (v && typeof v.type === "string") visit(v, scope);
    }
  }

  top.strict = top.strict || hasUseStrict(ast.body);
  for (const s of ast.body) { // program scope: var and function are global, lexical too (one global lexical environment)
    if (s.type === "VariableDeclaration") s.declarations.forEach((d) => names(d.id, (id) => declare(top, id)));
    else if ((s.type === "FunctionDeclaration" || s.type === "ClassDeclaration") && s.id) declare(top, s.id);
  }
  ast.body.forEach((s) => visit(s, top));
  const resolve = (id, scope) => {
    for (let s = scope; s; s = s.parent) { const b = s.vars.get(id.name); if (b) return b; }
    return null;
  };
  const idmap = new Map();
  for (const [id, scope] of refs) {
    let b = resolve(id, scope);
    if (!b) { b = declare(top, id, { implicit: true }); } // undeclared: a global
    idmap.set(id, b);
    b.refs.push(id);
    if (namers.has(id)) b.namesFn = true;
    for (let s = scope; s && s !== b.scope; s = s.parent) s.through.add(b);
  }
  return { top, shorthand, fixed, unsafe, idmap };
}

function assignNames(scopes) {
  const { top, fixed } = scopes;
  const renames = new Map();
  const keep = (b) => b.fixed || b.name === "arguments" || b.name === "eval" || (b.namesFn && /^[A-Z]/.test(b.name));
  const finalName = (b) => b.newName || b.name;
  // names kept below the top scope can be captured from any depth: never hand them out
  const walkFixed = (s) => { if (s !== top) for (const b of s.vars.values()) if (keep(b)) fixed.add(b.name); s.children.forEach(walkFixed); };
  walkFixed(top);
  const visit = (s) => {
    if (s !== top) {
      const avoid = new Set();
      for (const b of s.through) avoid.add(finalName(b));
      // a body or catch block may not redeclare a parameter name
      if (s.kind === "body" || s.parent.kind === "catch") for (const b of s.parent.vars.values()) avoid.add(finalName(b));
      const own = [...s.vars.values()].filter((b) => !keep(b)).sort((a, b) => b.refs.length - a.refs.length);
      for (const b of s.vars.values()) if (keep(b)) avoid.add(b.name);
      let i = 0;
      for (const b of own) {
        let n;
        for (;;) { n = nameAt(i++); if (!RESERVED.has(n) && !avoid.has(n) && !fixed.has(n)) break; }
        b.newName = n;
        if (n !== b.name) for (const id of b.refs) renames.set(id.start, n);
      }
    }
    s.children.forEach(visit);
  };
  visit(top);
  return renames;
}

export function parse(src, extra) {
  const base = { ecmaVersion: "latest", allowHashBang: true, ...extra };
  try { return [acorn.parse(src, { ...base, sourceType: "script", allowReturnOutsideFunction: true }), "script"]; } catch (e) {
    try { return [acorn.parse(src, { ...base, sourceType: "module" }), "module"]; } catch (_) { throw e; }
  }
}

const isTemplate = (t) => t === "template" || t === "invalidTemplate" || t === "`" || t === "${";
// A server that names no charset gets the file decoded as Latin-1: literals spell non-ASCII as \u escapes, which mean
// the same in strings, regexps and untagged templates. `\` + LS/PS is a line continuation there: nothing.
const hex = (c) => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0");
const toAscii = (text) => text.replace(/\\[\s\S]|[^\0-\x7f]/g, (m) =>
  m.length === 1 ? hex(m) : m.charCodeAt(1) < 0x80 ? m : m[1] === "\u2028" || m[1] === "\u2029" ? "" : hex(m[1]));

// -> { code, unsafe, fallback }. Renames locals unless the file is already minified (whitespace removal saves under
// 5%: renaming it again measured larger after gzip). check: reparse the output and require the same AST
// modulo a consistent renaming of local bindings; a renamed output that fails falls back to whitespace-only
// (fallback says why), and a whitespace-only output that fails throws.
export function minify(src, { check = true } = {}) {
  const tokens = []; const comments = [];
  const [ast, sourceType] = parse(src, { onToken: tokens, onComment: comments });
  // statement end offset -> true when ASI ended it (no `;` in the source). Either way its `;` may go before a `}`.
  const ends = new Map();
  const tagged = new Set(); // template chunks whose raw text a tag function can read
  const walk = (n, parent) => {
    if (n.type === "TaggedTemplateExpression") n.quasi.quasis.forEach((q) => tagged.add(q.start));
    if (ASI.has(n.type) && !(n.type === "VariableDeclaration" && parent && /^For/.test(parent.type))) ends.set(n.end, src.charCodeAt(n.end - 1) !== 59);
    for (const k in n) {
      if (k === "type" || k === "start" || k === "end") continue;
      const v = n[k];
      if (Array.isArray(v)) { for (const c of v) if (c && typeof c.type === "string") walk(c, n); } else if (v && typeof v.type === "string") walk(v, n);
    }
  };
  walk(ast, null);

  const emit = (renames, shorthand) => {
    let out = ""; let prev = null; let prevType = null; let ci = 0; let pending = false;
    const flushComments = (upto) => {
      for (; ci < comments.length && comments[ci].start < upto; ci++) {
        const c = comments[ci]; if (!KEEP_COMMENT.test(c.value)) continue;
        if (pending) { out += ";"; pending = false; }
        const text = src.slice(c.start, c.end);
        if (c.type === "Line") { if (out && !out.endsWith("\n")) out += "\n"; out += text + "\n"; } else out += text;
        prev = null; prevType = null;
      }
    };
    for (const t of tokens) {
      const type = t.type.label;
      if (type === "eof") break;
      flushComments(t.start);
      if (type === ";" && ends.get(t.end) === false) { pending = true; continue; }
      let text = src.slice(t.start, t.end);
      if (type === "string" || type === "regexp" || (type === "template" && !tagged.has(t.start))) text = toAscii(text);
      if (pending) { pending = false; if (text !== "}") { out += ";"; prev = ";"; prevType = ";"; } }
      if (renames && type === "name") {
        const n = renames.get(t.start);
        if (n !== undefined) text = shorthand.has(t.start) ? `${text}:${n}` : n;
      }
      if (prev !== null && needSpace(prev, prevType, text, type)) out += " ";
      out += text; prev = text; prevType = type;
      if (ends.get(t.end) === true && type !== ";") pending = true;
    }
    flushComments(Infinity);
    if (pending) out += ";";
    return out;
  };

  const plain = emit(null, null);
  let unsafe = null; let fallback = null;
  if (plain.length < src.length * 0.95) {
    const sc = analyzeScopes(ast, sourceType);
    unsafe = sc.unsafe;
    const renames = unsafe ? null : assignNames(sc);
    if (renames && renames.size) {
      const code = emit(renames, sc.shorthand);
      fallback = check ? sameProgram(ast, sourceType, code, sc) : null;
      if (!fallback) return { code, unsafe, fallback };
    }
  }
  const why = check && sameProgram(ast, sourceType, plain, null);
  if (why) throw new Error("minify self-check failed: " + why);
  return { code: plain, unsafe, fallback };
}

// null when +code+ parses to +ast+ again, identifiers aside from a consistent renaming of non-global bindings
// (sc: the input's scope analysis; null means no identifier may change). Otherwise the first difference.
export function sameProgram(ast, sourceType, code, sc) {
  let b, bt;
  try { [b, bt] = parse(code); } catch (e) { return "reparse: " + e.message; }
  if (bt !== sourceType) return "source type " + bt;
  const sb = sc && analyzeScopes(b, bt);
  const fwd = new Map(); const back = new Map(); let fail = null;
  const cmp = (x, y) => {
    if (fail) return;
    if (x === y) return;
    if (!x || !y || typeof x !== "object" || typeof y !== "object") { if (!(Number.isNaN(x) && Number.isNaN(y))) fail = `value ${x} vs ${y}`; return; }
    if (Array.isArray(x)) { if (!Array.isArray(y) || x.length !== y.length) { fail = "list length"; return; } for (let i = 0; i < x.length; i++) cmp(x[i], y[i]); return; }
    if (typeof x.type !== "string") { for (const k of Object.keys(x)) cmp(x[k], y[k]); return; }
    if (x.type !== y.type) { fail = `${x.type} vs ${y.type} at ${x.start}`; return; }
    if (x.regex) { if (x.regex.flags !== y.regex.flags || toAscii(x.regex.pattern) !== y.regex.pattern) fail = `regexp at ${x.start}`; return; }
    if (x.type === "TemplateElement") { if (x.value.cooked !== y.value.cooked || x.tail !== y.tail) fail = `template at ${x.start}`; return; }
    if (x.type === "TaggedTemplateExpression" && x.quasi.quasis.some((q, i) => q.value.raw !== y.quasi.quasis[i]?.value.raw)) { fail = `tagged template at ${x.start}`; return; }
    if (x.type === "Identifier") {
      if (x.name === y.name && !sc) return;
      const ba = sc && sc.idmap.get(x); const bb = sb && sb.idmap.get(y);
      if (!ba || !bb) { if (x.name !== y.name || !ba !== !bb) fail = `identifier ${x.name} -> ${y.name} at ${x.start}`; return; }
      if (ba.scope === sc.top && x.name !== y.name) { fail = `global ${x.name} renamed at ${x.start}`; return; }
      if (fwd.has(ba) ? fwd.get(ba) !== bb : back.has(bb)) { fail = `binding of ${x.name} -> ${y.name} at ${x.start} differs`; return; }
      fwd.set(ba, bb); back.set(bb, ba); return;
    }
    for (const k in x) {
      if (k === "start" || k === "end" || k === "raw" || (k === "shorthand" && x.type === "Property")) continue;
      if (k === "directive" && toAscii(x[k]) === y[k]) continue;
      cmp(x[k], y[k]);
    }
  };
  cmp(ast, b);
  return fail;
}

function needSpace(a, at, b, bt) {
  if (isTemplate(at) || isTemplate(bt)) return false;
  const x = a[a.length - 1]; const y = b[0];
  if (ID.test(x) && ID.test(y)) return true;
  if (at === "regexp" && ID.test(y)) return true;
  if ((x === "+" || x === "-") && y === x) return true;
  if (x === "/" && (y === "/" || y === "*")) return true;
  if (x === "<" && y === "!") return true; // <!-- is a comment in scripts
  if (a === "--" && y === ">") return true; // so is --> at a line start
  if (at === "num" && y === "." && /^[\d_]+$/.test(a)) return true;
  return false;
}
