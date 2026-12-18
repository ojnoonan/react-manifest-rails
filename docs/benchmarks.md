# Asset pipeline benchmarks (baseline)

Measures the pipeline that exists today: react-rails 3.3.0 compiles each `.jsx` file with Babel 5 through ExecJS, Sprockets 4.2.2 joins files into `ux_shared.js` and `ux_<controller>.js`, and this gem generates the manifests. The numbers are a baseline for a replacement pipeline to beat.

## Method

- `bench/generate_tree.rb` writes a seeded synthetic tree: 500 JSX files, 150 shared (100 components, 25 hooks, 25 lib) and 350 across 20 controller dirs. Controller components render 2 to 5 shared components. Files are 43 to 200 lines (one outlier at 38).
- `bench/run.rb` boots a minimal in-process Rails 8.1 development app (`enable_reloading`, `assets.debug = false`, Sprockets compile on, file cache in a fresh tmp dir) from `test/dummy/Gemfile`. No server, no browser. It re-runs itself once per ExecJS runtime and checks the runtime ExecJS actually selected.
- Each measurement is repeated N=5 times. Tables show median / p90 (nearest rank, so p90 is the max at N=5), in seconds.
- Cold: fresh Sprockets cache, generated manifests deleted, then the generator, then every one of the 21 bundles via `find_asset`.
- Warm edit: cache warm, one string literal in one file changed (and its mtime moved a second ahead, because Sprockets keys file digests on `mtime.to_i`). "File alone" is `find_asset(logical, pipeline: :self)`; "bundle" is `find_asset("ux_users.js")` (controller file edited) or `find_asset("ux_shared.js")` (shared file edited). Each timing follows its own edit.
- Page: `Rack::MockRequest` GET of a page whose view is `javascript_include_tag "ux_shared", "ux_users"`, then GET of the two asset URLs it returns. This is a full in-process Rails request plus Sprockets server, without a network or browser. "1 edit" edits a file in `ux_users` first.
- The generator is timed with the gem's own `Generator#run!` (manifests plus `component_index`). Its AST scan calls mini_racer directly, so its time does not depend on `EXECJS_RUNTIME`; the three generator rows differ only by noise.
- First transpile in process is the first Babel call in a fresh process (Babel load into the runtime), before the repeats.

## Rerun

```bash
# Ruby 3.4.5 here: the dummy bundle is installed under that Ruby
BUNDLE_GEMFILE=test/dummy/Gemfile bundle exec ruby bench/run.rb                 # all runtimes, ~8 min
BUNDLE_GEMFILE=test/dummy/Gemfile BENCH_N=7 bundle exec ruby bench/run.rb MiniRacer Node   # subset / more repeats
```

Output is the markdown below. Raw samples go to `bench/results/<runtime>.json`. A runtime that cannot start prints `unavailable` with the error. Run it with no other test suite running.

## Environment of the recorded run

- Apple M5 (Mac17,2), 10 cores, macOS 27.0.1
- Ruby 3.4.5, node v26.5.0, mini_racer 0.22.2, execjs 2.10.1, react-rails 3.3.0, sprockets 4.2.2, babel-source 5.8.35
- Runtimes ExecJS reported: `mini_racer (V8)`, `JavaScriptCore` (macOS system `jsc`), `Node.js (V8)`
- Gem at commit 9a91df7 plus uncommitted work in `lib/` (hot swap) in the working tree. No other test suite was running at start or end of the run.
- Tree: 500 files, 21 bundles (`ux_shared` plus 20 controllers)

## Results (seconds, median / p90, N=5)

| Measurement | MiniRacer | JavaScriptCore | Node |
|---|---|---|---|
| First transpile in process (Babel load) | 0.057 | 0.102 | 0.154 |
| Cold: generator (manifests + component_index) | 0.101 / 0.121 | 0.124 / 0.126 | 0.122 / 0.132 |
| Cold: compile all 21 bundles | 2.209 / 2.357 | 28.821 / 28.881 | 42.684 / 43.934 |
| Cold: total | 2.309 / 2.478 | 28.936 / 29.007 | 42.806 / 44.040 |
| Warm, 1 edit: generator | 0.098 / 0.130 | 0.096 / 0.125 | 0.094 / 0.125 |
| Warm, 1 edit: controller file alone | 0.004 / 0.005 | 0.060 / 0.062 | 0.084 / 0.087 |
| Warm, 1 edit: `ux_users` bundle | 0.010 / 0.011 | 0.065 / 0.067 | 0.089 / 0.095 |
| Warm, 1 edit: shared file alone | 0.004 / 0.004 | 0.055 / 0.058 | 0.083 / 0.085 |
| Warm, 1 edit: `ux_shared` bundle | 0.051 / 0.062 | 0.106 / 0.114 | 0.129 / 0.164 |
| Page, warm: HTML request | 0.005 / 0.007 | 0.007 / 0.011 | 0.006 / 0.006 |
| Page, warm: 2 asset requests | 0.005 / 0.006 | 0.005 / 0.006 | 0.005 / 0.006 |
| Page, warm: total | 0.011 / 0.012 | 0.012 / 0.017 | 0.012 / 0.013 |
| Page, 1 edit: HTML request | 0.014 / 0.015 | 0.067 / 0.070 | 0.096 / 0.097 |
| Page, 1 edit: 2 asset requests | 0.005 / 0.006 | 0.006 / 0.007 | 0.007 / 0.008 |
| Page, 1 edit: total | 0.020 / 0.021 | 0.074 / 0.077 | 0.103 / 0.104 |

Cold per-bundle median (`ux_shared` compiles first and holds 150 files):

| Bundle | MiniRacer | JavaScriptCore | Node |
|---|---|---|---|
| `ux_shared` | 0.693 | 8.710 | 12.807 |
| controller bundles, min / median / max (20) | 0.067 / 0.078 / 0.084 | 0.959 / 1.019 / 1.048 | 1.432 / 1.528 / 1.548 |

## Headline ratios (median, from the table)

- Cold compile of all bundles: JavaScriptCore is 13.0x and Node is 19.3x slower than mini_racer (2.2 s vs 28.8 s vs 42.7 s). That is about 4.4, 58 and 85 ms per file.
- One edit, then the controller bundle: 0.010 s mini_racer, 0.065 s JavaScriptCore (6.5x), 0.089 s Node (8.9x).
- One edit, then a page refresh (HTML plus both assets): 0.020 s mini_racer, 0.074 s JavaScriptCore (3.7x), 0.103 s Node (5.2x).
- Warm page with no edit is about 0.011 to 0.012 s on all three, so the runtime only matters when something recompiles.
- Generator alone is about 0.1 s cold and after one edit, on every runtime.

## Limits

- One machine, one synthetic tree, one run of N=5. p90 at N=5 is the maximum.
- Per-file cost on JavaScriptCore and Node is flat per file and about 13 to 19 times mini_racer's. Why was not investigated.
- Page timing is in-process, so it excludes network, browser parsing and execution, and `react_ujs` mounting.
- The tree is globals-style JSX (no imports), matching the dummy app; Babel 5 does only the JSX and ES2015 transforms here.

## Native pipeline

`ruby bench/run.rb Native` (about 1 minute) re-runs the mini_racer baseline and a control arm, then the native arms, in one session so they share machine state. Same 500-file tree, same edit helper, N=5, median / p90 in seconds.

```bash
export PATH="$HOME/.rbenv/versions/3.4.5/bin:$PATH"
BUNDLE_GEMFILE=test/dummy/Gemfile bundle exec ruby bench/run.rb Native
```

Raw samples and the profile are in `bench/results/native-sucrase.json`, `native-esbuild.json` (measured once, arm since removed), `MiniRacer.json` and `MiniRacer-control.json`.

### Arms

- **baseline**: Sprockets + Babel 5 on mini_racer (the section above).
- **control**: the same Sprockets app, with `config.react.jsx_transformer_class` pointing at a 4-line class that calls `ReactManifest::Transform` (Sucrase). Separates "faster transform" from "replace Sprockets".
- **sucrase / esbuild**: `config.pipeline = :native` with the Sucrase backend, or with an esbuild backend (a spawned binary, one process per file). Sucrase was chosen and the esbuild backend was removed, so only the Sucrase arm still runs in `bench/run.rb`; the esbuild column keeps its measured numbers.
- Native pages are real views: `app/views/<ctrl>/index.html.erb` calls `react_component` for every component of that controller (the same files `ux_<ctrl>` holds), and the layout calls `react_bundle_tag`. "Build a page" is `Pipeline.static_roots` then `Pipeline.bundles_for` then `Pipeline.bundle_source` per bundle, the calls `Server` makes. Page refresh is an in-process GET of `/users` plus a GET of every `<script src>` it names (vendor, shared, page, and the dev-only hot swap client), the baseline's "Page, 1 edit: total" definition.
- Cold: Store directory deleted, `Pipeline.reset!`, analysis caches cleared (`Sources::CACHE`, `Vendor::CACHE`), transform backend rebuilt, then all 20 controller pages built. "Analysis" is `Pipeline.graph` (the generator's counterpart).
- Warm restart: same in-memory reset, Store warm on disk. `Transform.transform` calls are counted: 0 on both backends. The AstExtractor mini_racer context stays loaded (it cannot be unloaded), so a real restart pays slightly more.
- Warm edit: one string literal changed (mtime moved on, as in the baseline). "File alone" is `Pipeline.compile_file`; "page's bundles" is the page build above, including the snapshot rebuild the edit causes. Controller edit is `ux/app/users/users_activity6.jsx` (first path of the glob); shared edit is `ux/components/buttons/*.jsx` `min`, which lands in the native `shared` bundle.

### Results (seconds, median / p90, N=5)

| Measurement | baseline (Sprockets + Babel 5, mini_racer) | control (Sprockets + Sucrase) | native + Sucrase | native + esbuild |
|---|---|---|---|---|
| First transform in process | 0.048 | 0.015 | 0.018 | 0.022 |
| Cold: analysis / generator | 0.098 / 0.110 | 0.100 / 0.107 | 0.125 / 0.136 | 0.132 / 0.144 |
| Cold: compile / transform + build all bundles | 2.221 / 2.289 | 0.696 / 0.761 | 0.331 / 0.364 | 5.896 / 5.981 |
| Cold: total | 2.332 / 2.388 | 0.795 / 0.866 | 0.456 / 0.501 | 6.028 / 6.109 |
| Warm restart: total (0 transforms) | n/a | n/a | 0.243 / 0.245 | 0.258 / 0.278 |
| Warm, 1 controller edit: file alone | 0.004 / 0.004 | 0.001 / 0.002 | 0.001 / 0.004 | 0.012 / 0.013 |
| Warm, 1 controller edit: page's bundles | 0.010 / 0.010 | 0.007 / 0.008 | 0.008 / 0.009 | 0.021 / 0.022 |
| Page, 1 controller edit: HTML + scripts | 0.020 / 0.021 | 0.017 / 0.019 | 0.008 / 0.008 | 0.021 / 0.023 |
| Warm, 1 shared edit: file alone | 0.004 / 0.004 | 0.001 / 0.001 | 0.001 / 0.001 | 0.012 / 0.013 |
| Warm, 1 shared edit: page's bundles (baseline and control: `ux_shared` only) | 0.045 / 0.058 | 0.038 / 0.049 | 0.008 / 0.010 | 0.022 / 0.024 |
| Page, 1 shared edit: HTML + scripts | not measured | not measured | 0.008 / 0.009 | 0.022 / 0.023 |
| Page, warm, no edit: HTML + scripts | 0.011 / 0.011 | 0.011 / 0.012 | 0.006 / 0.006 | 0.006 / 0.007 |

Previous native columns (before the speed work below): cold total 0.535 s, page after a controller edit 0.046 s, page after a shared edit 0.044 s, page warm 0.010 s, warm restart 0.230 s. The baseline and control columns are the earlier run's; in the run that produced the new native columns the same-session baseline was 2.614 s cold total and 0.020 s page after edit, control 0.803 s and 0.018 s.

Transforms: cold 502 (500 app files plus `react.js` and `react_ujs.js`) on both native backends; warm restart 0.

### Bytes per page (`/users`, all script tags, raw / gzip)

| Bundle | baseline | control | native (Sucrase) |
|---|---|---|---|
| shared (baseline: `ux_shared`, 150 files) | 914,660 / 24,762 | not split out | 501,424 / 22,751 (150 files) |
| page (`ux_users` / native `page`, 18 files) | 89,767 / 4,124 | not split out | 62,904 / 3,370 |
| **app code subtotal** | **1,004,427 / 28,886** | **552,288 / 18,480** | **564,328 / 26,121** |
| vendor: `react.js` (development build) + `react_ujs.js` | not in these tags (in a real app `application.js` carries them) | same | 1,255,650 / 281,161 |
| hot swap client (dev only) | none | none | 3,455 / 1,503 |
| **everything the page fetches** | 1,004,427 / 28,886 | 552,288 / 18,480 | 1,819,978 + 3,455 / 307,282 + 1,503 |

Compare app-code subtotals: the vendor row is code the baseline also ships through `application.js`, just outside the two tags measured. Native bundles carry a `//# sourceURL=` line per file in development. The gzip gap to control is file order, not a defect: see "Why native gzip is larger" below. All 150 shared files stay in `shared` because each is reachable from at least 2 of the 20 pages, so this synthetic tree gives tree shaking nothing to drop.

### Native "Page, 1 controller edit": where the time goes

Inclusive ms, median of 5 edit-then-GET runs, from `Benchmark`-style wrappers around the real methods (`bench/run.rb`, profile section of the native child). Entries nest. Before the speed work the HTML request took about 43 ms (snapshot rebuild 25, `Bundler#shared_paths` 10, `tree_fingerprint` 7 over 3 calls, `record_roots` 2.6).

| Step | ms |
|---|---|
| `Pipeline.snapshot` (`tree_fingerprint` + `build_snapshot`), once per request | 4.3 |
| `tree_fingerprint`: `Sources.collect` of the source tree (glob, lstat per file, 1 changed file read) plus views and helpers stat | 3.1 |
| `Sources.entry` x500: stat compare, 1 read and SHA-256 | 0.6 |
| `build_snapshot`: `Sources.scan` over the collected entries 0.8, `Graph.build` 1.0 (shared split, closures and `Roots.static` carried over) | 1.2 |
| `Bundler#shared_paths` (carried over, was 22 `Graph#closure` runs) | 0.0 |
| 3 asset requests: `bundle_source` (page bundle: 18 `compile_file`, 1 transform 0.25) | 0.7 |

Steady state with no edit: the HTML request is about 2.7 ms, all of it the one `tree_fingerprint`.

### Reading the numbers

- Cold: native Sucrase total is 0.456 s (0.456 / 0.501 median / p90), 5.1x faster than the 2.332 s baseline of the earlier run (5.7x against the 2.614 s same-session baseline) and 1.8x faster than control. Transform plus build 0.331 s, with analysis 0.456 s: under the 0.5 s of ADR 11.4. esbuild is slower than the baseline's cold (6.0 s against 2.3 s) because it starts one process per file.
- What got cold under the bar: each app file is parsed once (the analysis parse also returns the lowered code) instead of twice, and Sucrase no longer builds a source map nobody reads (`map: false`; a third of its time). The remaining 0.331 s is the 502 Sucrase transforms, one atomic Store write per file (about 0.05 s of it in a standalone timing of 500 writes) and bundle assembly; not broken down further.
- Warm restart does no transforms; 0.24 s is the analysis re-parse (Sources cache is in memory only) plus reading 21 bundles' files from the Store.
- A controller edit then a page refresh costs 0.008 s native, 0.020 s baseline, 0.018 s control (2.5x faster than baseline). What changed: a file whose stat (mtime, ctime, size, inode) is unchanged is not read or hashed, the shared split and page closures carry over an edit that changes no definition, usage, require or pin, `Roots.static` carries over when no view or helper changed, the tree is checked once per request, and the source scan is the change check instead of a second walk.
- Against the ADR criteria on this data: cold 5.1x to 5.7x (threshold 5x, pass), page refresh after edit 2.5x faster than baseline (threshold 2x, pass), and native beats control on page refresh after edit (0.008 against 0.018, pass) though not on bytes (see below).

### Why native gzip is larger than control

Same 150 shared files, `Zlib.gzip` default level, native `shared` bundle only (raw / gzip):

| Variant | raw | gzip |
|---|---|---|
| as served: dependency order, with `//# sourceURL=` | 501,424 | 22,751 |
| dependency order, no `sourceURL` | 490,763 | 21,319 |
| sorted by path, with `sourceURL` | 501,424 | 16,367 |
| sorted by path, no `sourceURL` | 490,763 | 15,085 |

Cause: file order. `Graph#closure` emits dependencies first, so each hook or lib lands next to the one component that uses it and similar files are scattered across the 32 KB deflate window; control (Sprockets `require_tree`) concatenates alphabetically, so near-identical siblings sit together. The `sourceURL` lines cost 1.4 KB gzip (dev only). No wrapper or duplicated content is involved. This is not a pipeline defect, since the order is what keeps `var X` definitions ahead of their users, so it is not changed here. Sorting by path is not allowed (it breaks dependency order); a topological sort that breaks ties by path would recover part of the 6.4 KB, not measured and not done.

### After the linker and mount runtime (ADR 0002), 2026-12-16

Two runs on a loaded machine (load average 8 to 17), N=5 medians. Baseline / native Sucrase:

| Measurement | Run 1 | Run 2 |
|---|---|---|
| Cold total | 3.995 s / 0.545 s (7.3x) | 2.675 s / 0.532 s (5.0x) |
| Page after one controller edit | 0.027 s / 0.010 s (2.7x) | 0.023 s / 0.009 s (2.6x) |
| Page, warm, no edit | 0.014 s / 0.007 s | 0.012 s / 0.006 s |
| Warm restart (0 transforms) | 0.289 s | 0.286 s |

Both runs were slowed by three runaway probe processes. Rerun on a quiet machine (load average 1.4), with lazy vendor and without react_ujs:

| Measurement | Baseline | Native Sucrase |
|---|---|---|
| Cold total | 2.298 s | 0.457 s (5.0x; ADR 0001 11.4 target under 0.5 s holds) |
| Page after one controller edit | 0.020 s | 0.008 s (2.5x) |
| Page, warm, no edit | 0.011 s | 0.005 s |
| Warm restart (0 transforms) | n/a | 0.244 s |

### Current build (ADR 0003 and 0004), 2026-12-17

Server side: `bench/run.rb Native`, all columns from one session, median of 5, 500-file tree.

| Measurement | Sprockets + Babel 5 | Sprockets + Sucrase | Native |
|---|---|---|---|
| Cold total | 2.317 s | 0.838 s | 0.430 s (5.4x) |
| Warm restart, all pages (0 transforms) | n/a | n/a | 0.091 s (was 0.244) |
| Page after one controller edit | 20.8 ms | 16.9 ms | 8.9 ms (2.3x) |
| Page, warm, no edit | 11.4 ms | 11.4 ms | 5.6 ms |

Browser side: a real app (43 pages), headless Brave, 4x CPU slowdown, simulated 4g, HTTP/1.1, production bytes on both sides, median of 7, two rounds (second shown). The harness is not in the repo. "Before" is the native pipeline before chunking and minifying, not Sprockets.

| Page | | First paint | Transfer | Requests |
|---|---|---|---|---|
| users | first visit | 1028 to 792 ms | 881 to 540 KB | 10 to 27 |
| users | repeat visit | 404 to 396 ms | 91 to 93 KB | 10 to 27 |
| vgrid_demo | first visit | 1032 to 788 ms | 881 to 533 KB | 8 to 21 |
| vgrid_demo | repeat visit | 400 to 408 ms | 91 to 92 KB | 8 to 21 |

Repeat visits do not change: both rounds differ by 12 ms or less, in either direction. All 43 pages show the same text with 0 errors, apart from the app's own development-only badge.
