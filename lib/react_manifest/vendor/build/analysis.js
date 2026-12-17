// Native pipeline analysis, built into ast_extractor.js through entry.js (see README.md in this directory).
//   analyzeSource  : top-level definitions, free references and the "pinned" verdict of one app file
//   analyzeVendor  : UMD/IIFE header analysis (exports, externals, bundler shape) of one vendor file
//   memberUsage    : which members of a global namespace (MaterialUI.X, const { X } = MaterialUI) a file uses
//   shake          : member-level reachability shaking of an exports-parameter UMD (docs/spikes/umd.md, B2)
import * as acorn from "acorn";
import jsx from "acorn-jsx";

// Collects every JSX element and fragment as it is parsed (inner ones first): the lowering works from that list, and a
// file with none (and no lexical rewrites) is already a classic script.
const JsxParser = acorn.Parser.extend(jsx(), (Base) => class extends Base {
  jsx_parseElementAt(startPos, startLoc) {
    const node = super.jsx_parseElementAt(startPos, startLoc);
    (this.jsxNodes ||= []).push(node);
    return node;
  }
});
const parseOpts = { ecmaVersion: "latest", allowHashBang: true };

// Module first (import/export, top-level await), then classic script (sloppy-only code).
export function parseAuto(src) {
  let prog;
  let parser;
  const run = (sourceType, extra) => { parser = new JsxParser({ ...parseOpts, sourceType, ...extra }, src); return parser.parse(); };
  try {
    prog = run("module");
  } catch (e) {
    try {
      prog = run("script", { allowReturnOutsideFunction: true });
    } catch (_) {
      throw e;
    }
  }
  Object.defineProperty(prog, "source", { value: src }); // non-enumerable: walkers skip it; analyzeProgram reads line numbers from it
  Object.defineProperty(prog, "jsxNodes", { value: parser.jsxNodes || [] });
  return prog;
}
const parseScript = (src) => acorn.parse(src, { ...parseOpts, sourceType: "script", allowReturnOutsideFunction: true });

const isNode = (v) => v && typeof v.type === "string";
function walk(node, fn, parent = null) {
  if (fn(node, parent) === false) return;
  for (const k in node) {
    if (k === "type" || k === "start" || k === "end") continue;
    const v = node[k];
    if (Array.isArray(v)) { for (const c of v) if (isNode(c)) walk(c, fn, node); }
    else if (isNode(v)) walk(v, fn, node);
  }
}
const propName = (m) => (m.computed ? (m.property.type === "Literal" ? String(m.property.value) : null) : m.property.name);
const isId = (n, name) => n && n.type === "Identifier" && (name === undefined || n.name === name);
const isFn = (n) => n.type === "FunctionDeclaration" || n.type === "FunctionExpression" || n.type === "ArrowFunctionExpression";
const HOSTS = new Set(["window", "globalThis", "self"]);

function patternNames(p, set) {
  switch (p.type) {
    case "Identifier": set.add(p.name); break;
    case "ObjectPattern": p.properties.forEach((q) => patternNames(q.type === "RestElement" ? q.argument : q.value, set)); break;
    case "ArrayPattern": p.elements.forEach((q) => q && patternNames(q, set)); break;
    case "AssignmentPattern": patternNames(p.left, set); break;
    case "RestElement": patternNames(p.argument, set); break;
  }
  return set;
}

// Scope resolver. One pass over `root` (a Program, or any sub-node when a caller wants just its free names) that
// returns what the linker needs:
//   imports   free identifier references of any casing, plus static `window.X` / `globalThis.X` / `self.X` reads
//   weak      free names only seen under `typeof` (they may legitimately be missing)
//   exported  globals created by `window.X =`, `Object.assign(window, {X})`, `Object.defineProperty(window, "X")`,
//             top-level `this.X =` and undeclared `X = ...`
//   top       the Program scope's own bindings (var/let/const/function/class, destructured), imports excluded
//   hazards   dynamic global access the linker cannot see: [{line, kind}]
const IDENT = /^[A-Za-z_$][\w$]*$/;
const lineOf = (src, pos) => { let n = 1; for (let i = src.indexOf("\n"); i !== -1 && i < pos; i = src.indexOf("\n", i + 1)) n++; return n; };
const staticName = (n) => { // static string a property/argument names, or undefined
  if (n.type === "Literal" && typeof n.value === "string") return n.value;
  if (n.type === "TemplateLiteral" && !n.expressions.length) return n.quasis[0].value.cooked;
};

function scan(root, src) {
  const imports = new Set(), weak = new Set(), exported = new Set(), hazards = [];
  const sloppy = root.sourceType === "script";
  const scopes = [];
  const guards = []; // names tested by an enclosing `typeof X` / `window.X` condition: their refs may be absent by design
  let plainThis = 0; // > 0 inside a function or class body, where `this` is not the global object
  const find = (name) => { for (let i = scopes.length - 1; i >= 0; i--) { const k = scopes[i].get(name); if (k) return k; } return null; };
  const hazard = (n, kind) => hazards.push({ line: src ? lineOf(src, n.start) : null, kind });
  // `window` / `globalThis` still mean the global object when an IIFE takes them as a parameter; `self` is too often a local alias.
  const host = (n) => isId(n) && HOSTS.has(n.name) && (!find(n.name) || (find(n.name) === "param" && n.name !== "self"));
  const free = (n, name) => isId(n, name) && !find(n.name);
  const declare = (set, names, kind) => names.forEach((n) => set.set(n, kind));
  const hoistVars = (stmts, set) => stmts.forEach((s) => walk(s, (n) => {
    if (isFn(n) || n.type === "ClassDeclaration" || n.type === "ClassExpression") {
      if (sloppy && n.type === "FunctionDeclaration" && n.id) set.set(n.id.name, "var"); // Annex B: block functions leak to the function
      return false;
    }
    if (n.type === "VariableDeclaration" && n.kind === "var") n.declarations.forEach((d) => declare(set, patternNames(d.id, new Set()), "var"));
  }));
  const lexical = (stmts, set) => stmts.forEach((s) => {
    const d = /^Export/.test(s.type) && s.declaration ? s.declaration : s;
    if (d.type === "VariableDeclaration" && d.kind !== "var") d.declarations.forEach((x) => declare(set, patternNames(x.id, new Set()), "lex"));
    else if ((d.type === "ClassDeclaration" || d.type === "FunctionDeclaration") && d.id) set.set(d.id.name, "lex");
  });
  const ref = (name) => (guards.some((g) => g.has(name)) ? weak : imports).add(name);
  const guardNames = (test) => {
    const g = new Set();
    walk(test, (m) => {
      if (m.type === "UnaryExpression" && m.operator === "typeof" && isId(m.argument) && !find(m.argument.name)) g.add(m.argument.name);
      else if (m.type === "MemberExpression" && host(m.object) && !m.computed) g.add(m.property.name);
      else if (isFn(m)) return false;
    });
    return g;
  };
  const withScope = (set, f) => { scopes.push(set); f(); scopes.pop(); };
  const children = (n) => { for (const k in n) { if (k === "type" || k === "start" || k === "end") continue; const v = n[k]; if (Array.isArray(v)) v.forEach((c) => isNode(c) && visit(c)); else if (isNode(v)) visit(v); } };
  const pat = (p) => { // refs inside a binding pattern (defaults, computed keys)
    if (!p) return;
    switch (p.type) {
      case "ObjectPattern": p.properties.forEach((q) => { if (q.type === "RestElement") pat(q.argument); else { if (q.computed) visit(q.key); pat(q.value); } }); break;
      case "ArrayPattern": p.elements.forEach(pat); break;
      case "AssignmentPattern": pat(p.left); visit(p.right); break;
      case "RestElement": pat(p.argument); break;
    }
  };
  // `window.X` / `window["X"]` / `window[expr]` -> static name, or undefined (hazard recorded for a dynamic one)
  const hostName = (m) => {
    if (!m.computed) return m.property.name;
    const s = staticName(m.property);
    if (s === undefined) hazard(m, `${m.object.name}[expr]`);
    return s;
  };
  const exportsOf = (call) => { // Object.assign(window, {...}) / Object.defineProperty(window, "X", ...)
    const [t, a, b] = call.arguments;
    const prop = !call.callee.computed && call.callee.property.name;
    if (!free(call.callee.object, "Object") || !t || !host(t)) return;
    if (prop === "assign") {
      call.arguments.slice(1).forEach((o) => {
        if (o.type !== "ObjectExpression") return hazard(o, "dynamic-global-export");
        o.properties.forEach((p) => {
          const k = p.type === "Property" && (p.computed ? staticName(p.key) : p.key.name ?? staticName(p.key));
          if (k) exported.add(k); else hazard(p, "dynamic-global-export");
        });
      });
    } else if (prop === "defineProperty") {
      const k = a && staticName(a);
      if (k) exported.add(k); else hazard(call, "dynamic-global-export");
    }
  };
  function visit(n) {
    if (!n) return;
    switch (n.type) {
      case "Identifier": if (!find(n.name)) ref(n.name); return;
      case "ConditionalExpression": case "IfStatement": case "LogicalExpression": {
        const g = guardNames(n.test || n.left);
        if (g.size) guards.push(g);
        children(n);
        if (g.size) guards.pop();
        return;
      }
      case "JSXOpeningElement": case "JSXOpeningFragment": {
        if (n.type === "JSXOpeningFragment") return;
        let nm = n.name;
        while (nm.type === "JSXMemberExpression") nm = nm.object;
        if (nm.type === "JSXIdentifier" && nm.name !== "this" && (n.name.type === "JSXMemberExpression" || !/^[a-z]/.test(nm.name)) && !find(nm.name)) imports.add(nm.name);
        n.attributes.forEach(visit);
        return;
      }
      case "FunctionDeclaration": case "FunctionExpression": case "ArrowFunctionExpression": {
        const set = new Map(), arrow = n.type === "ArrowFunctionExpression";
        if (n.type === "FunctionExpression" && n.id) set.set(n.id.name, "fn");
        if (!arrow) set.set("arguments", "var");
        n.params.forEach((p) => declare(set, patternNames(p, new Set()), "param"));
        if (n.body.type === "BlockStatement") { hoistVars(n.body.body, set); lexical(n.body.body, set); }
        if (!arrow) plainThis++;
        withScope(set, () => { n.params.forEach(pat); visit(n.body); });
        if (!arrow) plainThis--;
        return;
      }
      case "ClassDeclaration": case "ClassExpression": {
        const set = new Map(); if (n.type === "ClassExpression" && n.id) set.set(n.id.name, "lex");
        withScope(set, () => { visit(n.superClass); plainThis++; n.body.body.forEach(visit); plainThis--; });
        return;
      }
      case "MethodDefinition": case "PropertyDefinition": if (n.computed) visit(n.key); visit(n.value); return;
      case "StaticBlock": { const set = new Map(); hoistVars(n.body, set); lexical(n.body, set); plainThis++; withScope(set, () => n.body.forEach(visit)); plainThis--; return; }
      case "BlockStatement": { const set = new Map(); lexical(n.body, set); withScope(set, () => n.body.forEach(visit)); return; }
      case "ForStatement": { const set = new Map(); if (n.init && n.init.type === "VariableDeclaration" && n.init.kind !== "var") n.init.declarations.forEach((d) => declare(set, patternNames(d.id, new Set()), "lex")); withScope(set, () => { visit(n.init); visit(n.test); visit(n.update); visit(n.body); }); return; }
      case "ForInStatement": case "ForOfStatement": { const set = new Map(); if (n.left.type === "VariableDeclaration" && n.left.kind !== "var") n.left.declarations.forEach((d) => declare(set, patternNames(d.id, new Set()), "lex")); withScope(set, () => { visit(n.left); visit(n.right); visit(n.body); }); return; }
      case "CatchClause": { const set = new Map(); if (n.param) declare(set, patternNames(n.param, new Set()), "param"); withScope(set, () => { pat(n.param); visit(n.body); }); return; }
      case "SwitchStatement": { const set = new Map(); n.cases.forEach((c) => lexical(c.consequent, set)); visit(n.discriminant); withScope(set, () => n.cases.forEach((c) => { visit(c.test); c.consequent.forEach(visit); })); return; }
      case "VariableDeclaration": n.declarations.forEach((d) => { pat(d.id); visit(d.init); }); return;
      case "MemberExpression": {
        const h = host(n.object);
        if (h) { const p = hostName(n); if (p && IDENT.test(p)) ref(p); } else visit(n.object);
        if (n.computed && !(h && staticName(n.property) !== undefined)) visit(n.property);
        return;
      }
      case "AssignmentExpression": {
        const l = n.left;
        if (isId(l)) {
          if (!find(l.name)) { imports.add(l.name); if (n.operator === "=") exported.add(l.name); } // undeclared `X = ...` makes a global
        } else if (l.type === "MemberExpression" && host(l.object)) {
          const p = hostName(l);
          if (p && IDENT.test(p)) { exported.add(p); if (n.operator !== "=") imports.add(p); }
          if (l.computed && staticName(l.property) === undefined) visit(l.property);
        } else if (l.type === "MemberExpression" && l.object.type === "ThisExpression" && !plainThis && !l.computed) {
          exported.add(l.property.name);
        } else visit(l);
        visit(n.right);
        return;
      }
      case "UnaryExpression":
        if (n.operator === "typeof") {
          const a = n.argument;
          if (isId(a)) { if (!find(a.name)) weak.add(a.name); return; }
          if (a.type === "MemberExpression" && host(a.object)) { const p = hostName(a); if (p && IDENT.test(p)) weak.add(p); return; }
        }
        visit(n.argument);
        return;
      case "CallExpression": case "NewExpression": {
        const c = n.callee;
        if (isId(c) && !find(c.name)) {
          if (c.name === "eval" && n.type === "CallExpression") hazard(n, "eval");
          else if (c.name === "Function") hazard(n, "Function");
        } else if (c.type === "MemberExpression" && !c.computed && n.type === "CallExpression") {
          if (c.property.name === "getConstructor" && isId(c.object, "ReactRailsUJS")) hazard(n, "ReactRailsUJS.getConstructor");
          else if (/^write(ln)?$/.test(c.property.name) && free(c.object, "document")) hazard(n, "document.write");
          else exportsOf(n);
        }
        children(n);
        return;
      }
      case "WithStatement": hazard(n, "with"); children(n); return;
      case "Property": if (n.computed) visit(n.key); visit(n.value); return;
      case "LabeledStatement": visit(n.body); return;
      case "BreakStatement": case "ContinueStatement": case "MetaProperty": case "ImportDeclaration": case "ExportAllDeclaration": return;
      case "ExportSpecifier": visit(n.local); return;
      default: children(n);
    }
  }
  let top = [];
  if (root.type === "Program") {
    const set = new Map();
    hoistVars(root.body, set); lexical(root.body, set);
    const own = [...set.keys()];
    root.body.forEach((s) => s.type === "ImportDeclaration" && s.specifiers.forEach((x) => set.set(x.local.name, "import")));
    top = own;
    withScope(set, () => root.body.forEach(visit));
  } else visit(root);
  return { imports, weak: new Set([...weak].filter((w) => !imports.has(w))), exported, top, hazards };
}

// Every free name of `root`, weak ones included.
const freeRefs = (root) => { const s = scan(root); return new Set([...s.imports, ...s.weak]); };

// ---------------------------------------------------------------- app source

// Callees whose top-level call is accepted as side-effect free when the result is only attached to a local
// declaration (`Foo.propTypes = { a: PropTypes.shape({}) }`).
const PURE_ROOTS = new Set(["PropTypes", "React", "Object", "Array", "Symbol", "Math", "JSON", "Number", "String"]);

const NEW_PURE = new Set(["WeakMap", "Map", "Set", "WeakSet", "RegExp", "Date", "Error"]);

function rootOf(n) { while (n.type === "MemberExpression") n = n.object; return n; }

function plainValue(n) { // no call, assignment or update runs when this expression is evaluated
  let ok = true;
  walk(n, (m) => {
    if (!ok || isFn(m) || m.type === "ClassExpression") return false;
    if (m.type === "CallExpression" || m.type === "NewExpression") {
      const r = rootOf(m.callee);
      if (!(isId(r) && (PURE_ROOTS.has(r.name) || (m.type === "NewExpression" && NEW_PURE.has(r.name))))) ok = false;
    } else if (["AssignmentExpression", "UpdateExpression", "TaggedTemplateExpression", "AwaitExpression", "YieldExpression"].includes(m.type)) ok = false;
    return ok;
  });
  return ok;
}

export function analyzeSource(content) {
  return analyzeProgram(parseAuto(content));
}

// Takes an already-parsed program so a caller can reuse the same AST for other passes.
export function analyzeProgram(prog) {
  const defs = new Set();
  const decls = [];
  for (const node of prog.body) {
    const d = (node.type === "ExportNamedDeclaration" || node.type === "ExportDefaultDeclaration") && node.declaration ? node.declaration : node;
    if (d.type === "VariableDeclaration") d.declarations.forEach((x) => patternNames(x.id, defs));
    else if ((d.type === "FunctionDeclaration" || d.type === "ClassDeclaration") && d.id) defs.add(d.id.name);
    decls.push(d);
  }
  let pinned = false;
  let impure = false; // a top-level initializer that runs code: pins only a file with no component or hook (ADR 0001 5.3)
  for (const d of decls) {
    switch (d.type) {
      case "VariableDeclaration": if (d.declarations.some((x) => x.init && !plainValue(x.init))) impure = true; break;
      case "FunctionDeclaration": case "ClassDeclaration": case "EmptyStatement":
      case "ImportDeclaration": case "ExportNamedDeclaration": case "ExportAllDeclaration":
        break;
      case "ExportDefaultDeclaration":
        if (!isId(d.declaration)) pinned = true;
        break;
      case "ExpressionStatement": {
        if (d.directive) break;
        const e = d.expression;
        if (e.type === "AssignmentExpression" && e.operator === "=" && (e.left.type === "MemberExpression" || isId(e.left))) {
          const r = rootOf(e.left);
          if (isId(r) && HOSTS.has(r.name) && e.left.type === "MemberExpression" && isId(e.left.object)) {
            if (!plainValue(e.right)) pinned = true; // `window.X = X` is an export, `window.X = register()` runs code
          } else if (isId(r) && defs.has(r.name) && plainValue(e.right)) break;
          else pinned = true;
        } else pinned = true;
        break;
      }
      default: pinned = true;
    }
  }
  if (impure && ![...defs].some((n) => /^(?:[A-Z]|use[A-Z])/.test(n))) pinned = true;
  const r = scan(prog, prog.source);
  return { definitions: [...new Set([...r.top, ...r.exported])], usages: [...r.imports], weak_imports: [...r.weak],
           assigned: [...r.exported].filter((n) => ![...r.top].includes(n)), hazards: r.hazards, pinned,
           empty: prog.body.length === 0 };
}

// ---------------------------------------------------------------- vendor header analysis

let SRC = "";
const srcOf = (n) => SRC.slice(n.start, Math.min(n.end, n.start + 4000));

function findWrapper(prog) {
  // Descend only through statement/IIFE spine, never into factory arguments, so cost is O(spine).
  let best = null;
  const visit = (n, depth) => {
    if (!n || depth > 8 || best) return;
    switch (n.type) {
      case "ExpressionStatement": return visit(n.expression, depth + 1);
      case "UnaryExpression": return visit(n.argument, depth + 1);
      case "SequenceExpression": return n.expressions.forEach((e) => visit(e, depth + 1));
      case "CallExpression": {
        let c = n.callee;
        if (c.type === "MemberExpression" && c.object.type === "FunctionExpression") c = c.object; // (function(){}).call(this)
        if (c.type === "FunctionExpression") {
          const looksUmd = c.params.length >= 2 && /define/.test(srcOf(c));
          if (looksUmd) { best = { call: n, fn: c }; return; }
          return (c.body.body || []).forEach((s) => visit(s, depth + 1));
        }
        return;
      }
    }
  };
  prog.body.forEach((s) => visit(s, 0));
  return best;
}

// root member: `root.X`, `root["X"]`, `(root = ...).X`, `root.X = {}`; returns {name, exported}
function rootMember(n, root) {
  if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression") {
    const r = rootMember(n.left, root);
    if (r) return { name: r.name, exported: true };
    return null;
  }
  if (n.type === "MemberExpression") {
    const o = n.object;
    const rooted = isId(o, root) || (o.type === "AssignmentExpression" && isId(o.left, root));
    if (rooted) return { name: propName(n), exported: false };
  }
  return null;
}

function analyzeWrapper(w) {
  const [rootP, factP] = w.fn.params.map((p) => p.name);
  const defineDeps = [];
  const requires = [];
  const factoryCalls = [];
  walk(w.fn.body, (n, parent) => {
    if (n.type !== "CallExpression") return;
    if (isId(n.callee, "define") && n.arguments[0] && n.arguments[0].type === "ArrayExpression")
      defineDeps.push(n.arguments[0].elements.map((e) => e.value));
    if (isId(n.callee, "require") && n.arguments[0] && n.arguments[0].type === "Literal") requires.push(n.arguments[0].value);
    if (isId(n.callee, factP)) factoryCalls.push({ call: n, parent });
  });
  const mentionsRoot = (n) => { let hit = false; walk(n, (m) => { if (isId(m, rootP)) hit = true; }); return hit; };
  const g = factoryCalls.find((f) => mentionsRoot(f.call) || (f.parent && f.parent.type === "AssignmentExpression" && mentionsRoot(f.parent.left)));
  const globals = [];
  const argInfo = [];
  if (g) {
    if (g.parent && g.parent.type === "AssignmentExpression") {
      const m = rootMember(g.parent.left, rootP);
      if (m) globals.push(m.name);
    }
    g.call.arguments.forEach((a, i) => {
      const m = rootMember(a, rootP);
      if (m && m.exported) { globals.push(m.name); argInfo.push({ i, role: "exports" }); }
      else if (m) argInfo.push({ i, role: "external", global: m.name });
      else argInfo.push({ i, role: "other" });
    });
  }
  const deps = defineDeps[0] || null; // AMD list, positional with factory args
  const externals = [];
  const reqOrder = [...new Set(requires)];
  let ri = 0;
  for (const a of argInfo) {
    if (a.role !== "external") continue;
    const module = deps ? deps[a.i] : reqOrder[ri];
    ri++;
    externals.push({ module: module || null, global: a.global });
  }
  return { globals, externals, amdDeps: deps, exportsParam: !!deps && deps[0] === "exports" };
}

const factoryFn = (w) => w.call.arguments.find((a) => a.type === "FunctionExpression" || a.type === "ArrowFunctionExpression");

function fallbackGlobals(prog) {
  // no parameterised UMD wrapper: inline `define` branch assignments, then this./window./globalThis. assignments
  const out = new Set();
  const consider = (cons) => walk(cons, (n) => {
    if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" && n.left.object.type === "Identifier") {
      const p = propName(n.left);
      if (p && p !== "exports" && p !== "default" && !["module", "exports"].includes(n.left.object.name)) out.add(p);
    }
  });
  let inlineDefine = /\bdefine\.amd\b/.test(SRC);
  walk(prog, (n) => {
    if ((n.type === "IfStatement" || n.type === "ConditionalExpression") && /define/.test(srcOf(n.test)) && /amd/.test(srcOf(n.test))) {
      inlineDefine = true; consider(n.consequent);
    }
  });
  const viaDefine = [...out];
  if (viaDefine.length) return { globals: viaDefine, inlineDefine };
  // spine walk: IIFE bodies and control flow only, never method bodies (`this.x = ` inside a method is not a global)
  const spine = (n) => {
    if (!n) return;
    switch (n.type) {
      case "Program": case "BlockStatement": return n.body.forEach(spine);
      case "ExpressionStatement": return spine(n.expression);
      case "SequenceExpression": return n.expressions.forEach(spine);
      case "UnaryExpression": return spine(n.argument);
      case "LogicalExpression": case "BinaryExpression": spine(n.left); return spine(n.right);
      case "ConditionalExpression": case "IfStatement": spine(n.consequent); return spine(n.alternate);
      case "TryStatement": spine(n.block); return spine(n.handler && n.handler.body);
      case "AssignmentExpression": {
        const o = n.left.type === "MemberExpression" && n.left.object;
        if (o && (o.type === "ThisExpression" || (o.type === "Identifier" && HOSTS.has(o.name)))) {
          const p = propName(n.left);
          if (p && /^[A-Za-z_$][\w$]*$/.test(p)) out.add(p);
        }
        return spine(n.right);
      }
      case "CallExpression": {
        let c = n.callee;
        if (c.type === "MemberExpression") c = c.object;
        if (c.type === "FunctionExpression") spine(c.body);
        return;
      }
    }
  };
  spine(prog);
  // webpack `devtool: eval` hides the entry's `window.X = X` inside eval strings: text scan first.
  if (!out.size) for (const m of SRC.matchAll(/window\.([A-Za-z_$][\w$]*)\s*=\s*\1\b/g)) out.add(m[1]);
  if (!out.size) { // non-UMD webpack entries assign `window.X = ...` deep inside a module function: full walk, 3+ char names
    walk(prog, (n) => {
      if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" && n.left.object.type === "Identifier" && HOSTS.has(n.left.object.name)) {
        const p = propName(n.left); if (p && /^[A-Za-z_$][\w$]{2,}$/.test(p)) out.add(p);
      }
    });
  }
  return { globals: [...out], inlineDefine };
}

// Minified webpack: object literal of >= 5 function values keyed by numbers.
function moduleTable(prog) {
  let found = false;
  walk(prog, (n) => {
    if (found) return false;
    if (n.type === "ObjectExpression" && n.properties.length >= 5 &&
        n.properties.every((p) => p.type === "Property" && /^\d+$/.test(String(p.key.value ?? p.key.name)) && isFn(p.value))) found = true;
  });
  return found;
}

export function analyzeVendor(src) {
  SRC = src;
  const prog = parseScript(src);
  // A plain-script parse succeeded, so there is no JSX, import or export; no top-level const/let/class means the
  // transform would leave the file as it is, and callers can skip it.
  const identity = !prog.body.some((n) => (n.type === "VariableDeclaration" && n.kind !== "var") || n.type === "ClassDeclaration");
  const w = findWrapper(prog);
  const webpack = /__webpack_require__/.test(src) || (!/__webpack_require__/.test(src) && moduleTable(prog));
  if (w) {
    const a = analyzeWrapper(w);
    const fn = factoryFn(w);
    let exportNames = null;
    if (a.exportsParam && fn && fn.params[0]) {
      const e = fn.params[0].name;
      exportNames = new Set();
      walk(fn.body, (n) => {
        if (isFn(n)) return false; // `e` is a different binding inside nested functions
        if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" && isId(n.left.object, e)) { const p = propName(n.left); if (p) exportNames.add(p); }
        if (n.type === "CallExpression" && n.callee.type === "MemberExpression" && isId(n.callee.object, "Object") && propName(n.callee) === "defineProperty" && isId(n.arguments[0], e) && n.arguments[1].type === "Literal") exportNames.add(n.arguments[1].value);
      });
    }
    return { wrapper: "umd-param", globals: a.globals, externals: a.externals, webpack, exportsParam: a.exportsParam, exportCount: exportNames ? exportNames.size : null, identity };
  }
  const f = fallbackGlobals(prog);
  return { wrapper: f.inlineDefine ? "umd-inline" : "none", globals: f.globals, externals: [], webpack, exportsParam: false, exportCount: null, identity };
}

// ---------------------------------------------------------------- member usage of a global namespace

export function memberUsage(src, ns) {
  const prog = parseAuto(src);
  const members = new Set();
  const dynamic = [];
  const aliases = [];
  const isNs = (n) => isId(n, ns) || (n.type === "MemberExpression" && isId(n.object) && HOSTS.has(n.object.name) && propName(n) === ns);
  walk(prog, (n, parent) => {
    if (n.type === "JSXMemberExpression" && n.object.type === "JSXIdentifier" && n.object.name === ns) members.add(n.property.name);
    if (n.type === "MemberExpression" && isNs(n.object)) { const p = propName(n); if (p) members.add(p); else dynamic.push(n.start); }
    if (n.type === "VariableDeclarator" && n.init && isNs(n.init)) {
      if (n.id.type === "ObjectPattern") {
        for (const p of n.id.properties) {
          if (p.type === "RestElement") dynamic.push(p.start);
          else if (!p.computed && p.key.type === "Identifier") members.add(p.key.name);
          else dynamic.push(p.start);
        }
      } else aliases.push(n.id.name || "?");
    }
    // bare reference passed around (not `NS.x`, not destructured) is an escape
    if ((isId(n, ns) || (n.type === "MemberExpression" && isNs(n))) && parent && !(parent.type === "MemberExpression" && parent.object === n) && !(parent.type === "VariableDeclarator" && parent.init === n) &&
        !(parent.type === "MemberExpression" && parent.property === n && !parent.computed)) dynamic.push(n.start);
  });
  return { members: [...members], dynamic: dynamic.length, aliases: aliases.length };
}

// ---------------------------------------------------------------- B2 shaker

const INTRINSIC_PURE = new Set(["Object.create", "Object.freeze", "Object.keys", "Object.values", "Object.entries", "Symbol", "Symbol.for", "Array.isArray", "String", "Number", "Boolean", "Math.max", "Math.min"]);
const PURE_NEW = new Set(["RegExp", "Map", "Set", "WeakMap", "WeakSet", "Error"]);
const REACT_PURE = new Set(["forwardRef", "createContext", "memo", "lazy", "createElement", "isValidElement"]);

function dotted(n) {
  if (n.type === "Identifier") return n.name;
  if (n.type === "MemberExpression" && !n.computed) { const o = dotted(n.object); return o && o + "." + n.property.name; }
  return null;
}

// Returns {success:false, reason} when the file is not an exports-parameter UMD or has a hazard.
export function shake(src, used, mode) {
  SRC = src;
  const comments = [];
  const prog = acorn.parse(src, { ...parseOpts, sourceType: "script", onComment: (block, text, s, e) => comments.push({ text, end: e }) });
  const w = findWrapper(prog);
  if (!w) return { success: false, reason: "no UMD wrapper" };
  const fn = factoryFn(w);
  const wi = analyzeWrapper(w);
  if (!fn || !wi.exportsParam || !fn.params[0] || fn.body.type !== "BlockStatement") return { success: false, reason: "not an exports-parameter UMD" };
  const exp = fn.params[0].name;
  const reactNs = new Set(fn.params.slice(1).map((p) => p.name));
  const stmts = fn.body.body;
  const pureAnn = comments.filter((c) => /[#@]__PURE__/.test(c.text)).map((c) => c.end);
  const annotated = (n) => pureAnn.some((e) => e <= n.start && /^[\s(]*$/.test(src.slice(e, n.start)));

  // top-level interop namespaces (`var n = r(t)`) count as React
  for (const s of stmts) if (s.type === "VariableDeclaration") for (const d of s.declarations)
    if (d.init && d.init.type === "CallExpression" && d.init.arguments.length === 1 && d.init.arguments[0].type === "Identifier" && reactNs.has(d.init.arguments[0].name) && d.id.type === "Identifier") reactNs.add(d.id.name);

  const pure = (n) => {
    if (!n) return true;
    switch (n.type) {
      case "Literal": case "Identifier": case "FunctionExpression": case "ArrowFunctionExpression": case "ThisExpression": return true;
      case "TemplateLiteral": return n.expressions.every(pure);
      case "ClassExpression": return !n.body.body.some((m) => m.computed || m.type === "StaticBlock" || (m.static && m.type === "PropertyDefinition" && !pure(m.value))) && (!n.superClass || pure(n.superClass));
      case "ObjectExpression": return n.properties.every((p) => p.type === "SpreadElement" ? pure(p.argument) : (!p.computed || pure(p.key)) && pure(p.value));
      case "ArrayExpression": return n.elements.every((e) => !e || (e.type === "SpreadElement" ? pure(e.argument) : pure(e)));
      case "UnaryExpression": return n.operator !== "delete" && pure(n.argument);
      case "BinaryExpression": case "LogicalExpression": return pure(n.left) && pure(n.right);
      case "ConditionalExpression": return pure(n.test) && pure(n.consequent) && pure(n.alternate);
      case "SequenceExpression": return n.expressions.every(pure);
      case "MemberExpression": return pure(n.object) && (!n.computed || pure(n.property));
      case "CallExpression": case "NewExpression": {
        if (!n.arguments.every((a) => pure(a.type === "SpreadElement" ? a.argument : a))) return false;
        if (annotated(n)) return true;
        const d = dotted(n.callee);
        if (n.type === "NewExpression") return !!(d && PURE_NEW.has(d));
        if (d && INTRINSIC_PURE.has(d)) return true;
        if (n.callee.type === "MemberExpression" && !n.callee.computed && isId(n.callee.object) && reactNs.has(n.callee.object.name) && REACT_PURE.has(n.callee.property.name)) return true;
        return false;
      }
    }
    return false;
  };

  const units = [];
  const mk = (u) => { u.id = units.length; units.push(u); return u; };
  stmts.forEach((s, si) => {
    const base = { si, start: s.start, end: s.end };
    if (s.type === "ExpressionStatement" && s.directive) return mk({ ...base, kind: "directive", node: s });
    if (s.type === "VariableDeclaration") {
      s.declarations.forEach((d) => mk({ ...base, kind: "decl", names: [...patternNames(d.id, new Set())], node: d, decl: s, rootPure: pure(d.init) }));
    } else if (s.type === "FunctionDeclaration") mk({ ...base, kind: "decl", names: [s.id.name], node: s, rootPure: true });
    else if (s.type === "ClassDeclaration") mk({ ...base, kind: "decl", names: [s.id.name], node: s, rootPure: pure({ type: "ClassExpression", body: s.body, superClass: s.superClass }) });
    else if (s.type === "ExpressionStatement") {
      const elems = s.expression.type === "SequenceExpression" ? s.expression.expressions : [s.expression];
      elems.forEach((el, ei) => {
        const u = { ...base, kind: "effect", node: el, seq: s.expression.type === "SequenceExpression", ei };
        if (el.type === "AssignmentExpression" && el.operator === "=" && isId(el.left) && el.left.name !== exp) {
          u.kind = "attach"; u.target = el.left.name; u.rhsPure = pure(el.right);
        } else if (pure(el)) u.kind = "dead"; // side-effect-free expression statement (`Z.Fragment;`, `a||b`)
        else if (el.type === "AssignmentExpression" && el.operator === "=" && el.left.type === "MemberExpression") {
          const r = rootOf(el.left);
          if (isId(r, exp) && isId(el.left.object, exp) && propName(el.left)) { u.kind = "export"; u.name = propName(el.left); }
          else if (isId(r) && r.name !== exp) { u.kind = "attach"; u.target = r.name; u.rhsPure = pure(el.right); }
        } else if (el.type === "CallExpression" && dotted(el.callee) === "Object.defineProperty" && isId(el.arguments[0], exp) && el.arguments[1].type === "Literal") {
          u.kind = "export"; u.name = el.arguments[1].value;
        }
        mk(u);
      });
    } else mk({ ...base, kind: "effect", node: s });
  });
  const defs = new Map();
  units.forEach((u) => u.kind === "decl" && u.names.forEach((n) => (defs.get(n) || defs.set(n, []).get(n)).push(u)));
  units.forEach((u) => { if (u.kind === "attach" && !defs.has(u.target)) u.kind = "effect"; }); // a global, param or builtin
  const attachBy = new Map();
  units.forEach((u) => u.kind === "attach" && (attachBy.get(u.target) || attachBy.set(u.target, []).get(u.target)).push(u));
  units.forEach((u) => { u.refs = freeRefs(u.node); });

  const optimistic = mode === "optimistic";
  const keep = new Set();
  const stack = [];
  const add = (u) => { if (!keep.has(u)) { keep.add(u); stack.push(u); } };
  const exportNames = units.filter((u) => u.kind === "export").map((u) => u.name);
  const usedSet = new Set(used);
  let hazards = 0;
  for (const u of units) {
    if (u.kind === "directive") add(u);
    else if (u.kind === "export") { if (usedSet.has(u.name) || u.name === "__esModule") add(u); }
    else if (u.kind === "dead") continue;
    else if (u.kind === "effect") add(u);
    else if (u.kind === "attach") { if (!u.rhsPure && !optimistic) add(u); }
    else if (u.kind === "decl") { if (!u.rootPure && !optimistic) add(u); }
    if (u.kind !== "export" && u.kind !== "directive" && u.refs.has(exp)) hazards++;
  }
  if (hazards) return { success: false, reason: `${hazards} unit(s) read the exports object directly` };
  while (stack.length) {
    const u = stack.pop();
    for (const r of u.refs) (defs.get(r) || []).forEach(add);
    if (u.kind === "decl") u.names.forEach((n) => (attachBy.get(n) || []).forEach(add));
  }

  let body = "";
  const kept = units.filter((u) => keep.has(u));
  let i = 0;
  while (i < kept.length) {
    const u = kept[i];
    if (u.kind === "decl" && u.decl) {
      const group = [u];
      while (i + 1 < kept.length && kept[i + 1].kind === "decl" && kept[i + 1].decl === u.decl) group.push(kept[++i]);
      body += u.decl.kind + " " + group.map((g) => src.slice(g.node.start, g.node.end)).join(",") + ";";
    } else if (u.kind === "decl") body += src.slice(u.node.start, u.node.end) + "\n";
    else if (u.kind === "directive") body += src.slice(u.node.start, u.node.end) + ";";
    else if (u.seq) {
      const group = [u];
      while (i + 1 < kept.length && kept[i + 1].si === u.si) group.push(kept[++i]);
      body += group.map((g) => src.slice(g.node.start, g.node.end)).join(",") + ";";
    } else body += src.slice(u.node.start, u.node.end) + (u.node.type.endsWith("Statement") ? "" : ";");
    i++;
  }
  const code = src.slice(0, fn.body.start + 1) + body + src.slice(fn.body.end - 1);
  return { success: true, code, exportNames: [...new Set(exportNames)] };
}
