# ADR 0001: Native asset pipeline (transform, analyze, serve)

Status: Accepted (2026-12-16), with amendments in section 11
Date: 2026-12-16
Deciders: maintainer (open questions in section 9)
Supersedes: nothing. Builds on phase 1 hot swap (`lib/react_manifest/hot_swap.rb`).

Outcome of section 3: the Sucrase backend was chosen and the esbuild and Babel backends, `config.transform`, `config.esbuild_path` and `config.babel_standalone_path` were removed before release. Sections 3 and 8 and the benchmark tables keep the evaluation as measured.

## 1. Context

Host apps run React 18 through react-rails 3.3.x and Sprockets 4. They have no Node. Components are top-level globals in `ux/**`. Three things sit between a saved file and the browser:

| Stage | Today | Owner |
|---|---|---|
| JSX transform | Babel 5 (`babel-transpiler` 0.7.0, `babel-source` 5.8.35) through ExecJS | react-rails |
| Concatenation and digesting | Sprockets `//= require` manifests that the gem generates | Sprockets |
| Mounting | `react_ujs.js` reads `data-react-class`, `data-react-props`, `data-hydrate`, `data-react-cache-id` | react-rails |

The gem already owns symbol extraction (`SymbolExtractor`, `AstExtractor` with Acorn plus acorn-jsx inside mini_racer), the component index (`ComponentIndex`), manifest generation (`Generator`) and, in development, per-file hot swap (`HotSwap`). Hot swap compiles one file with `find_asset(pipeline: :self)`, which still runs Babel 5 through whatever ExecJS runtime the host has.

Two costs motivate this ADR.

- Transform speed depends on the ExecJS runtime. `warn_slow_execjs_runtime` in `lib/react_manifest.rb` already exists because JavaScriptCore spawns a process per compile.
- A page ships every file its controller bundle requires, whether or not that page renders it.

Constraints:

- No runtime gem dependency beyond `mini_racer` (already in the gemspec, `>= 0.2`).
- No Node requirement. Node and esbuild may be used when present.
- Host views, `react_component` calls and the `data-react-*` attributes stay as they are.
- Ruby `>= 3.0` (gemspec), so no `Data.define`. Value objects below are `Struct.new(..., keyword_init: true)`.

## 2. Decision summary

1. Add a `ReactManifest::Pipeline` that owns transform, dependency analysis and serving. It is opt-in per environment with `config.pipeline = :native`. `:sprockets` stays the default and keeps working.
2. One transform interface with interchangeable backends. The no-Node primary backend is mini_racer plus a vendored Sucrase. A standalone esbuild binary is an optional second backend, mainly for minification.
3. A post-parse rewrite turns top-level `const`, `let` and `class` into `var` bindings. This is the same shape Babel 5 emits today and it is what makes `(0,eval)` hot swap safe.
4. Vendor libraries (React, ReactDOM, `react_ujs`) are self-contained UMD files declared in one config table.
5. A file-level symbol graph, rooted at each page's `react_component` names, decides which files go in which bundle.
6. A Rack middleware serves content-hashed bundles in development. A rake task writes the same bundles and a manifest to `public/` for production.
7. The prototype (section 8) includes a control arm, "Sprockets with a faster transformer only", so the decision isolates transform speed from pipeline replacement.

## 3. Transform backends

### 3.1 Interface

```ruby
module ReactManifest
  module Transform
    Result = Struct.new(:code, :map, keyword_init: true)   # code: String (UTF-8), map: String (source map v3 JSON) or nil

    # Every backend implements this and nothing else.
    #   source  : file contents
    #   path:   : absolute path (error messages, //# sourceURL, source map "sources")
    #   jsx:    : lower JSX to React.createElement (classic runtime, pragma React.createElement)
    #   minify: : minify identifiers, whitespace and syntax; false in development
    # Raises Transform::Error with line and column on a syntax error. Never returns partial code.
    def transform(source, path:, jsx: true, minify: false) -> Result

    def id        # "sucrase@3.x", "esbuild@0.28.1" (version string goes in cache keys)
    def minify?   # can this backend minify
  end
end
```

`Transform.backend` is resolved once at boot and memoized. `Transform.transform(...)` is the only entry point callers use. It runs the shared post-pass (section 3.4) on the source before the backend sees it, so backend differences cannot reach hot swap.

### 3.2 Backends and selection

| Backend | Needs | JSX | TypeScript | Minify | Source map |
|---|---|---|---|---|---|
| `:sucrase` (primary) | mini_racer only | yes | yes (strip only) | no | yes |
| `:esbuild` | an `esbuild` executable | yes | yes (strip only) | yes | yes |
| `:babel` (opt-in) | mini_racer plus a user-supplied `@babel/standalone` file | yes | via preset | no | yes |
| `:node_babel` (not in prototype) | `node` plus the host's `@babel/core` | yes | yes | no | yes |

Selection order when `config.transform = :auto` (default):

1. `:sucrase`. It is in-process, needs no spawn and no host tooling, so it is the always-available floor.
2. `:esbuild` is chosen instead only for minification (section 3.5), or when `config.transform = :esbuild` is set explicitly.

An explicit setting always wins and fails boot loudly if its requirements are missing. The auto order is provisional. The prototype may show a spawned esbuild beating in-process Sucrase on a cold compile of hundreds of files. If it does, `:auto` flips to prefer esbuild when found and keeps Sucrase as the fallback. The interface does not change either way.

esbuild lookup order: `config.esbuild_path`, then `node_modules/.bin/esbuild` under `Rails.root`, then `PATH`. This covers section "Node plus esbuild" too, because the npm `esbuild` package is the same Go binary. Node itself is not needed. `lib/react_manifest/vendor/build/node_modules/@esbuild/darwin-arm64/bin/esbuild` (0.28.1, 10,573,778 bytes) exists today, but it is a maintainer build tool. The gem does not ship it and does not look for it.

### 3.3 Sucrase against @babel/standalone

All figures marked "published figure, to be measured in prototype" come from the projects' own documentation or common reports. None were measured for this ADR.

| | Sucrase | @babel/standalone |
|---|---|---|
| Bundle size inside mini_racer | hundreds of KB (published figure, to be measured in prototype) | about 2 to 3 MB minified (published figure, to be measured in prototype) |
| Speed | project claims an order of magnitude faster than Babel (published figure, to be measured in prototype) | baseline for the Babel family |
| Context boot cost | small | large parse and compile at first use (to be measured in prototype) |
| JSX | yes, classic runtime available | yes |
| TypeScript, Flow | TypeScript strip, Flow strip | via presets |
| Syntax lowering for old browsers | mostly none, which fits the modern-browser target | full, via presets |
| Proposals and decorators | not supported | via plugins |
| Source maps | yes | yes |
| Plugin ecosystem | none | large |

Decision: ship Sucrase. The target is modern browsers, so lowering is not needed, and Sucrase's cost profile fits a vendored file in an in-process V8. Babel stays a user-supplied escape hatch (`config.babel_standalone_path`) for hosts that depend on syntax Sucrase cannot parse. The gem never ships it.

Where Sucrase stops:

- It does not parse stage-N proposals or legacy decorators.
- It does not type-check, and TypeScript features that need type information (for example `const enum` inlining across files) do not work.
- It does not minify.
- It is built into one self-contained script at build time, the same way `vendor/ast_extractor.js` is built from `vendor/build/`. Building needs npm on the maintainer machine, not on a host machine. That build is a prototype task (section 8).

### 3.4 Top-level lexical bindings and hot swap

The problem. Hot swap re-runs a changed file with `(0, eval)(source)`. A top-level `const Foo = ...` or `class Foo {}` evaluated twice in global scope throws `Identifier 'Foo' has already been declared`. Today Babel 5 hides this because it lowers `const`, `let` and `class` to `var` and function. Sucrase and esbuild keep them as written. `HotSwap.publish_modified` already works around it for `.js` files, which do not go through Babel, by forcing a full reload when `extract_lexical_bindings` finds anything.

Decision: a shared pre-pass, `Transform::LexicalToVar`, rewrites only the declarations that are direct children of the program body, before the backend runs.

| Source | Rewritten to |
|---|---|
| `const A = 1` and `let A = 1` | `var A = 1` |
| `const {a, b} = x` and `let [a, b] = x` | `var {a, b} = x` |
| `class Foo extends Bar {}` | `var Foo = class Foo extends Bar {}` |
| `export default function Foo() {}` and `export const X = 1` | `export` keyword removed |
| declarations inside functions, blocks, loops | untouched |

Implementation: the existing `AstExtractor` gains one entry point, `lexical_rewrites(content)`, that returns `[{start:, end:, replacement:}]` edits from the Acorn AST it already builds. Ruby applies the edits back to front, so the same parse serves symbol extraction and the rewrite. Without mini_racer (it is a hard dependency, so this is a degenerate case) the regex fallback `regex_extract_lexical_bindings` only sees column-0 declarations. The pass then rewrites those and logs that it was partial.

Why a rewrite and not a wrapper. An IIFE wrapper that assigns exported names to `window` breaks top-level non-component globals and any file that relies on function hoisting across files. The rewrite keeps each file's script semantics.

What it costs, stated honestly:

- Lost temporal dead zone: use-before-define no longer throws.
- Lost const protection: reassigning a top-level `const` no longer throws.
- Two files that both declare `let Foo` stop throwing at load. Redeclaration is silently allowed, exactly as today under Babel 5. The generator's cross-bundle check (`extract_lexical_bindings`) stays as a lint so the duplicate is reported.
- `var Foo = class Foo {}` keeps `Foo.name`, but the class is no longer hoisted as a declaration. Code that uses a class before its file loads breaks either way.
- Top-level `import` is not supported. The ux model has no module system. `import` raises `Transform::Error` naming the vendor table (section 4). This matches Babel 5 in this setup, where CommonJS `require` does not exist in the browser.
- As a side benefit, every component becomes a `window` property. `react_ujs`'s `getConstructor` tries `window[name]` first and only then `eval(name)`. Top-level `const` and `class` never reach `window`, so the rewrite removes the `eval` fallback from the normal path.

With the rewrite, `(0, eval)(source)` is idempotent for every file the transform accepts. The `.js` special case in `publish_modified` goes away in native mode.

### 3.5 Minify

| Backend | Minifies | Notes |
|---|---|---|
| `:esbuild` | yes | the only backend in the prototype that minifies |
| `:sucrase` | no | transform only |
| `:babel` | no | would need a separate minifier |

Fallback chain for `minify: true`:

1. If an esbuild executable is available, run the file through `:sucrase` (or the configured backend) and minify with esbuild in the same run. For the `:esbuild` backend this is one invocation.
2. Otherwise emit unminified code and write a `.gz` next to every bundle during precompile. Minification is lossy on size only. Behaviour is identical.
3. Open question 5 asks whether to also vendor a terser UMD for a no-esbuild minifier. It would cost a second vendored file and one more thing to update.

Production without esbuild therefore ships larger JavaScript than a host that uses Uglifier or Terser through Sprockets today. The ADR does not hide that. A host that needs minified output without Node must either install the esbuild binary, or accept open question 5.

### 3.6 Output contract and golden tests

The contract is behavioural, because Sucrase and esbuild format code differently and byte equality is not achievable.

For each fixture under `test/fixtures/transform/`, every available backend must produce output where:

1. It parses as a classic script (no `import` or `export`).
2. It has no top-level `const`, `let` or `class` (checked by `extract_lexical_bindings`).
3. Evaluating it in one mini_racer context with the vendored React, then `ReactDOMServer.renderToStaticMarkup(React.createElement(window.<Component>, props))`, returns the same HTML for all backends.
4. The set of top-level global names it defines is equal across backends.
5. `Result.map`, when present, parses as JSON with `version == 3`.

Cache keys include `backend.id` plus the options (`jsx`, `minify`), so switching backend never reads another backend's cache. Installing or removing Node, or flipping `config.transform`, cannot change the behaviour of a page. At most it changes bytes and speed.

## 4. Vendor libraries

Vendor code is not transformed, not tree shaken and not concatenated into app files. Each library is one self-contained UMD or IIFE file, declared in a table. There is no npm tree.

```ruby
# config/initializers/react_manifest.rb
ReactManifest.configure do |c|
  c.pipeline = :native
  c.vendor.add "react",     version: "18.3.1",
               development: "vendor/javascript/react.development.js",
               production:  "vendor/javascript/react.production.min.js",
               globals: %w[React ReactDOM],
               sha256: "<hex>"
  c.vendor.add "react_ujs", version: "3.3.0",
               file: "vendor/javascript/react_ujs.js",
               requires: %w[react],
               globals: %w[ReactRailsUJS]
end
```

Data shape:

```ruby
Vendor::Entry = Struct.new(:name, :version, :development, :production, :globals, :requires, :sha256,
                           keyword_init: true)
```

Rules:

- `globals` is the contract with the symbol graph. A reachable file whose usages include any global of an entry pulls that whole entry in. `requires` orders entries.
- Vendor entries sort before all app files in every bundle set and are emitted as their own `vendor` bundle (content-hashed like any other), loaded once per page.
- `sha256` is checked at boot and at precompile. A mismatch fails with the file path and both hashes. This is the version lock. There is no lockfile and no resolver. Upgrading means replacing the file, its `version` and its `sha256` in one commit.
- Development and production variants differ only when both are given. Otherwise `file:` is used for both.

Sources for the files, none downloaded by this ADR:

- react-rails 3.3.0 already ships `lib/assets/react-source/development/react.js` (1,247,720 bytes) and `lib/assets/react-source/production/react.js` (147,054 bytes), plus `lib/assets/javascripts/react_ujs.js` (7,648 bytes). The prototype must confirm that `react.js` exposes `React` and `ReactDOM` as globals and which React 18 minor it contains. If so, a host on react-rails needs no new file for React.
- Hosts that want a different version copy a UMD build into `vendor/javascript/` themselves.

Where this stops:

- Vendor files cannot be shaken internally. Importing one function from a UMD build ships the whole library.
- A UMD library that does not expose a global (it only uses `module.exports`) is not supported. The host must supply a wrapped build.
- `react_ujs` is a webpack UMD with React and ReactDOM as externals. Load order (`react` before `react_ujs`) matters, and `requires` is how it is expressed.

## 5. Dependency analysis

### 5.1 Graph

Import maps are not used because the ux tree has no module system. The only linkage is global names, which the gem already extracts.

```ruby
SourceFile = Struct.new(:path, :digest, :definitions, :usages, :lexical, :pinned, keyword_init: true)
# definitions : PascalCase and use* names the file defines at top level (SymbolExtractor.extract_definitions)
# usages      : external symbols it references (SymbolExtractor.extract_usages)
# pinned      : true when the file cannot be dropped by reachability (see 5.3)

Graph = Struct.new(:files, :defined_in, :edges, keyword_init: true)
# files      : { path => SourceFile }
# defined_in : { "PrimaryButton" => path }          (first writer wins, as ComponentIndex does today)
# edges      : { path => [path] }                   (A -> B when A.usages & B.definitions is non-empty)
```

`ComponentIndex` already maps symbol to bundle and bundle to bundle. The new graph is file to file, built from the same `extract` results and the same `EXTRACT_CACHE` (keyed by content digest), so a one-file edit re-parses one file. Isolated dirs (`isolated_app_dirs`) and `exclude_paths` keep their current meaning.

### 5.2 Roots

A root is a component name that a page renders.

| Source | How | Authority |
|---|---|---|
| Static scan | regex over `app/views/**/*.{erb,haml,slim}` and `app/helpers/**` for `react_component\(?\s*["':]?([A-Z]\w*)` | authoritative for precompile |
| Dev runtime record | `ViewHelpers#react_component` appends `{controller_path, action, name}` to `tmp/react_manifest/roots.jsonl` when `Rails.env.development?` | advisory only |
| Explicit | `c.roots["users/index"] = %w[UsersIndex Toast]` and `c.keep = %w[ThemeSwitcher]` | wins over both |

`bundle_granularity` is `:controller` (default) or `:action`. The default unions the roots of every action in a controller, which keeps the bundle count where it is today (one `ux_<controller>` plus shared).

`rake react_manifest:roots:check` prints names seen at runtime but missing from the static scan. That is the feedback loop for the false negatives below.

### 5.3 Reachability and bundle assignment

1. For each controller, walk `edges` from its roots, collecting reachable files.
2. Add every `pinned` file that lives in a directory the controller owns.
3. Files are grouped by the set of pages that reach them and cut into content-addressed chunks (ADR 0003 replaces `config.shared_threshold`). Each file is emitted into exactly one chunk.
4. Order files inside a bundle topologically by `edges`. Cycles are broken by path order and reported by `react_manifest:analyze`. Load-time references (`class X extends Y` at top level, `const Z = wrap(Y)`) need this order. Component use inside function bodies does not.

A file is `pinned` when it defines no PascalCase or `use*` symbol, or (with the AST engine) when it has a top-level expression statement other than a declaration. Such a file may register globals or have side effects, so reachability cannot judge it. Pinned files are never dropped. Without the AST engine the regex path pins only files with no definitions.

A top-level initializer that runs code (`var boot = init()`) pins a file only when it defines no PascalCase or `use*` name; a file with both stays unpinned.

### 5.4 Component-level tree shaking: what it is and where it stops

What it removes: whole files, and therefore whole components, that no root can reach.

What it does not remove:

- Unused functions or components inside a file that is reachable. Granularity is the file.
- Anything inside vendor UMD files (section 4).

Where it is wrong:

| Failure | Cause | Result | Mitigation |
|---|---|---|---|
| False negative (file dropped, page breaks) | `window[name]`, string-built names, `getConstructor` lookups, `react_component(var)`, names read from JSON | `Cannot find component` at runtime | `c.keep`, `c.roots`, and `roots:check` |
| False negative | usage hidden behind a local alias of the same name, or a symbol only inside a template string or comment the AST ignores | silent drop | none beyond tests |
| False positive (file kept, size only) | regex path counts a PascalCase word in JSX text or a string as a usage (the "Show" against "Show More" problem in `isolated_app_dirs`) | larger bundle | AST engine removes most; `isolated_app_dirs` |
| False positive | name collision across files: `defined_in` is first-writer-wins | wrong file kept, right file dropped | duplicate definitions are reported and fail precompile in native mode |
| Lowercase globals | `LIB_CALL_PATTERN` and AST usages see function calls only, not plain references | missed edge | vendor `globals` are matched on identifier references with the AST; regex path matches calls only |

Because a false negative breaks a page and a false positive only wastes bytes, every ambiguity resolves to "keep". The prototype must report, per fixture app, the files kept only because of that rule.

## 6. Serving

### 6.1 Data shapes and layout

```ruby
Bundle = Struct.new(:name, :files, :vendor, :digest, keyword_init: true)
# name   : "ux_shared", "ux_users", "vendor"
# files  : ordered [SourceFile]
# digest : first 16 hex of SHA-256 over [backend.id, minify, per-file "path\0digest" in order]
```

```
lib/react_manifest/pipeline.rb               # facade: bundles_for(controller_path), compile_file(path)
lib/react_manifest/pipeline/transform.rb     # interface, backend selection, Result, Error
lib/react_manifest/pipeline/lexical_to_var.rb
lib/react_manifest/pipeline/backends/{sucrase,esbuild,babel}.rb
lib/react_manifest/pipeline/graph.rb         # SourceFile, Graph, roots, assignment
lib/react_manifest/pipeline/store.rb         # on-disk cache
lib/react_manifest/pipeline/server.rb        # Rack middleware
lib/react_manifest/vendor/sucrase.js         # built artifact, like ast_extractor.js
tmp/cache/react_manifest/transform/<d2>/<sha256>.js(.map)   # per-file cache (key: file digest, backend id, options)
tmp/cache/react_manifest/bundle/<name>-<digest>.js          # bundle cache
public/rm-assets/<name>-<digest>.js(.gz) and manifest.json   # production output
```

### 6.2 Request flow (development)

1. `react_bundle_tag` calls `Pipeline.bundles_for(controller_path)`, which returns `[Bundle]` and the URL list `/rm-assets/vendor-<d>.js`, `/rm-assets/ux_shared-<d>.js`, `/rm-assets/ux_users-<d>.js`.
2. The browser requests a URL. `Pipeline::Server` sits before the app (inserted first, like `HotSwap::Middleware`) and matches the prefix.
3. The server looks up the bundle by name and compares digests. A hit in `bundle/` is served. A miss builds it: for each file, `Store.fetch(file_digest, backend.id, opts) { Transform.transform(...) }`, then concatenates with `\n;\n` separators and a `//# sourceURL` per file, writes the bundle, and serves it.
4. A request whose digest is stale but whose cache file exists is served as is (the URL is immutable). In development a request for an unknown digest is answered with the current bundle. In production an unknown digest is a 404.
5. Production responses carry `Cache-Control: public, max-age=31536000, immutable`. Development carries `no-store` for the HTML-referenced URLs only.

The per-file transform cache is keyed by content, so the watcher never invalidates anything. It only needs to tell `Graph` which files changed so `ComponentIndex` and the roots are recomputed. Nothing in the existing `Watcher` regeneration loop needs to change in phase A, because it keeps writing Sprockets manifests (see section 7).

### 6.3 Production

`rake react_manifest:precompile` runs the same code as the development server, writes every `Bundle` to `public/rm-assets/`, plus `.gz` files, plus:

```json
{
  "version": 1,
  "gem": "0.4.0",
  "backend": "sucrase@x.y.z",
  "minify": false,
  "vendor": { "react": "sha256-..." },
  "bundles": {
    "ux_users": { "file": "ux_users-1a2b3c4d5e6f7a8b.js", "integrity": "sha256-...", "files": ["ux/app/users/index.jsx"] }
  },
  "pages": { "users": ["vendor", "ux_shared", "ux_users"] }
}
```

As built, production does not read `manifest.json`: `Pipeline.bundles_for` computes the tags from the source tree (read once per process) and `Server` serves a precompiled file when one exists for the URL, else builds it from the graph, so the sources must ship with the app and the manifest is a record of what was written. The task is hooked after `assets:precompile` only when `pipeline == :native`, so CSS and other assets still go through Sprockets. A web server or CDN can serve `rm-assets` directly. The middleware is a fallback for hosts that do not.

### 6.4 How hot swap sits on top

Phase 1 hot swap keeps its transport (`HotSwap.push`, long poll, `hot_swap_client.js`). The one change is in `HotSwap.publish_modified`:

```ruby
# before: asset = Rails.application.assets.find_asset("#{logical}.js", pipeline: :self); source: asset.source
# after, when pipeline == :native:
result = Pipeline.compile_file(file)     # Store.fetch(...) { Transform.transform(...) }, the same entry the bundle build uses
push(kind: "js", path: rel, source: result.code, digest: result.digest)
```

The event payload is exactly the per-file transform output. A cache hit means the bundle build and the hot swap event cost one transform between them. The lexical rewrite (3.4) makes `(0, eval)(source)` idempotent, so the `.js` reload special case is removed in native mode. After a manual refresh the page loads the new bundle URL, so a swapped page and a fresh page never disagree.

Phase 1 limits carry over unchanged: a swap replaces the global, not references already captured elsewhere (a `memo` wrapper, a component stored in another top-level object), and a new function identity remounts the subtree, so local state is lost. Real Fast Refresh would need a vendored `react-refresh` runtime and is out of scope (open question 7).

## 7. Migration and rollback

### 7.1 Compatibility

The host's views do not change. `react_component` is still react-rails' helper, which the gem already wraps (`ViewHelpers#react_component` calls `super`). It keeps emitting `data-react-class`, `data-react-props`, `data-hydrate` and `data-react-cache-id`. What changes is only how script tags are produced:

| Piece | `:sprockets` | `:native` |
|---|---|---|
| `react_bundle_tag` | `javascript_include_tag "ux_*.js"` | tags from `Pipeline.bundles_for` |
| per-call bundle emission in `react_component` | `resolve_bundles_for_component_direct` | `Pipeline.bundles_for_component(name)`: its reachable closure minus already emitted bundles |
| Mount runtime | react-rails `react_ujs` via `application.js` | the same `react_ujs.js`, vendored (section 4) |
| Hot swap client | `/__react_manifest/client.js` | same |

Decision: reuse `react_ujs.js` as the mount runtime and write no new one in phase A. It is 7,648 bytes, it already implements the attributes above, Turbolinks and pjax events, `data-turbolinks-permanent` caching, and root bookkeeping that `hot_swap_client.js` depends on (`ReactRailsUJS.roots`, `components`, `findOrCreateRoot`). A rewrite buys nothing until a concrete need appears (for example removing `eval(className)` for a strict CSP, which section 3.4 already mostly removes). If a native runtime is ever written, the contract is: same four data attributes, same `ReactRailsUJS` global, same `roots` and `components` shapes.

Limits:

- Server-side prerendering (`prerender: true`) uses `React::ServerRendering` with Sprockets-served `react-server.js` and `components.js`. It is not covered. A host that prerenders must keep Sprockets for that server bundle and cannot rely on tree-shaken client bundles for SSR. Phase A states this and does not try to fix it.
- A host `application.js` that requires `react_ujs` or vendor files directly will double-load them. `react_manifest:setup` already patches `application.js`. A native mode variant of that patch is a prototype task.

### 7.2 Feature flag

`config.pipeline = :sprockets | :native`, default `:sprockets`. The environment variable `REACT_MANIFEST_PIPELINE` overrides it, so a deploy can flip it without a code change. Set per environment in `config/environments/*.rb`; staging can run `:native` while production stays `:sprockets`.

Both pipelines can exist side by side because their outputs are disjoint:

| | `:sprockets` | `:native` |
|---|---|---|
| Output dir | `public/assets` and `ux_manifests/` | `public/rm-assets` |
| URL prefix | `/assets` | `/rm-assets` |
| Manifests generated | yes | yes, until the native pipeline is the default (so rollback needs no regeneration) |
| Transform | Babel 5 via ExecJS | `Transform.backend` |

The single branch point is `ReactManifest.pipeline` (returns `Sprockets` or `Native` strategy). `ViewHelpers`, `HotSwap.publish_modified` and the rake hook call it. No other file knows about the flag.

### 7.3 Rollback

1. Set `REACT_MANIFEST_PIPELINE=sprockets` (or the config line) and restart. Views then emit the Sprockets tags again.
2. `public/assets` is untouched by native mode, so no precompile is needed if the previous release's assets are still deployed. If the release dir was replaced, run `assets:precompile`.
3. `public/rm-assets` can stay on disk. Nothing references it.

Rollback has no data migration and no template edits.

## 8. Prototype plan

Scope: a branch on `test/dummy` (react-rails 3.3.0, Sprockets 4.2.2, mini_racer 0.22.2 per `test/dummy/Gemfile.lock`) plus the existing `bench/` harness (`bench/generate_tree.rb`, 500 files, 21 bundles). No gem changes land until the criteria are met.

Build, in order:

1. `Transform` interface and the `:sucrase` backend. Build `vendor/sucrase.js` from `vendor/build/` the same way `ast_extractor.js` is built (maintainer machine, npm available). Record the artifact's size.
2. `LexicalToVar` and the golden tests of 3.6, for `:sucrase` and `:esbuild` (use the esbuild binary already in `vendor/build/node_modules` for the prototype only).
3. `Graph` and roots, run against the dummy app and the 500-file bench tree. Report files dropped per page against the current bundle contents, and every false-negative candidate.
4. `Server` and `Store`, `precompile` task, `manifest.json`.
5. `HotSwap.publish_modified` on `Pipeline.compile_file`.
6. A control arm: the existing Sprockets pipeline with Babel 5 replaced by the Sucrase transformer through a Sprockets processor. This separates "faster transform" from "replace Sprockets".

Measure, per runtime for the baseline (mini_racer, JavaScriptCore, Node ExecJS) and per backend for the candidates (mini_racer plus Sucrase, esbuild binary):

| Metric | Definition |
|---|---|
| Cold compile | empty caches, all 21 bundles built, wall time |
| Warm single-file edit | save of one controller file to hot swap event available, and the same for one shared file |
| Page refresh after edit | HTML plus all script URLs fetched after the edit, wall time (the `page_edit_total` row of `bench/run.rb`) |
| Bytes per page | raw and gzip, summed over the page's script tags |
| First transform | time to first result in a fresh process (context boot included) |
| Resident memory | RSS growth of the Rails process after boot of the backend |

### Baseline (phase 2)

From `docs/benchmarks.md` (medians in seconds, N=5, 500-file bench tree, 21 bundles, Apple M5). Bytes per page and RSS were not measured in phase 2; the prototype measures them for both arms. Phase 1 hot swap on the dummy app, measured separately in a browser, takes 72 to 122 ms from save to updated DOM (5 edits, mini_racer).

| Metric | Sprockets + Babel 5 (mini_racer) | (JavaScriptCore) | (Node) | Control arm (Sprockets + Sucrase) | Native + Sucrase | Native + esbuild |
|---|---|---|---|---|---|---|
| Cold compile | 2.209 | 28.821 | 42.684 | TBD | TBD | TBD |
| Warm single-file edit (controller file) | 0.004 | 0.060 | 0.084 | TBD | TBD | TBD |
| Warm single-file edit (shared file) | 0.004 | 0.055 | 0.083 | TBD | TBD | TBD |
| Page refresh after edit | 0.020 | 0.074 | 0.103 | TBD | TBD | TBD |
| Bytes per page (raw, gzip) | not measured | n/a | n/a | TBD | TBD | TBD |
| First transform | 0.057 | 0.102 | 0.154 | TBD | TBD | TBD |
| RSS growth | not measured | not measured | not measured | TBD | TBD | TBD |

### Adoption criteria (proposed; maintainer to approve the thresholds)

Adopt `:native` as an opt-in feature only if all hold on the bench tree and the dummy app:

1. Cold compile and page refresh after edit are faster than the best Sprockets + Babel 5 runtime. Proposed threshold: at least 5x on cold compile, at least 2x on page refresh after edit.
2. Native beats the control arm on at least one of page refresh after edit or bytes per page. If it does not, the Sprockets plus faster transformer path is the decision and this ADR is rejected in favour of that smaller change.
3. Golden tests (3.6) pass for every available backend, and the dummy app's pages render the same HTML and mount the same roots under both pipelines.
4. Tree shaking drops at least one file on the dummy app without removing any file a page uses at runtime, and `roots:check` reports no unexplained difference on the dummy app.
5. Resident memory growth for the Sucrase context is within one `AstExtractor` context's cost (the existing context is described as "tens of MB per process" in `component_index.rb`).
6. No runtime dependency is added beyond `mini_racer`.

Default flips to `:native` only after a separate ADR, after at least one real host app has run it for a release.

## 9. Alternatives considered

| Option | What it is | Why not |
|---|---|---|
| Import maps plus jsbundling | `importmap-rails` for ESM in the browser, or `jsbundling-rails` with esbuild/webpack | Components are globals with no `import`/`export`. Both need every file converted to modules. Import maps ship no JSX transform, so a compiler is still needed. jsbundling requires Node. Both change host code, which this ADR rules out. |
| Keep Sprockets, swap only the transformer | A Sprockets processor backed by Sucrase or esbuild | Smallest change, and it likely captures most of the compile speed. It gives no tree shaking, keeps Sprockets' dependency resolution and concatenation on the hot path, and keeps digests tied to `//= require` manifests. Treated as the control arm in section 8, not dismissed. If the control arm gets most of the win, this is the decision. |
| Require Node plus esbuild | A build step through `node_modules/.bin/esbuild`, or `esbuild` bundling | Violates the no-Node constraint for the primary path. The esbuild binary alone does not need Node, which is why it is an optional backend here instead. |
| Ship Babel standalone | `@babel/standalone` as the vendored transform | Largest artifact and slowest boot, and Babel's extra capability (lowering, proposals) is not needed for modern-browser targets. Kept as a user-supplied backend. |
| Go full ESM bundling in Ruby | Rewrite imports, scope-hoist | Large scope and a new class of bugs. Not justified by the stated costs. |

## 10. Open questions for the maintainer

1. Approve `Pipeline` as opt-in behind `config.pipeline`, with `:sprockets` staying the default until a follow-up ADR?
2. Approve Sucrase as the vendored primary backend, with the build step in `vendor/build/` like `ast_extractor.js`?
3. Approve the top-level `const`/`let`/`class` to `var` rewrite for the native pipeline, accepting the lost TDZ and const protection listed in 3.4?
4. Is `:auto` backend order "Sucrase first, esbuild for minify" right, or should it prefer esbuild whenever found? The prototype will inform it, but the default matters for first impressions.
5. Vendor a terser UMD so production can minify with no esbuild binary, or accept unminified plus gzip as the no-tool fallback?
6. Should `react_ujs.js` and the React UMD files be copied into the gem, referenced from the installed react-rails gem, or left for the host to place in `vendor/javascript/`?
7. Is Fast Refresh (vendored `react-refresh`) in scope for a later phase, or is remount-on-swap acceptable permanently?
8. SSR with `prerender: true` is unsupported under `:native`. Acceptable, or must the pipeline also produce the server bundle?
9. Roots: is a committed explicit roots file (`config.roots`, `config.keep`) acceptable as the answer to dynamic component names, given that a missed name breaks a page?
10. Should the gem allow a dev-only per-request switch (for example a `?rm_pipeline=native` parameter) to compare pipelines in one running app? It is not in this proposal.
11. TypeScript: is strip-only (no type check) the intended contract for `ts`/`tsx`?

## 11. Amendments on approval (2026-12-16)

The maintainer approved this ADR and added five requirements. They override the sections above where they conflict.

### 11.1 Every JS file, any directory

Native mode reads every `js`, `jsx`, `es6` and `js.erb` file (and every compound form such as `.js.jsx` or `.es6.jsx`) under `config.source_roots`. The default is `app/assets/javascripts` and `app/javascript`. Directories no longer decide bundles. The `ux/app/<controller>` layout keeps working, but nothing depends on it.

- `//= require` and `//= require_tree` lines in a file's header are honoured as explicit graph edges. The real host app uses them.
- `.js.erb` files are rendered with ERB before the transform. `asset_path` and friends resolve through the native manifest. Only one host file uses ERB, and it only calls `asset_path`.
- Code has no `import`. A file with a real `import` or `export ... from` fails with its path. Plain `export` keywords are stripped (3.4).

### 11.2 No generated files in the repo

Native mode writes nothing under `app/`. There is no `ux_manifests/` directory and no `component_index.json`. Bundles are computed per page from roots (5.2), with chunks by the set of pages that reach a file (ADR 0003). They live in `tmp/cache/react_manifest/` in development and in `public/assets/` after precompile. The hot swap client, the dev roots record and the cache are the only runtime state.

### 11.3 Vendor UMDs are analysed, not only declared

The vendor table in section 4 becomes an override. By default the pipeline reads each UMD's wrapper to learn its exported global and the globals it depends on, and orders vendor files from that. The questions of member-level shaking of large UMDs such as MUI, and of sharing inner dependencies across UMDs, are being settled by the spike in `docs/spikes/umd.md`. Section 4's "vendor files cannot be shaken internally" stands until that spike shows a correct alternative.

### 11.4 Speed target

Bun-class speed is the bar. Concretely, on the 500-file bench tree: cold transform under 0.5 s in-process, a one-file edit visible in the browser under 150 ms, and a server restart with an unchanged tree doing no transforms at all (the digest-keyed cache in 6.1 persists across restarts).

### 11.5 Formats under test

The golden suite (3.6) covers every format the host app and react-rails accept, and every real file of the host app passes through the transform whenever `HOST_APP_PATH` points at it.
