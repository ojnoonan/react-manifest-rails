# ADR 0004: Zero config and self-healing

Status: Prototype (2026-12-17)
Builds on: ADR 0001 to 0003.

## 1. Context

The native pipeline needed `pipeline`, `lazy_vendor`, `keep`, `source_roots` and `vendor_roots` set by hand, and a component name the static linker missed (a name built at runtime, `eval`, `window[name]`) crashed the page with `X is not defined`. On the host app, dropping one file from the link closures broke 16 of 43 pages.

## 2. Decisions

### 2.1 Defaults

- `config.pipeline` unset is `:native` exactly when `::Sprockets` is not loaded, else `:sprockets`. Disk is never consulted. `mini_racer` is a runtime dependency of the gem and `require "react_manifest"` loads it, so there is no separate missing-engine path.
- `lazy_vendor` is inferred from `react_vendor_tag` / `react_vendor_path` calls in views, helpers and `.js.erb` (ERB, Ruby and HTML comments are skipped). Explicit entries add to the inferred set. Turbolinks and Turbo are kept.
- `vendor_roots` defaults to `vendor/javascript`, `vendor/assets/javascripts`, `lib/assets/javascripts` and `public/vendor`.
- React: the app's own `react.js`, else the loaded react-rails gem's, else React 18.2.0 from `lib/react_manifest/vendor/react-source` (with its licence). Uninstalled gems are never globbed.
- `assets:precompile` is defined when no asset gem defines it, then enhanced.
- Production-like means any environment that is not development or test (`Pipeline.frozen_tree?`): staging reads the tree once, ships the production React build and serves `public/assets/rm` when it exists. Any process builds a bundle named by a URL from the graph when the digest is one of its own, so a second Puma worker or pod needs no page render first.
- `app_shell` is never inferred: a wrong guess changes every page. `rake react_manifest:link` prints one suggestion line when it is unset and exactly one component no view renders reads `children` and renders a Provider.

### 2.2 Self-healing

`runtime/heal.js` (ES5, about 65 lines, no `eval` and no `Function`) loads right after `runtime` and before the first app chunk, with `window.__rmH = { u: chunk URL pattern, f: { file id: [names] } }` and, in its script tag, `data-rm-files`, the ids of every file the page's own chunks carry. Each normal chunk notes `window.__rmR.push(id)` as the first statement before each file (a directive in a file is a plain statement: one file's `"use strict"` never makes its neighbours in the chunk strict). For every global that an app file defines (components, hooks, helpers, constants: a healed file reads the helpers of its own closure the same way) and that is not on the page and whose file this page's chunks do not carry, heal.js installs a non-enumerable, configurable accessor. A page's own chunk replaces it. A name defined by a later chunk of the same page gets no accessor, so reading it ahead of its chunk gives `undefined` as it always did and the file never runs twice. A read of a name the linker missed fetches `heal-<id>-<digest>.js` with a synchronous XHR, runs it as an inline script with the page nonce, logs one `console.warn` and returns the value read from the global the file defined (the transform lowers top-level `const`, `let` and `class` to `var`). A write defines a plain property. A chunk is the one file, with a `//#rm:<id>` marker. What the file reads at load time is healed by the same accessors, so no chunk carries a closure (a closure here is most of the app: 2.6 MB per chunk in development, 344 MB for all of them). A file already run is never run again by healing. A load that fails (404 after a deploy, a network error, a chunk that threw, a policy that blocks inline scripts) logs one `console.error` naming the global and the cause and the read gives `undefined`, as it did before healing, so `typeof X` and `"X" in window` keep working. mount.js resolves component names through the same path.

The map is one cached immutable asset, `heal-<graph digest>.js` (24.6 KB raw, 9.4 KB gzip on the host app: 180 files, 881 names). Chunks are built on demand from the file id and the graph digest and are not entered in the bundle registry, so the 500-entry registry is not filled. `react_manifest:native:precompile` writes the map and every chunk.

### 2.3 CSP

Every script tag the gem emits carries `content_security_policy_nonce` when the app has one. Healing works under `script-src 'nonce-...'` without `'unsafe-eval'` (`test/react_manifest/runtime/heal_test.rb` runs it with `eval` and `Function` throwing). Under `script-src 'self'` alone the inline run is blocked and the failed read logs the error naming the global.

### 2.4 Known limits, accepted

- Any code that reads every own property of `window` (`Object.getOwnPropertyNames(window)` followed by `window[k]`, some leak detectors and value scanners) fires one load per healed file. `for..in` and `Object.keys` do not (the accessors are not enumerable). Measured on the previous map: 75 requests on one page.
- A name that a third-party or inline script declares with `class` or `const` after heal.js ran (a lexical binding, not a property) can still get a healing request when something reads `window.Name`; the file's `var Name` then throws a `SyntaxError` and logs a warning, and the read returns the third-party value. A check would need `eval`.
- The heal request goes to the origin that served the page, not to `config.asset_host`: a synchronous cross-origin XHR needs CORS on the CDN. The app origin serves `/rm-assets` through the middleware, which is what a pull CDN fetches anyway. A push-only CDN with no origin fallback makes healing log the 404.
- Every app file that defines a global is fetchable as `heal-<id>-<digest>.js`, even a file no page ships, and the ids and names are in the map every page loads. Treat every source root as public (it is JavaScript the browser runs).
- A request with `If-None-Match` equal to the digest-only ETag is answered `304` before the bundle is looked up; the client already holds a body for that URL.
- A component added after the layout tag (`react_component` in the layout body) is not in `data-rm-files`, so a read of its name ahead of its chunk heals it and the chunk then runs the file a second time.

## 3. Measurements (production-like bytes, h2, 4x CPU, 4g, users.html cold, median of 5, 128K chunks as measured; the default is now 256K and the map lists every global, not only components and hooks)

| | mounted ms | scriptMs | KB | requests |
|---|---|---|---|---|
| no heal | 728.4 | 297.2 | 525.5 | 31 |
| heal | 741.6 | 302.6 | 533.1 | 32 |

The cost of healing when nothing is missed is 7.6 KB, one request and about 5 ms of script time.

Drop experiment: `ux/lib/render_methods.js` removed from every closure with a local hack. Without heal 16 of 43 pages break (`RenderMethods is not defined`). With heal 0 break, 17 pages make one heal request each, and all 43 match the baseline text and mounts.

## 4. Not checked

- That a strict CSP really blocks `eval` during a heal in a browser. Healing did work in a browser on a production dummy app sending a nonce CSP; the unit test is what makes `eval` and `Function` throw.
- Safari and Firefox.
- A needed vendor global missing from a page that healed a file.

## 5. Designs tried and dropped

| Design | Gain | Why not |
|---|---|---|
| Lazy thunk globals (each file runs on first read) | 10 to 13% less script time | 11 semantic differences from plain scripts. Its missed-name fetch became self-healing. |
| Server-rendered first paint in mini_racer | first paint 1056 to 256 ms | pages became interactive no sooner, LCP was worse, unique URLs cost 17x the CPU and one render could hold a thread 4 s |
| Persisted V8 snapshot | about 5 ms per process start | V8 aborts the process on a corrupt snapshot file |
| Terser | about the size of the in-process minifier | a second JS tool for no smaller output |

## 6. Forked workers

A child forked while a thread is inside V8 inherits V8's locks as held and hangs on its first V8 call: 4 of 560 forks with a thread compiling constantly. Every V8 call now holds `V8_LOCK` and forking waits for it (0 of 1,318). Recompilation and garbage collection stay off V8's helper threads for the same reason. Ruby 3.1 and newer hook `Process._fork`; Ruby 3.0 has none, so `Kernel#fork` and `Process.fork` are wrapped there (3 of 350 forks hung without, 0 of 584 with mini_racer 0.12, 0 of 2,364 with 0.6.4). Limits: V8 use by another gem is not covered. macOS only was tested.

## 7. Beside Sprockets and an app's own script tags

- `LayoutFiles` finds what the layouts load: names in `javascript_include_tag` (only while Sprockets is loaded) and `<script src="/...js">`. Those files, and everything a Sprockets file requires, are left out of every bundle. Without this a classic `application.js` (`//= require jquery3`) raised `DirectiveError`, side effects ran twice, and a `const` present in both copies was a `SyntaxError` for the whole chunk.
- The rule covers all pages at once. With two layouts that both call `react_bundle_tag`, a file loaded by one of them only is missing on the other, so load it in both or in neither.
- React comes from the first of: a layout's script tag, the app's own `react.js` in a vendor root, the loaded react-rails gem, the 18.2.0 build in this gem.
- A file left out is not trimmed, minified or chunked. Deleting its tag hands it to the pipeline. `rake react_manifest:link` lists them.
- `//= require react` that only the react-rails gem can resolve makes that React the page's: vendor files defining `React` or `ReactDOM` are left out. Without this two Reacts met and contexts read as null.
- The real react_ujs is silenced, not removed: `window.ReactRailsUJS` is an accessor that unmounts and disables any react_ujs assigned to it, before or after the runtime loads. Without this every component rendered twice.
- A `.js` file in `app/javascript` with a top-level `import` or `export`, an ES module in a vendor root, and whatever the importmap pins are importmap's. Bundled, one such file failed `assets:precompile` and gave every page a chunk that answered 500. The same `import` under `app/assets` is still an error.
- `react_component` is included after react-rails' own, or the Gemfile order decided which one ran.
- Checked with all of them live in three copies of one app (its own mounter kept; `//= require react` and `react_ujs`; Turbo and Stimulus through importmap): 42 of 42 pages each in production, one root and no console error.
- Checked on Ruby 3.0.7, Rails 7.1.5.1, Sprockets 4.4.1 and active_scaffold 4.0.13: create, edit, show and delete on a page that also mounts a React table, in development and production.
