# Spike: analysing and shaking vendor UMDs without Node

Status: throwaway spike on `feat/hot-swap`. Feeds ADR 0001 sections 4 (vendor libraries) and 5 (dependency analysis). Nothing here ships. All code is under `bench/spikes/umd/`.

## Method

- Corpus (read only): `public/vendor/*.js` of the real host app (11 files, plus `babel-standalone.js` for header analysis only) and two react-rails 3.3.0 assets (`react_ujs.js`, `react-source/production/react.js`) as an out-of-sample set.
- App usage: `app/assets/javascripts`, 202 files parsed with Acorn+JSX (0 parse failures).
- Tools: Acorn and acorn-jsx bundled by the repo's esbuild binary into `out/spike.bundle.js` (`bench/spikes/umd/spike.js`), run inside mini_racer. The standalone esbuild binary for B1. Node was never used, not even as a measuring aid.
- Render check: React 18.2 and `ReactDOMServer` from react-rails' `react-server.js` in mini_racer. The corpus has no server renderer (its `react-dom.js` is the client build), so MUI's `ReactDOM` external is a stub (`createPortal` returns children). 79 cases, one per used member, each rendering with representative props and comparing the HTML (emotion inlines its `<style>` tags in SSR, so CSS is compared too). 71 of 79 outputs are longer than 40 characters. Baseline: 0 errors against the original.
- What the render check does not cover: no DOM. Poppers, tooltips on hover, dialog portals, Autocomplete interaction, emotion cache work that touches `document`, and effects are not exercised.
- Timing is median of N=10 fresh V8 contexts. V8 parse and eval is a proxy for browser startup, not a measurement of it (no network, no layout, no code cache).

Rerun, in this order, from the repo root:

```
bundle exec ruby bench/spikes/umd/a_header.rb      # A
bundle exec ruby bench/spikes/umd/a_probe.rb       # A supplement, dynamic probe
bundle exec ruby bench/spikes/umd/b_usage.rb       # which MaterialUI members the app uses
bundle exec ruby bench/spikes/umd/b2_shake.rb      # B2
bundle exec ruby bench/spikes/umd/b1_esbuild.rb    # B1
bundle exec ruby bench/spikes/umd/b_verify.rb bench/spikes/umd/out/mui.b2.optimistic.js   # correctness, any reduced file
bundle exec ruby bench/spikes/umd/b_subsets.rb     # correctness on subsets
MINSER=60 bundle exec ruby bench/spikes/umd/c_dupes.rb   # C
bundle exec ruby bench/spikes/umd/d_load.rb        # D
```

## A. UMD header analysis: works

Prototype: `spike.js` `analyzeHeader`, driver `a_header.rb`. It finds the UMD wrapper on the statement spine, reads the `define([...])` list, the `require("...")` list and the global-branch factory call, and pairs dependencies to globals by argument position. Without a parameterised wrapper (lodash, turbolinks, regenerator-runtime, non-UMD webpack output) it falls back to the inline `define` branch, then `this.X`/`window.X`/`globalThis.X` assignments. Output is one JSON manifest per file in `out/vendor_manifests/`.

Accuracy against hand inspection (fields: globals, externals, wrapper kind, bundler shape; 4 per file):

| Set | Result |
|---|---|
| 12 corpus files | 48/48 after tuning. First run was 45/48: the fallback over-collected `this.x` assignments inside methods (regenerator-runtime, turbolinks) and missed turbolinks' inline `define` as a conditional-expression tail. Fixed by walking only the IIFE spine. |
| 2 react-rails files, out of sample | 6/8 on first run, 8/8 after fixes. react-rails' `react.js` is a minified webpack bundle with no UMD wrapper; the fix was a numeric-keyed function-table detector and a full-AST `window.X =` scan. One of the two "misses" was my own hand truth (I had omitted `window.PropTypes`). `react_ujs.js` was right first time, including the third external `react-dom/server -> ReactDOMServer`. |

Treat the corpus number as fitted and the out-of-sample number as the honest one: 75% before fixes, and the fixes were heuristics added after seeing the failures.

Per-file facts the analyser recovers (see `out/vendor_manifests/*.json`):

- `material-ui`: global `MaterialUI`, externals `react->React`, `react-dom->ReactDOM`, 449 exports (static `e.X=` scan of the factory's top level), shape flat scope. `react-dom`: external `react->React`. `react-draggable`: webpack module table, externals `react`, `react-dom` paired through `__WEBPACK_EXTERNAL_MODULE__359__` order. `axios`, `dayjs`, `interact`, `minisearch`, `react`: no externals. `lodash`, `turbolinks`: inline UMD tail. `regenerator-runtime`: no wrapper, sets `globalThis.regeneratorRuntime`.
- Bundler shape: only two shapes are distinguishable from syntax. `webpack-module-table` (react-draggable, `react_ujs`, react-rails `react.js`) and `flat-scope`. A scope-hoisted rollup bundle (MUI, axios, interact, minisearch, babel), a Closure-compiled file (react, react-dom) and hand-written code (lodash, dayjs, regenerator-runtime) are the same shape to a parser. `__esModule` and `Object.freeze` interop are weak rollup hints only. Pure annotations: 0 in every minified file, 5 in unminified react-draggable.
- Cost: 1 ms (dayjs) to 59 ms (MUI, 503 KB) to 151 ms (babel-standalone, 3 MB), including parse, in mini_racer.

Known gaps:

- A `provides` list of exports is only static for the exports-parameter style (MUI). Flat UMDs that `return` an object (axios, lodash, dayjs) need execution. `a_probe.rb` evaluates each file with stubs and reads `Object.getOwnPropertyNames(global)`: 7 of 11 files evaluated headless with crude stubs (MUI gave 449 keys, equal to the static count; lodash 307; react 36). axios, interact, react-dom (needs React loaded first) and turbolinks failed on missing DOM, so a probe needs per-library stubs and is a fallback, not a base.
- Script-scope leaks are invisible to static analysis: regenerator-runtime also leaks a global `runtime` (probe saw it, the static pass did not).
- Anything that does not follow the `typeof exports` / `define.amd` convention needs the `globals:` hand declaration already in ADR section 4.

Verdict A: yes, a manifest can be derived automatically for the shapes in this corpus. Use it to generate and to check the hand-written `globals`/`requires`, not to replace the declaration.

## B. Member-level shaking of MUI: possible, but gain is modest and the safe version is nearly worthless

App usage (`b_usage.rb`): the app uses 80 distinct `MaterialUI` members through 202 files. A grep for `MaterialUI.X` finds only 50 of them; 31 more arrive through `const { Box, Typography } = MaterialUI` destructuring. Any shaker input must come from an AST pass, not grep. No dynamic access (`MaterialUI[x]`), rest destructuring, aliasing or bare namespace passing exists in the app. One member, `styles` (`MaterialUI.styles && ...`), is feature-detected and is not an export of this build.

What limits shaking: the minified UMD has 0 pure annotations. Every top-level `var x = call(...)` is therefore a possible side effect to any tool. 462 of 1,588 top-level declarations (29%) have an initialiser that is not provably pure even after whitelisting literals, function expressions and known React and `Object` intrinsics. They are mostly `styled(...)(...)`, `createSvgIcon`, emotion and utility-class constructors, and each pins whatever it references.

### B2: Acorn reachability pass in mini_racer (`spike.js` `shake`, driver `b2_shake.rb`)

Scope-aware free-variable analysis over the factory's top-level units (declarators, functions, classes, `e.X=` export elements, attached `X.a=...` assignments, effects). Roots are used exports plus anything with possible side effects. Output keeps the original UMD wrapper and the original minified text of kept units.

| Variant | Raw | gzip | vs original raw / gzip | Produce time | Render diff (79 cases) |
|---|---|---|---|---|---|
| original `material-ui.js` | 514,912 | 148,205 | 100% / 100% | n/a | baseline |
| B2 safe (impure initialisers are roots) | 437,949 | 123,651 | 85% / 83% | 63 ms | 0 differences |
| B2 optimistic (initialisers droppable when unused) | 357,327 | 104,708 | 69% / 71% | 44 ms | 0 differences |

Already minified, so no further minify column applies. The safe mode keeps about 345 KB even if only one cheap member is requested, so it is not a shaker in practice. Optimistic standalone cost per member: Box 49 KB, median member about 55 KB, Select 117 KB, TextField and Autocomplete about 127 KB, floor with zero exports 29 KB (`b2_shake.rb` output).

Subset correctness (`b_subsets.rb`, 8 subsets, both modes, each subset reduced and rendered): 0 differences across 16 runs, including Box alone (optimistic 48.7 KB, 9.5%), Box+Typography+Button (74.7 KB), Select with its dependents (142.7 KB), Autocomplete (201 KB). A case may use members outside its name (Select renders FormControl, MenuItem and more). The test records which members each case touches and reduces to that closure. Without the closure the same subsets differed (34 diffs), which is exactly the indirect-use failure mode that app analysis must also catch.

Negative control: a Box-only build renders 1 of 79 cases identically; the other 78 are `UNDEFINED`. The harness does see missing members.

### B1: esbuild binary (`b1_esbuild.rb`)

Unwrapping the factory into an ES module is mechanical: factory params become default imports of shim modules (`globalThis.React`), `e.X = ...` elements become `export { x as "X" }`, then `esbuild --bundle --format=iife --global-name=MaterialUI` with only the used names exported.

| Variant | Raw | gzip | vs original | esbuild time | Render diff |
|---|---|---|---|---|---|
| all exports, `--minify` | 511,347 | 151,304 | 99.3% | 35 ms | 0 |
| used names, `--minify` | 495,835 | 146,334 | 96.3% | 31 ms | 0 |
| used names, `--minify` plus `--pure:<local fn names>` | 495,835 | 146,334 | 96.3% | 32 ms | 0 |
| used names, minified, injected `/* @__PURE__ */` | 383,767 | 115,117 | 74.5% | 30 ms | 0 |

- esbuild alone removes about 3.7%: the same impure initialisers pin the graph.
- `--pure:name` is a no-op for functions bound in the module. It only applies to unbound (global) callees. The 489 top-level function names changed nothing.
- Injecting `/* @__PURE__ */` before the 722 init-time call sites inside top-level initialisers (source surgery with Acorn positions, `annotateSrc`) lets esbuild shake: 74.5%. This is the same unsafe assumption as B2 optimistic. B2 is smaller (69.4%) because it also drops attached assignments (`Foo.displayName = ...`) and side-effect-free statements esbuild keeps.
- Unminified esbuild output is 128% of the original (whitespace), so minify is mandatory.

Verdict B: member-level shaking of a minified UMD is technically possible with either route and produced 0 render differences, but only by assuming that module-init calls are pure. Without that assumption it saves 3.7% (esbuild) to 15% (B2 safe). With it, 25 to 31% on this app, and 90% for a page that needs only Box. B2 (no esbuild, about 300 lines of JS added to the Acorn bundle) beat B1 and needs no external binary at runtime.

## C. Shared inner dependencies across UMDs: not worth it

`c_dupes.rb`: structural fingerprints of every named function (identifiers anonymised, literals and property names kept) across 11 files (babel excluded). A copy counts as redundant when its fingerprint already occurred in an earlier file. Free-reference analysis marks which copies are closed (no references to sibling bindings, so extractable without rewriting).

- Redundant bytes in the whole 1,052 KB corpus: 1,375 B (0.13%), of which 853 B are closed.
- The real groups are Babel interop helpers (`_typeof`, `_setPrototypeOf`, `_createClass`, `_classCallCheck`) across axios, interact and MUI, plus a React iterator helper in react and react-dom. Everything else in the list is noise from tiny shapes such as `function O(){}`.
- The big inner libraries do not recur in this corpus. emotion, stylis and react-is occur only inside MUI. `clsx` and `prop-types` occur in unminified form only in react-draggable (webpack module paths `node_modules/clsx/...`, `node_modules/prop-types/...`), so a fingerprint match against MUI's minified clsx cannot occur: minified and unminified copies differ structurally. The potential there is under 2 KB.
- React itself is the dominant shared dependency and the externals wiring from A already shares it (react-dom, MUI and react-draggable all take `React` and `ReactDOM` from globals).

Feasibility of sharing for a rollup scope-hoisted minified bundle:

- Extractable only when a function is closed over globals. Free references to renamed siblings require rewriting both bundles to import the shared symbol under a new name. Possible with the scope analysis already in `spike.js`, but each rewrite changes bytes that the sha256 version lock pins.
- Stateful modules (emotion cache and registration, React contexts, id counters) would change behaviour when merged. Only stateless helpers are safe, and those are the 0.8 KB that duplicate.
- Risk is high and the data caps the payoff at about 1 KB of 1 MB. No prototype built, as the brief allows.

Verdict C: do not dedupe. Revisit only if a host loads several libraries that embed the same large stateless library (for example two lodash-embedding files) and the fingerprint report shows more than about 20 KB.

## D. Load speed (`d_load.rb`, V8 in mini_racer, median of 10)

| Variant | Raw | gzip | Parse (compile only) ms | Parse + eval ms |
|---|---|---|---|---|
| full | 514,912 | 148,205 | 4.1 | 16.3 |
| B2 safe | 437,949 | 123,651 | 3.5 | 14.0 |
| B2 optimistic | 357,327 | 104,708 | 2.9 | 9.9 |
| B1 esbuild with injected PURE | 383,767 | 115,117 | 3.2 | 13.2 |

Per page: the host app's shared code (`ux/lib` and the rest outside `ux/app/`, loaded on every page) already uses 79 of the 80 members, so every page set is 78 or 79 members. Per-page shaking saves nothing beyond whole-app shaking here (355,015 to 357,327 bytes). The saving per page is therefore one fixed number: about 157 KB raw, 43 KB gzip, about 6 ms of V8 compile+run in this proxy.

Per-page vendor files would also defeat caching (one MUI variant per member set). One whole-app reduced file is the only sensible shape.

## E. Recommendation

1. Generate a `VendorManifest` for each vendor entry at `vendor add` and at precompile (A is reliable enough). Use it for ordering and for linting the hand declaration: externals give `requires` (topological order, `material-ui` after `react` and `react-dom`), `provides` feed the symbol graph (`MaterialUI`, `React`), and the sha256 key makes the manifest cacheable.
2. Default: ship each vendor file whole, as ADR section 4 says. The ADR statement "vendor files cannot be shaken internally" should be softened to "not shaken by default".
3. Optional per-entry `shake: :members`, only for `exports-param` flat UMDs. Use B2 optimistic, with one whole-app member set (union of all pages), AST-derived. Expected gain on this app: about 31% bytes and gzip, about 6 ms V8, no per-page variants. Safe mode gives 15% and is not worth shipping.
4. Gate the optimistic mode on evidence, not trust: record the reduced file's source hash, the member set, and `shake_mode: optimistic` in the manifest. Fail the build (fall back to whole) if any of the guards below trip.
5. Do not shake: return-value UMDs (axios, dayjs, lodash, interact, minisearch), single-export webpack tables (react-draggable), React and ReactDOM. Their export surface is one object or one function.
6. Do not dedupe inner dependencies (section C).
7. If a real shaking win is wanted, the better lever is outside the gem: the maintainer builds an ES-module MUI once (with `sideEffects: false` metadata, real PURE annotations) and commits the resulting IIFE as the vendor file. That route needs Node once, never at runtime, and gives sound shaking.

`VendorManifest` sketch:

```ruby
VendorManifest = Struct.new(
  :file, :sha256, :bytes,
  :wrapper,     # "umd-param" | "umd-inline" | "none"
  :bundler,     # "flat-scope" | "webpack-module-table" | "browserify"
  :provides,    # ["MaterialUI"]            globals the file defines (symbol graph contract)
  :externals,   # [{module: "react", global: "React"}, ...]  ordered; drives `requires`
  :exports,     # {style: "exports-param", names: [...]} | {style: "return-value"}  (names only when static)
  :shake,       # nil | {mode: "optimistic", members: [...], reduced_sha256: "..."}
  keyword_init: true
)
```

```json
{ "file": "material-ui.js", "sha256": "...", "wrapper": "umd-param", "bundler": "flat-scope",
  "provides": ["MaterialUI"],
  "externals": [{"module": "react", "global": "React"}, {"module": "react-dom", "global": "ReactDOM"}],
  "exports": {"style": "exports-param", "count": 449},
  "shake": {"mode": "optimistic", "members": ["Box", "Button"], "reduced_sha256": "..."} }
```

Guards and failure modes (each should make the pipeline ship whole):

- Dynamic member access: `MaterialUI[name]`, rest destructuring, `Object.keys(MaterialUI)`, `const M = MaterialUI`, passing the namespace to a function, `window['MaterialUI']`. The extractor already reports these (`usageOf` returns `dynamic` and `aliases`). Any hit means ship whole.
- Usage outside the analysed files: ERB views, inline `<script>`, strings evaluated later, and other vendor libraries reading `window.MaterialUI`. The member set must come from every file the page can load, not only `ux/` sources.
- Indirect member use inside the library: a used member pulls its dependents automatically, but a test or host harness that touches `MaterialUI.X` for X outside the set breaks (observed: 34 diffs when the closure was ignored).
- Init-time side effects dropped by the optimistic assumption: emotion cache creation (`createCache({key: "css", prepend: true})` queries and moves `style[data-emotion]` nodes in a browser), `GlobalStyles` and `CssBaseline` registration, anything that writes to `document` or `window` at load. The SSR check cannot see these because it has no DOM. Needs a browser check before enabling.
- CSS-in-JS ordering: emotion inserts rules on first render, so cascade order follows render order, not module-init order, which shaking does not change. A dropped cache created with `prepend` or `insertionPoint` can change where rules land relative to host CSS. Same browser check.
- Version drift: member set, library sha256 and shaker version must all be in the cache key. Upgrading MUI must regenerate the reduced file.
- Exports read from within the factory (`e.X` used internally): `exportsParamHazards` is 0 for this MUI build. The shaker reports it, and a nonzero value must force whole.

## Reproduction notes and caveats

- `bench/spikes/umd/out/` holds generated files (reduced MUI builds, vendor manifests, spike bundle, about 4.8 MB). It is not meant to be committed.
- Corpus-wide shaking numbers describe this MUI 5.15.0 UMD and this host app only.
- Ruby-side `react-rails` path is found by globbing the gem directory (it is not in the root bundle).
- The B2 shaker treats every identifier occurrence with proper function, block, catch and class scoping, but it was only validated on this one 449-export UMD plus 16 subset runs; treat it as a spike, not a library.

## F. Shipped: automatic safe-mode trimming (`Pipeline::VendorShaker`)

Replaces the opt-in `shake: :members` of section E. No per-file setting. `config.vendor_shake` is `:auto` (default) or `false` (`VendorShaker::SETTINGS`).

- Mode: B2 safe only. Every initialiser that may have a side effect is kept, so the gain is the safe-mode number (MUI: 514,912 to 437,961 bytes raw, 148,205 to 123,657 gzip). Optimistic mode is not reachable from Ruby.
- Candidates: any vendor file that exposes one global and that the AST shaker accepts as an exports-parameter UMD. Webpack module registries, return-value UMDs, plain IIFEs, and files with several globals ship untrimmed with a reason.
- Used members: the whole app (`Graph#files`, never per page), plus views (`NS.X`, `NS["X"]`, `{ X } = NS` in `app/views/**`, ERB/HTML comments ignored) and `config.keep`. Any other use disables trimming for that vendor and records `file:line` (line is the first mention that is not a plain static read): computed access, rest or spread, alias, bare value (`Object.keys(NS)`, `for..in`, passing `NS`), the global's name inside a string (`window["NS"]`, `new Function` parameter lists), a file that does not parse, another vendor file reading the global, a view using it any other way.
- Verification: the original and the trimmed file are evaluated in fresh MiniRacer contexts under one shim (`window`/`self`/`global`, a `document` stub, externals as Proxy stand-ins). Each used member must have the same `typeof` and the same own property names. A baseline that does not evaluate, a throw, or any mismatch ships the original and records why. The check catches a dropped dependency that only an eval-style lookup or getter reaches (fixture `vendor_shake/getter.js`). It does not execute members, so it is a tripwire for dropped modules, not a rendering test.
- Cache: `Store#fetch_file("vendor-shake", VERSION, vendor digest, member-set digest)`; both outcomes (trimmed code, or the refusal reason) are stored, so shaking and verification run once per change. Bump `VendorShaker::VERSION` when either changes.
- Result: `VendorShaker.report(graph, config, store:)` returns one `Result` per vendor file (`trimmed?`, `reason`, `used`, `raw_before/after`, `gzip_before/after`, `code`).

Host corpus (the host app, as is): nothing trims. `material-ui` is refused because `ux/react_view_builder/rvb_panes.js.jsx:193` lists `"MaterialUI"` in `RVB_FACTORY_GLOBALS`, which the view builder resolves by name with indirect `eval` and hands to user-generated JSX, so any member can be read at runtime. With that one string removed (throwaway copy), MUI trims to 437,961 bytes with 81 members, verification passes, and `b_verify.rb` reports 79/79 identical renders.
