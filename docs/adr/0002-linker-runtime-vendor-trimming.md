# ADR 0002: Linker, mount runtime and automatic vendor trimming

Status: Accepted (2026-12-16)
Date: 2026-12-16
Deciders: maintainer
Builds on: ADR 0001 (native pipeline), sections 4, 5, 7 and 11.

## 1. Context

After ADR 0001, the native pipeline still had three gaps the maintainer named.

- Dependencies were found by a name heuristic: PascalCase components and `use*` hooks. A lowercase helper function or a `window.X = ...` export could be missed, so a page could ship without code it needs.
- Mounting still came from react-rails' `react_ujs`. Every component got its own React root, so `useContext` did not cross components. The host app worked around this with `react_wrapper.js.jsx`. That file pins itself to every page and pulls about 100 files with it.
- Vendor trimming was opt-in per file and offered an "optimistic" mode that assumes module setup code is pure.

The maintainer asked for automatic trimming in safe mode only, a robust dependency system, a fix that keeps `useContext` working, and permission to replace Sprockets and react-rails.

## 2. Decisions

### 2.1 Linker: imports and exports from scope analysis

Each file is parsed once by Acorn inside mini_racer (`vendor/build/analysis.js`). A small scope resolver records:

- **exports.** Every top-level binding of any casing, plus `window.X =`, `globalThis.X =`, `self.X =`, `Object.assign(window, {...})`, `Object.defineProperty(window, "X", ...)`, top-level `this.X =` and undeclared `X = ...`.
- **imports.** Every free identifier, any casing, plus static `window.X` reads. JSX roots count; intrinsic tags and attribute names do not.
- **weak imports.** Names read only under `typeof X` or a `window.X` guard. They link when something defines them and are never an error.
- **hazards.** Dynamic global access the linker cannot follow, with a line number: `window[expr]`, direct `eval`, `Function(...)`, `with`, `document.write`, `ReactRailsUJS.getConstructor`.

`Graph.closure` follows imports to exports transitively, across app and vendor files. `Linker.check` reports, per page, every import that nothing in the closure or the platform defines. Platform globals are the runtime's own globals plus `pipeline/browser_globals.txt`, which is generated from TypeScript's `lib.dom.d.ts`. `rake react_manifest:link` prints closures, unresolved names and hazards; `STRICT=1` makes unresolved names fail the build.

Rule: the linker may add files, never drop one a page references. On the host app it dropped 0 files.

Two link rules were settled against the host app.

- **Patching a platform global is not an export.** A `window.fetch = ...` assignment does not make every `fetch` reader depend on the patching file, because readers work with the platform's own `fetch`. A top-level binding of a platform name, such as `const Comment = ...`, still is an export: in a classic script it shadows the DOM global for every later script.
- **A `typeof X` guard still links X, vendor libraries included.** The host uses guards defensively. Modal dragging tests `typeof ReactDraggable` and rack drag tests `typeof interact`, and both features need the library present. Treating guards as "optional" would silently drop those features. A real lazy load, such as the host's `xlsx.js` injected on first export, therefore still ships the library. Excluding that file is the host's call.

### 2.2 Mount runtime replaces react_ujs and the host wrapper

`lib/react_manifest/runtime/mount.js` ships at the end of every vendor bundle. `react_ujs` never ships in native mode.

- Every `[data-react-class]` node mounts as a portal into one root, `#react-manifest-root`.
- The tree is wrapped in `config.app_shell`, a component name, with `config.app_shell_props`. Context therefore crosses every component on the page, which is what the host wrapper's `AppComponent` gave.
- Each mount has its own error boundary, so one failing component does not blank the page.
- Turbolinks and Turbo body swaps carry live mounts across when class and props repeat, or when the mount is marked persist. Scripts that a visit inserts are awaited before mounting.
- A `ReactRailsUJS` shim keeps host code that calls `getConstructor` working.

`react_component` under native builds react-rails-identical markup itself. The gem boots and serves with react-rails absent; an integration test proves this from a Gemfile without it. Server rendering (`prerender: true`) is not supported in native mode and raises.

Consequence for the host: `react_wrapper.js.jsx` is deleted, not fixed. Its `AppComponent` becomes `config.app_shell`.

### 2.3 Vendor trimming: automatic, safe, verified, production only

`config.vendor_shake` is `:auto` by default, or `false`. For each vendor file:

1. Trim only a single-namespace UMD whose exports the shaker can see. Webpack registries, plain IIFEs and multi-global files ship whole, with a reason.
2. Used members come from the whole app and the views, so one vendor bundle stays cacheable across pages. They also come from `config.keep`.
3. Any dynamic use of the namespace disables trimming for that file and records `file:line`. Dynamic use means a computed member, a spread, an alias, passing the namespace as a value, `Object.keys`, `for..in`, another vendor file reading it, or its name in a string.
4. Safe mode only. Module setup code that may have side effects is kept.
5. The trimmed file is evaluated beside the original in fresh mini_racer contexts. Every used member must exist with the same `typeof` and own keys; otherwise the original ships.
6. The result is cached in the Store under the vendor digest, a digest of the member set and the shaker version.

Trimming runs in production and precompile only. In development the whole vendor file ships, because a hot-swapped edit can start reading a member a trimmed file dropped, and hot swap never reloads the vendor bundle.

On the host app, MUI does not trim as-is. `rvb_panes.js.jsx:193` puts the string `"MaterialUI"` in a list the view builder resolves with `eval` and hands to user JSX, so any member can be read at runtime. With that one mention removed in a copy, MUI trims from 514,912 to 437,961 bytes raw, and from 148,205 to 123,657 gzip. Verification passes, and 79 of 79 SSR checks are identical.

### 2.4 Lazy vendor: libraries fetched on demand

`config.lazy_vendor = %w[Babel XLSX]` names vendor globals the page does not need at load. A vendor file that exports a listed name is never pulled by linking (`Graph.closure` skips it; app definers of that name are unaffected) and `Linker.check` does not report the name as unresolved. The file never enters a vendor bundle. It is served whole, untrimmed and untransformed, as `/rm-assets/<basename>-<digest>.js`, registered like any bundle, and `native:precompile` writes it and lists it in `manifest.json`.

Views call `react_vendor_tag("XLSX")` (a plain script tag) or `react_vendor_path("XLSX")`. A `.js.erb` can call `react_vendor_path` too. An erb file's own digest does not move when the vendor file changes, so the lazy vendor digests are part of every bundle's salt: a vendor edit mints new URLs for all bundles and the compiled erb is never served stale. A change to a lazy vendor file is a hot-swap reload like any vendor file. Sprockets mode does not support the helpers. `rake react_manifest:link` prints each lazy vendor's file and URL.

## 3. Known limits

- Editing the app shell itself in development remounts everything under it, so component state on the page resets. Editing any other component keeps state.
- The linker cannot see names reached through hazards. `rake react_manifest:link` lists every hazard so a maintainer can add the names to `config.keep`.
- A pinned file (top-level side effects) ships on every page with everything it links to. On the host, the view builder's parser files are pinned and read `Babel`, so the 3.1 MB babel-standalone ships on every page where the old layout loaded it only on builder pages. Fixing it means moving those files' top-level side effects into functions in the host, or excluding the files.

## 4. Alternatives rejected

- **Optimistic trimming.** It is 31% smaller than the original and verified on the host's probes. Rejected by the maintainer on robustness grounds.
- **Trimming per page.** It breaks cross-page caching of the vendor bundle, and every host page uses 79 of the same 80 MUI members.
- **Exempting string mentions from the dynamic-use rule.** Unsafe. The host's view builder shows a string mention really is a runtime lookup.
- **Keeping react_ujs with a context bridge.** It would still mean one root per component, and react-rails would still be a dependency.
