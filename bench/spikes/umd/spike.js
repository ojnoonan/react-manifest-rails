// Spike bundle: acorn + acorn-jsx plus the UMD header analyser (A), app usage extractor, and the reachability shaker (B2).
import * as acorn from "acorn";
import jsx from "acorn-jsx";

const JsxParser = acorn.Parser.extend(jsx());
const parseScript = (src) => acorn.parse(src, { ecmaVersion: "latest", sourceType: "script", allowHashBang: true, allowReturnOutsideFunction: true });
const parseJsx = (src) => JsxParser.parse(src, { ecmaVersion: "latest", sourceType: "script", allowReturnOutsideFunction: true });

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

// ---------------------------------------------------------------- A: header analysis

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
let SRC = "";
const srcOf = (n) => SRC.slice(n.start, Math.min(n.end, n.start + 4000));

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
  // the global branch is the factory call that mentions the root param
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
    let module = deps ? deps[a.i] : reqOrder[ri];
    ri++;
    externals.push({ module: module || null, global: a.global });
  }
  return { globals, externals, amdDeps: deps, requires: reqOrder, factoryParam: factP, rootParam: rootP, exportsParam: deps && deps[0] === "exports" };
}

function factoryFn(w) {
  const call = w.call;
  return call.arguments.find((a) => a.type === "FunctionExpression" || a.type === "ArrowFunctionExpression");
}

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
  if (viaDefine.length) return { globals: viaDefine, how: "inline-define-branch", inlineDefine };
  const host = new Set(["window", "globalThis", "self"]);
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
        if (o && (o.type === "ThisExpression" || (o.type === "Identifier" && host.has(o.name)))) {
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
  if (!out.size) { // non-UMD webpack entries assign `window.X = ...` deep inside a module function: full walk, PascalCase only
    walk(prog, (n) => {
      if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" && n.left.object.type === "Identifier" && host.has(n.left.object.name)) {
        const p = propName(n.left); if (p && /^[A-Za-z_$][\w$]{2,}$/.test(p)) out.add(p);
      }
    });
  }
  return { globals: [...out], how: "host-assignment", inlineDefine };
}

export function analyzeHeader(src, file) {
  SRC = src;
  const prog = parseScript(src);
  const w = findWrapper(prog);
  const man = { file, bytes: src.length };
  const pure = (src.match(/\/\*\s*[#@]__PURE__\s*\*\//g) || []).length;
  const moduleTable = () => { // minified webpack: object/array literal of >=5 function values keyed by numbers
    let found = null;
    walk(prog, (n) => {
      if (found) return false;
      if (n.type === "ObjectExpression" && n.properties.length >= 5 && n.properties.every((p) => p.type === "Property" && /^\d+$/.test(String(p.key.value ?? p.key.name)) && isFn(p.value))) found = n.properties.length;
    });
    return found;
  };
  const tableSize = /__webpack_require__/.test(src) ? 0 : moduleTable();
  const webpack = /__webpack_require__/.test(src) || !!tableSize;
  const browserify = /function\s+\w\(\w,\w,\w\)\{function\s+\w\(\w,\w\)\{if\(!\w\[\w\]\)/.test(src);
  const lic = /@license[^\n]*|@mui\/material[^\n]*|Lodash <|Turbolinks \d[\d.]*|interact\.js [\d.]+|Copyright \(c\)[^\n]{0,60}/.exec(src);
  man.evidence = { pure_annotations: pure, esModuleFlag: /__esModule/.test(src), webpackRequire: webpack, sourceMapComment: /sourceMappingURL/.test(src) };
  if (lic) man.license_hint = lic[0].slice(0, 80);
  if (w) {
    const a = analyzeWrapper(w);
    man.wrapper = "umd-param";
    man.globals = a.globals;
    man.externals = a.externals;
    man.amd_deps = a.amdDeps;
    const fn = factoryFn(w);
    // export surface when exports are passed as the first factory param
    if (a.exportsParam && fn && fn.params[0]) {
      const e = fn.params[0].name;
      const names = new Set();
      walk(fn.body, (n) => {
        if (isFn(n)) return false; // `e` is a different binding inside nested functions
        if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" && isId(n.left.object, e)) { const p = propName(n.left); if (p) names.add(p); }
        if (n.type === "CallExpression" && n.callee.type === "MemberExpression" && isId(n.callee.object, "Object") && propName(n.callee) === "defineProperty" && isId(n.arguments[0], e) && n.arguments[1].type === "Literal") names.add(n.arguments[1].value);
      });
      man.exports = { style: "exports-param", count: names.size, sample: [...names].slice(0, 5) };
    } else man.exports = { style: "return-value" };
    if (webpack) {
      let count = null;
      walk(fn.body, (n) => {
        if (n.type === "VariableDeclarator" && isId(n.id, "__webpack_modules__")) {
          const o = n.init;
          count = o.type === "ObjectExpression" ? o.properties.length : o.elements.length;
          return false;
        }
      });
      man.bundler = "webpack-module-table";
      man.module_count = count;
    } else if (browserify) man.bundler = "browserify";
    else man.bundler = "flat-scope"; // scope-hoisted rollup, closure compiler or hand-written: not separable from syntax
    man.factory_top_level_statements = fn ? (fn.body.body || []).length : null;
  } else {
    const f = fallbackGlobals(prog);
    man.wrapper = f.inlineDefine ? "umd-inline" : "none";
    man.globals = f.globals;
    man.externals = [];
    man.bundler = browserify ? "browserify" : (tableSize ? "webpack-module-table" : "flat-scope");
    if (tableSize) man.module_count = tableSize;
    man.global_detection = f.how;
  }
  return man;
}

// ---------------------------------------------------------------- app usage of a global namespace (MaterialUI)

export function usageOf(src, ns, isJsx = true) {
  const prog = (isJsx ? parseJsx : parseScript)(src);
  const members = new Set();
  const dynamic = [];
  const aliases = [];
  walk(prog, (n, parent) => {
    if (n.type === "MemberExpression") {
      const o = n.object;
      const hit = isId(o, ns) || (o.type === "MemberExpression" && isId(o.object, "window") && propName(o) === ns);
      if (hit) { const p = propName(n); if (p) members.add(p); else dynamic.push(n.start); }
    }
    if (n.type === "VariableDeclarator" && n.init && (isId(n.init, ns) || (n.init.type === "MemberExpression" && isId(n.init.object, "window") && propName(n.init) === ns))) {
      if (n.id.type === "ObjectPattern") {
        for (const p of n.id.properties) {
          if (p.type === "RestElement") dynamic.push(p.start);
          else if (!p.computed && p.key.type === "Identifier") members.add(p.key.name);
          else dynamic.push(p.start);
        }
      } else aliases.push(n.id.name || "?");
    }
    // bare reference passed around (not `NS.x`, not destructured) = escape
    if (isId(n, ns) && parent && !(parent.type === "MemberExpression" && parent.object === n) && !(parent.type === "VariableDeclarator" && parent.init === n)) dynamic.push(n.start);
  });
  return { members: [...members], dynamic, aliases };
}

// ---------------------------------------------------------------- B2: scope-aware top-level reachability shaker

const isFn = (n) => n.type === "FunctionDeclaration" || n.type === "FunctionExpression" || n.type === "ArrowFunctionExpression";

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

// free identifier references of `root`, relative to an empty outer scope
function freeRefs(root) {
  const out = new Set();
  const scopes = [];
  const bound = (n) => { for (let i = scopes.length - 1; i >= 0; i--) if (scopes[i].has(n)) return true; return false; };
  const hoistVars = (stmts, set) => stmts.forEach((s) => walk(s, (n) => {
    if (isFn(n) || n.type === "ClassDeclaration" || n.type === "ClassExpression") return false;
    if (n.type === "VariableDeclaration" && n.kind === "var") n.declarations.forEach((d) => patternNames(d.id, set));
  }));
  const lexical = (stmts, set) => stmts.forEach((s) => {
    if (s.type === "VariableDeclaration" && s.kind !== "var") s.declarations.forEach((d) => patternNames(d.id, set));
    else if ((s.type === "ClassDeclaration" || s.type === "FunctionDeclaration") && s.id) set.add(s.id.name);
  });
  const pat = (p) => { // refs inside a binding pattern (defaults, computed keys)
    if (!p) return;
    switch (p.type) {
      case "ObjectPattern": p.properties.forEach((q) => { if (q.type === "RestElement") pat(q.argument); else { if (q.computed) visit(q.key); pat(q.value); } }); break;
      case "ArrayPattern": p.elements.forEach(pat); break;
      case "AssignmentPattern": pat(p.left); visit(p.right); break;
      case "RestElement": pat(p.argument); break;
    }
  };
  const withScope = (set, f) => { scopes.push(set); f(); scopes.pop(); };
  function visit(n) {
    if (!n) return;
    switch (n.type) {
      case "Identifier": if (!bound(n.name)) out.add(n.name); return;
      case "FunctionDeclaration": case "FunctionExpression": case "ArrowFunctionExpression": {
        const set = new Set();
        if (n.type === "FunctionExpression" && n.id) set.add(n.id.name);
        n.params.forEach((p) => patternNames(p, set));
        if (n.body.type === "BlockStatement") { hoistVars(n.body.body, set); lexical(n.body.body, set); }
        withScope(set, () => { n.params.forEach(pat); visit(n.body); });
        return;
      }
      case "ClassDeclaration": case "ClassExpression": {
        const set = new Set(); if (n.type === "ClassExpression" && n.id) set.add(n.id.name);
        withScope(set, () => { visit(n.superClass); n.body.body.forEach(visit); });
        return;
      }
      case "MethodDefinition": case "PropertyDefinition": if (n.computed) visit(n.key); visit(n.value); return;
      case "StaticBlock": { const set = new Set(); hoistVars(n.body, set); lexical(n.body, set); withScope(set, () => n.body.forEach(visit)); return; }
      case "BlockStatement": { const set = new Set(); lexical(n.body, set); withScope(set, () => n.body.forEach(visit)); return; }
      case "ForStatement": { const set = new Set(); if (n.init && n.init.type === "VariableDeclaration" && n.init.kind !== "var") n.init.declarations.forEach((d) => patternNames(d.id, set)); withScope(set, () => { visit(n.init); visit(n.test); visit(n.update); visit(n.body); }); return; }
      case "ForInStatement": case "ForOfStatement": { const set = new Set(); if (n.left.type === "VariableDeclaration" && n.left.kind !== "var") n.left.declarations.forEach((d) => patternNames(d.id, set)); withScope(set, () => { visit(n.left); visit(n.right); visit(n.body); }); return; }
      case "CatchClause": { const set = new Set(); if (n.param) patternNames(n.param, set); withScope(set, () => { pat(n.param); visit(n.body); }); return; }
      case "SwitchStatement": { const set = new Set(); n.cases.forEach((c) => lexical(c.consequent, set)); visit(n.discriminant); withScope(set, () => n.cases.forEach((c) => { visit(c.test); c.consequent.forEach(visit); })); return; }
      case "VariableDeclaration": n.declarations.forEach((d) => { pat(d.id); visit(d.init); }); return;
      case "MemberExpression": visit(n.object); if (n.computed) visit(n.property); return;
      case "Property": if (n.computed) visit(n.key); visit(n.value); return;
      case "LabeledStatement": visit(n.body); return;
      case "BreakStatement": case "ContinueStatement": return;
      default:
        for (const k in n) {
          if (k === "type" || k === "start" || k === "end") continue;
          const v = n[k];
          if (Array.isArray(v)) v.forEach((c) => isNode(c) && visit(c)); else if (isNode(v)) visit(v);
        }
    }
  }
  visit(root);
  return out;
}

const INTRINSIC_PURE = new Set(["Object.create", "Object.freeze", "Object.keys", "Object.values", "Object.entries", "Symbol", "Symbol.for", "Array.isArray", "String", "Number", "Boolean", "Math.max", "Math.min"]);
const PURE_NEW = new Set(["RegExp", "Map", "Set", "WeakMap", "WeakSet", "Error"]);
const REACT_PURE = new Set(["forwardRef", "createContext", "memo", "lazy", "createElement", "isValidElement"]);

function dotted(n) {
  if (n.type === "Identifier") return n.name;
  if (n.type === "MemberExpression" && !n.computed) { const o = dotted(n.object); return o && o + "." + n.property.name; }
  return null;
}

export function shake(src, used, opts = {}) {
  const mode = opts.mode || "safe"; // safe | optimistic
  SRC = src;
  const comments = [];
  const prog = acorn.parse(src, { ecmaVersion: "latest", sourceType: "script", allowHashBang: true, onComment: (block, text, s, e) => comments.push({ text, end: e }) });
  const w = findWrapper(prog);
  if (!w) throw new Error("no UMD wrapper");
  const fn = factoryFn(w);
  const wi = analyzeWrapper(w);
  const exp = fn.params[0].name;
  const reactNs = new Set(fn.params.slice(1).map((p) => p.name));
  const stmts = fn.body.body;
  const pureAnn = comments.filter((c) => /[#@]__PURE__/.test(c.text)).map((c) => c.end);
  const annotated = (n) => pureAnn.some((e) => e <= n.start && /^[\s(]*$/.test(src.slice(e, n.start)));

  // 1. collect top-level binding names so interop namespaces (`var n = r(t)`) count as React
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
  const rootOf = (n) => { while (n.type === "MemberExpression") n = n.object; return n; };

  // 2. units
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
  const defs = new Map(); // name -> [unit]
  units.forEach((u) => u.kind === "decl" && u.names.forEach((n) => (defs.get(n) || defs.set(n, []).get(n)).push(u)));
  const attachBy = new Map();
  units.forEach((u) => u.kind === "attach" && (attachBy.get(u.target) || attachBy.set(u.target, []).get(u.target)).push(u));
  units.forEach((u) => { u.refs = freeRefs(u.node); });

  // 3. roots and propagation
  const keep = new Set();
  const stack = [];
  const add = (u) => { if (!keep.has(u)) { keep.add(u); stack.push(u); } };
  const exportNames = units.filter((u) => u.kind === "export").map((u) => u.name);
  const usedSet = new Set(used);
  const hazard = [];
  for (const u of units) {
    if (u.kind === "directive") add(u);
    else if (u.kind === "export") { if (usedSet.has(u.name) || u.name === "__esModule") add(u); }
    else if (u.kind === "dead") continue;
    else if (u.kind === "effect") add(u);
    else if (u.kind === "attach") { if (!u.rhsPure && mode === "safe") add(u); }
    else if (u.kind === "decl") { if (!u.rootPure && mode === "safe") add(u); }
    if (u.kind !== "export" && u.refs.has(exp) && u.kind !== "directive") hazard.push(u.id);
  }
  while (stack.length) {
    const u = stack.pop();
    for (const r of u.refs) {
      (defs.get(r) || []).forEach(add);
    }
    if (u.kind === "decl") u.names.forEach((n) => (attachBy.get(n) || []).forEach(add));
  }
  // an attach unit must also follow its own refs: handled by add -> stack

  // 4. emit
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
  const used_missing = used.filter((n) => !exportNames.includes(n));
  return {
    code,
    stats: {
      units: units.length, kept: kept.length, exports_total: new Set(exportNames).size,
      exports_kept: kept.filter((u) => u.kind === "export" && u.name !== "__esModule").length,
      pure_annotations: pureAnn.length, used_missing, exportsParamHazards: hazard.length,
      root_impure_decls: units.filter((u) => u.kind === "decl" && !u.rootPure).length, decls: units.filter((u) => u.kind === "decl").length,
      effects: units.filter((u) => u.kind === "effect").length, attaches: units.filter((u) => u.kind === "attach").length,
    },
    exportNames: [...new Set(exportNames)],
    effectSamples: units.filter((u) => u.kind === "effect").map((u) => src.slice(u.node.start, Math.min(u.node.end, u.node.start + 110))),
    attachRoots: units.filter((u) => u.kind === "attach" && !u.rhsPure).length,
  };
}

export function exportNamesOf(src) { return shake(src, []).exportNames; }

// ---------------------------------------------------------------- B1 helper: UMD factory -> ES module text for esbuild

export function toEsm(src) {
  SRC = src;
  const prog = parseScript(src);
  const w = findWrapper(prog);
  const fn = factoryFn(w);
  const wi = analyzeWrapper(w);
  const exp = fn.params[0].name;
  const ext = fn.params.slice(1).map((p, i) => ({ name: p.name, module: wi.amdDeps[i + 1] }));
  let head = ext.map((x, i) => `import __ext${i} from ${JSON.stringify(x.module)};`).join("\n") + "\n";
  head += "var " + ext.map((x, i) => `${x.name}=__ext${i}`).concat([`${exp}={}`]).join(",") + ";\n";
  const seen = new Set();
  const funcNames = new Set();
  let body = "";
  for (const s of fn.body.body) {
    if (s.type === "FunctionDeclaration") funcNames.add(s.id.name);
    if (s.type === "VariableDeclaration") s.declarations.forEach((d) => { if (d.init && (d.init.type === "FunctionExpression" || d.init.type === "ArrowFunctionExpression") && d.id.type === "Identifier") funcNames.add(d.id.name); });
    if (s.type === "ExpressionStatement" && !s.directive) {
      const elems = s.expression.type === "SequenceExpression" ? s.expression.expressions : [s.expression];
      for (const el of elems) {
        if (el.type === "AssignmentExpression" && el.operator === "=" && el.left.type === "MemberExpression" && isId(el.left.object, exp) && propName(el.left) && !seen.has(propName(el.left))) {
          const name = propName(el.left); seen.add(name);
          if (el.right.type === "Identifier") body += `export { ${el.right.name} as ${JSON.stringify(name)} };\n`;
          else body += `var __x${seen.size} = ${src.slice(el.right.start, el.right.end)};\nexport { __x${seen.size} as ${JSON.stringify(name)} };\n`;
        } else body += src.slice(el.start, el.end) + ";\n";
      }
    } else if (s.directive) continue;
    else body += src.slice(s.start, s.end) + "\n";
  }
  return { esm: head + body, exports: [...seen], funcNames: [...funcNames], reactNs: ext.map((x) => x.name) };
}

// Optimistic: inject /* @__PURE__ */ before every call that runs at module-init time inside top-level `var x = ...` initialisers.
// This is what a library author's rollup build would have emitted; minifiers strip it, we put it back unsafely.
export function annotateSrc(src) {
  SRC = src;
  const prog = parseScript(src);
  const w = findWrapper(prog);
  const fn = factoryFn(w);
  const at = new Set();
  const scan = (init) => walk(init, (n) => {
    if (isFn(n)) return false;
    if (n.type === "CallExpression" || n.type === "NewExpression") at.add(n.start);
  });
  for (const s of fn.body.body) if (s.type === "VariableDeclaration") s.declarations.forEach((d) => d.init && scan(d.init));
  const pos = [...at].sort((a, b) => b - a);
  let out = src;
  for (const p of pos) out = out.slice(0, p) + "/* @__PURE__ */ " + out.slice(p);
  return { src: out, count: pos.length };
}

// ---------------------------------------------------------------- C: structural fingerprints of functions

const GLOBALS = new Set(("Object Array Symbol Math JSON Error TypeError RangeError SyntaxError Promise Number String Boolean RegExp Date Map Set WeakMap WeakSet Reflect Proxy " +
  "undefined NaN Infinity isNaN isFinite parseInt parseFloat encodeURIComponent decodeURIComponent window document self globalThis navigator console setTimeout clearTimeout " +
  "setInterval clearInterval requestAnimationFrame cancelAnimationFrame Function arguments process Buffer XMLHttpRequest FormData URL Uint8Array ArrayBuffer").split(" "));

function ser(n, out) {
  if (!n) { out.push("_"); return; }
  switch (n.type) {
    case "Identifier": out.push(GLOBALS.has(n.name) ? n.name : "$"); return;
    case "Literal": out.push(typeof n.value === "string" ? JSON.stringify(n.value.length > 60 ? n.value.slice(0, 60) : n.value) : n.raw); return;
    case "MemberExpression": out.push("M("); ser(n.object, out); out.push(n.computed ? "[" : "."); if (n.computed) ser(n.property, out); else out.push(n.property.name); out.push(")"); return;
    case "Property": out.push("P("); if (n.computed) ser(n.key, out); else out.push(n.key.type === "Identifier" ? n.key.name : String(n.key.value)); out.push(":"); ser(n.value, out); out.push(")"); return;
  }
  out.push(n.type); if (n.operator) out.push(n.operator);
  out.push("(");
  for (const k in n) {
    if (k === "type" || k === "start" || k === "end" || k === "operator" || k === "raw" || k === "sourceType") continue;
    const v = n[k];
    if (Array.isArray(v)) { out.push("["); v.forEach((c) => isNode(c) ? ser(c, out) : out.push(String(c))); out.push("]"); }
    else if (isNode(v)) ser(v, out);
    else if (typeof v === "boolean" || typeof v === "string" || typeof v === "number") out.push(k + "=" + v);
  }
  out.push(")");
}
const hash53 = (s) => { let h1 = 0xdeadbeef, h2 = 0x41c6ce57; for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); h1 = Math.imul(h1 ^ c, 2654435761); h2 = Math.imul(h2 ^ c, 1597334677); } h1 = Math.imul(h1 ^ (h1 >>> 16), 2246822507) ^ Math.imul(h2 ^ (h2 >>> 13), 3266489909); h2 = Math.imul(h2 ^ (h2 >>> 16), 2246822507) ^ Math.imul(h1 ^ (h1 >>> 13), 3266489909); return (4294967296 * (2097151 & h2) + (h1 >>> 0)).toString(36); };

export function fingerprints(src, minSer = 150) {
  SRC = src;
  const prog = parseScript(src);
  const res = [];
  walk(prog, (n, parent) => {
    const named = n.type === "FunctionDeclaration" ||
      ((n.type === "FunctionExpression" || n.type === "ArrowFunctionExpression") && parent && (parent.type === "VariableDeclarator" || parent.type === "AssignmentExpression"));
    if (!named) return;
    const out = []; ser(n, out);
    const s = out.join("");
    if (s.length < minSer) return;
    const refs = freeRefs(n);
    const self = n.id ? n.id.name : null;
    const free = [...refs].filter((r) => !GLOBALS.has(r) && r !== self);
    res.push({ fp: hash53(s), start: n.start, end: n.end, free: free.length, ser: s.length });
  });
  return res;
}
