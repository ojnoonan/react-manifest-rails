// Source for lib/react_manifest/vendor/ast_extractor.js.
// Rebuild with: npm install && npx esbuild entry.js --bundle --format=iife --minify --outfile=../ast_extractor.js (see README.md in this directory).
import * as acorn from "acorn";
import jsx from "acorn-jsx";
import * as analysis from "./analysis.js";
import { minify } from "./minify.js";
import { transform as sucraseTransform } from "sucrase";
import { lowerNode, applyEdits } from "./jsx_lower.js";
import sucrasePackage from "sucrase/package.json";

const Parser = acorn.Parser.extend(jsx());

// Mirrors ReactManifest::SymbolExtractor::PASCAL_TOKEN_PATTERN / HOOK_TOKEN_PATTERN.
const PASCAL_OR_HOOK = /^(?:[A-Z][A-Za-z0-9_]*|use[A-Z][A-Za-z0-9_]*)$/;
// Mirrors ReactManifest::SymbolExtractor::LIB_CALL_PATTERN (lowercase function calls).
const LIB_CALL = /^[a-z][A-Za-z0-9_]{2,}$/;

// Mirrors ReactManifest::SymbolExtractor::JS_BUILTINS exactly.
const JS_BUILTINS = new Set([
  "require", "function", "return", "typeof", "instanceof", "delete", "void",
  "console", "document", "window", "location", "history", "navigator",
  "setTimeout", "setInterval", "clearTimeout", "clearInterval",
  "parseInt", "parseFloat", "isNaN", "isFinite", "encodeURI", "decodeURI",
  "fetch", "Promise", "Object", "Array", "String", "Number", "Boolean", "Math", "JSON",
  "Symbol", "Map", "Set", "WeakMap",
]);

function parse(content) {
  return Parser.parse(content, {
    ecmaVersion: "latest",
    sourceType: "module",
    locations: true,
  });
}

// Top-level const/let/var/function/class (or export variant) bindings whose
// name is PascalCase or use-prefixed. Mirrors DEFINITION_PATTERNS' intent.
function definitionsFromAst(ast) {
  const defs = [];
  const consider = (id) => {
    if (id && id.type === "Identifier" && PASCAL_OR_HOOK.test(id.name)) defs.push(id.name);
  };
  for (const node of ast.body) {
    let decl = node;
    if (node.type === "ExportNamedDeclaration" || node.type === "ExportDefaultDeclaration") {
      decl = node.declaration;
    }
    if (!decl) continue;
    if (decl.type === "VariableDeclaration") {
      for (const d of decl.declarations) consider(d.id);
    } else if (decl.type === "FunctionDeclaration") {
      consider(decl.id);
    } else if (decl.type === "ClassDeclaration") {
      consider(decl.id);
    }
  }
  return [...new Set(defs)];
}

// Top-level const/let/class binding names of any casing, including destructured
// ones. Only these throw "Identifier already declared" when two classic scripts
// share a global lexical scope; var/function redeclaration is legal, so skipped.
function lexicalBindingsFromAst(ast) {
  const names = [];
  const collect = (p) => {
    if (!p) return;
    switch (p.type) {
      case "Identifier": names.push(p.name); break;
      case "ObjectPattern": p.properties.forEach((prop) => collect(prop.type === "RestElement" ? prop.argument : prop.value)); break;
      case "ArrayPattern": p.elements.forEach(collect); break;
      case "AssignmentPattern": collect(p.left); break;
      case "RestElement": collect(p.argument); break;
      default: break;
    }
  };
  for (const node of ast.body) {
    const decl = node.type === "ExportNamedDeclaration" || node.type === "ExportDefaultDeclaration" ? node.declaration : node;
    if (!decl) continue;
    if (decl.type === "VariableDeclaration" && decl.kind !== "var") decl.declarations.forEach((d) => collect(d.id));
    else if (decl.type === "ClassDeclaration") collect(decl.id);
  }
  return [...new Set(names)];
}

// Real reference positions only: JSX element names, call/new callees, and
// generic identifier references (prop values, array elements, assignments,
// arguments) — explicitly excluding JSXText and StringLiteral content. This
// is what fixes the "Show" vs. "Show More" plain-text false positive.
function usagesFromAst(ast) {
  const used = new Set();
  const record = (name) => {
    if (JS_BUILTINS.has(name)) return;
    if (PASCAL_OR_HOOK.test(name)) used.add(name);
  };

  function walk(node, parent) {
    if (!node || typeof node.type !== "string") return;

    switch (node.type) {
      case "JSXIdentifier":
        record(node.name);
        break;
      case "CallExpression":
      case "NewExpression":
        if (node.callee && node.callee.type === "Identifier" && LIB_CALL.test(node.callee.name)) {
          if (!JS_BUILTINS.has(node.callee.name)) used.add(node.callee.name);
        }
        break;
      case "Identifier":
        // Skip non-computed member/property-key positions (obj.Foo, {Foo: 1})
        // where the identifier is a property name, not a symbol reference.
        if (parent && parent.type === "MemberExpression" && parent.property === node && !parent.computed) {
          break;
        }
        if (parent && parent.type === "Property" && parent.key === node && !parent.computed) {
          break;
        }
        record(node.name);
        break;
      default:
        break;
    }

    for (const key in node) {
      if (key === "loc" || key === "start" || key === "end" || key === "range") continue;
      const value = node[key];
      if (Array.isArray(value)) {
        for (const child of value) {
          if (child && typeof child.type === "string") walk(child, node);
        }
      } else if (value && typeof value.type === "string") {
        walk(value, node);
      }
    }
  }

  walk(ast, null);
  return [...used];
}

// window properties that ignore or coerce what `var` would assign: a top-level const/let/class of that name stays as
// written, which shadows them. Measured in Chromium: assign an object to every window property, then read it back.
const READONLY_GLOBALS = new Set(("caches closed cookieStore crossOriginIsolated crypto customElements frameElement history indexedDB " +
  "isSecureContext localStorage name navigator originAgentCluster sessionStorage speechSynthesis status").split(" "));
// Not configurable: declaring one is a SyntaxError that would take the whole chunk down.
const FIXED_GLOBALS = new Set(["document", "location", "top", "window"]);

// Edits (UTF-16 offsets) that turn top-level const/let/class into var and strip
// export keywords, so a file can be re-evaluated in global scope (hot swap).
// Imports and re-exports have no meaning in the ux globals model: reported as errors.
function lexicalRewritesFromAst(ast, content) {
  const edits = [];
  const del = (start, end) => edits.push({ start, end, replacement: "" });
  const rewriteDecl = (node) => {
    const names = lexicalBindingsFromAst({ body: [node] });
    const fixed = names.find((n) => FIXED_GLOBALS.has(n));
    if (fixed) {
      const err = new SyntaxError(`${fixed} is the browser's own and cannot be declared again; rename it`);
      err.loc = acorn.getLineInfo(content, node.start);
      throw err;
    }
    if (names.some((n) => READONLY_GLOBALS.has(n))) return;
    if (node.type === "VariableDeclaration" && node.kind !== "var") {
      edits.push({ start: node.start, end: node.start + node.kind.length, replacement: "var" });
    } else if (node.type === "ClassDeclaration") {
      edits.push({ start: node.start, end: node.start, replacement: `var ${node.id.name} = ` });
      edits.push({ start: node.end, end: node.end, replacement: ";" });
    }
  };
  for (const node of ast.body) {
    const importLike = node.type === "ImportDeclaration" || node.type === "ExportAllDeclaration" ||
      (node.type === "ExportNamedDeclaration" && node.source);
    if (importLike) {
      const err = new SyntaxError("import and export-from are not supported (ux files are globals, not modules)");
      err.loc = acorn.getLineInfo(content, node.start);
      throw err;
    }
    if (node.type === "ExportNamedDeclaration") {
      if (node.declaration) {
        del(node.start, node.declaration.start);
        rewriteDecl(node.declaration);
      } else {
        edits.push({ start: node.start, end: node.end, replacement: ";" }); // ends the previous statement, as the export did
      }
    } else if (node.type === "ExportDefaultDeclaration") {
      const d = node.declaration;
      if ((d.type === "FunctionDeclaration" || d.type === "ClassDeclaration") && d.id) {
        del(node.start, d.start);
        rewriteDecl(d);
      } else {
        edits.push({ start: node.start, end: d.start, replacement: "void " });
      }
    } else {
      rewriteDecl(node);
    }
  }
  return edits;
}

function errorInfo(e) {
  return {
    message: e.message || String(e),
    line: e.loc ? e.loc.line : null,
    column: e.loc ? e.loc.column : null,
  };
}

function guarded(fn) {
  try {
    const r = fn();
    return r.success === false ? r : { success: true, ...r };
  } catch (e) {
    return { success: false, error: errorInfo(e) };
  }
}

// Classic JSX runtime, React.createElement / React.Fragment: for a file the AST lowering does not model.
function sucraseLower(code, filePath) {
  try {
    return { code: sucraseTransform(code, {
      transforms: ["jsx"],
      jsxRuntime: "classic",
      jsxPragma: "React.createElement",
      jsxFragmentPragma: "React.Fragment",
      production: true,
      disableESTransforms: true,
      filePath,
    }).code };
  } catch (e) {
    const loc = e.loc || null;
    return { error: { message: e.message, line: loc ? loc.line : null, column: loc ? loc.column : null } };
  }
}

// Browser-ready classic script for an already parsed program: the top-level var edits applied on the JS string (its
// offsets are UTF-16 units already), then Sucrase only when the file holds JSX. Without JSX Sucrase is the identity
// (jsx is its only transform), so the second parse is skipped. {} when the file has no usable edit list (import-like),
// {error} when Sucrase refuses: the caller's Transform path then raises it with its position.
function lowered(prog, content, rewrites, filePath) {
  if (rewrites === undefined) return {};
  const nodes = prog.jsxNodes;
  if (nodes.length === 0) return { code: stripBom(applyLexical(content, rewrites)) };
  const edits = rewrites.map((e, i) => [e.start, e.end, e.replacement, i]);
  if (nodes.every((n) => lowerNode(n, content, edits))) {
    const code = applyEdits(content, edits);
    if (code !== null) return { code: stripBom(code) };
  }
  return sucraseLower(stripBom(applyLexical(content, rewrites)), filePath);
}

function applyLexical(src, edits) {
  for (let i = edits.length - 1; i >= 0; i--) src = src.slice(0, edits[i].start) + edits[i].replacement + src.slice(edits[i].end);
  return src;
}
const stripBom = (src) => (src.charCodeAt(0) === 0xFEFF ? src.slice(1) : src);

globalThis.__astExtractor = {
  sucraseVersion: sucrasePackage.version,
  // Analysis plus the transformed code of one app file from one acorn parse; "code" absent when it cannot be made.
  processSource: (content, filePath) => JSON.stringify(guarded(() => {
    const prog = analysis.parseAuto(content);
    let rewrites;
    try { rewrites = lexicalRewritesFromAst(prog, content); } catch (_) { /* Transform reports it */ }
    const { code } = lowered(prog, content, rewrites, filePath);
    return { ...analysis.analyzeProgram(prog), code };
  })),
  // The transform alone, for a file nobody analysed (a vendor file, an edit under hot swap).
  lowerSource: (content, filePath) => JSON.stringify(guarded(() => {
    const prog = analysis.parseAuto(content);
    const out = lowered(prog, content, lexicalRewritesFromAst(prog, content), filePath);
    return out.error ? { success: false, error: out.error } : { code: out.code };
  })),
  extractDefinitions(content) {
    try {
      return { success: true, definitions: definitionsFromAst(parse(content)) };
    } catch (e) {
      return { success: false, error: errorInfo(e) };
    }
  },
  extractLexicalBindings(content) {
    try {
      return { success: true, bindings: lexicalBindingsFromAst(parse(content)) };
    } catch (e) {
      return { success: false, error: errorInfo(e) };
    }
  },
  // Native pipeline (analysis.js): each takes source text and returns JSON-able {success, ...}.
  analyzeSource: (content) => guarded(() => analysis.analyzeProgram(analysis.parseAuto(content))),
  analyzeVendor: (content) => guarded(() => analysis.analyzeVendor(content)),
  memberUsage: (content, ns) => guarded(() => analysis.memberUsage(content, ns)),
  shake: (content, used, mode) => guarded(() => analysis.shake(content, used, mode)),
  minify: (content, opts) => guarded(() => minify(content, opts)),
  extractUsages(content) {
    try {
      const ast = parse(content);
      const defs = new Set(definitionsFromAst(ast));
      const used = usagesFromAst(ast).filter((name) => !defs.has(name));
      return { success: true, usages: used };
    } catch (e) {
      return { success: false, error: errorInfo(e) };
    }
  },
};
