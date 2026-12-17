# ADR 0003: Content-addressed chunks, early hints, one tracked digest

Status: Prototype (2026-12-16)
Builds on: ADR 0001 (native pipeline), ADR 0002 (mount runtime).

## 1. Context

Every page shipped `vendor` (877 KB), `shared` (1,890 KB source, 546 KB gzip) and a small `page` bundle. `shared` held every app file that two or more pages use, so any edit to a shared file changed one 546 KB URL and every returning user refetched all of it. Two pages with different vendor sets got two unrelated vendor bundles, so a Turbolinks visit between them loaded React a second time.

## 2. Decisions

### 2.1 Signature chunks

Each file gets a signature, the set of known pages whose closure holds it. Files are ordered widest signature first (a file's dependencies always have a signature at least as wide, so the order is still dependencies first). Each run of equal signature is cut into chunks of about 256 KB of source (`Bundler::TARGET`, a constant: see 2.4). A cut lands after a file when a hash of the file's relative path, weighted by the file's size rounded to a power of two, says so, with a cap of twice the target. Content never moves a cut, so editing a file changes one chunk.

Development does not chunk: every file is its own script (`target: 1`), because a browser applies one `//# sourceURL` per script, so errors in a joined chunk named the wrong file and line. On the host app that is 116 scripts instead of 16 and no measurable load time (about 30 ms either way, warm, localhost).

Chunk names are `vendor`, `runtime` (mount.js, its own chunk so a gem upgrade no longer refetches vendor), `shared` (used by every known page), `group` and `page`. A request that is not a known page (a late `react_component`, a development edit) ships a partly needed chunk as an ad-hoc `page` bundle at the chunk's own position, so dependencies still come first. `config.shared_threshold` and `config.chunk_target` are gone.

### 2.2 Early hints

`ReactManifest::EarlyHints` is a `before_action` that sends the page's chunk URLs as `103` before the action renders. It skips non-GET, XHR, non-HTML and Turbolinks visits, and swallows its own errors. It returns at once when the server offers no `rack.early_hints`, and otherwise shares the request's one tree scan with the view helpers. There is no switch.

### 2.3 One tracked digest, no defer

Every page carries `<meta name="react-manifest-digest" content="..." data-turbolinks-track="reload" data-turbo-track="reload">`. The content is a hash of every app and vendor file, both runtimes, the salt and the root names of every page, so it is the same on every page and server of one deploy and changes with any edit or any view change that moves a root between pages (that moves files between chunks). Turbolinks 5 and Turbo 2 both compare the tracked head elements of the current page and the visited one and do a full load when they differ (Turbolinks `getTrackedElementSignature`, Turbo `data-turbo-track="reload"`), which stops a tab from mixing old and new chunks. Tracking script tags instead made every edit to a shared chunk look like a deploy. `config.defer_scripts` is gone: a page that reads the gem's globals from an inline script needs them at load.

### 2.4 Chunk size

`bench/chunk_sweep.rb` changes one file's digest at a time through the real `Bundler` (production bytes: minified, trimmed, gzip 6). The browser half is a throwaway harness, not in the repo (h2, 4x CPU, 4g, 5 runs, users.html). Requests include the heal map.

| Target | first visit KB | requests | mean refetch KB, one shared file | cold mounted ms | cold KB, requests (browser) |
|---|---|---|---|---|---|
| 64K | 445.0 | 40 | 8.9 | 757 | 542.9, 47 |
| 128K | 435.9 | 25 | 19.6 | 742 | 533.1, 32 |
| 256K | 433.3 | 20 | 28.4 | 756 | 530.2, 27 |
| 384K | 430.7 | 15 | 64.9 | 750 | 527.4, 22 |
| 512K | 430.7 | 15 | 64.9 | 754 | 527.4, 22 |

Mounted time does not move (script time dominates: 303 to 308 ms). 256K keeps a returning user's refetch under 7% of the first visit and removes 5 requests against 128K. 384K and above do not cut chunks any further, so they cost more refetch for nothing.

## 3. Measurements (history, taken before minify with 128K chunks as the default; 2.4 holds the numbers for the shipped 256K)

Real app, 43 pages, headless Brave, h2 with a self-signed certificate, 4x CPU, 1.2 MB/s with 60 ms latency, median of 4.

| Plan | users cold first paint / mounted (ms) | KB | requests | refetch after a one-line edit in `ux/lib` (KB) |
|---|---|---|---|---|
| vendor / shared / page (before) | 1020 / 1003 | 882 | 10 | 533 |
| signature only (one chunk per signature) | 1004 / 984 | 854 | 15 | 495 |
| 256 KB | 1068 / 1049 | 863 | 26 | 86 |
| 128 KB | 1052 / 1035 | 866 | 31 | 86 |
| 64 KB | 1076 / 1056 | 877 | 46 | 30 |
| one file per file | 1172 / 1152 | 910 | 132 | not run |

- Refetch is the second visit's transfer minus 91 KB of assets the test server does not cache. Mounted time after the deploy fell from 784 to 383 ms.
- Offline over all 112 shared files, mean refetch is 495 KB before, 40 KB at 128 KB, 21 KB at 64 KB (a simulation, not the shipped Bundler; with it 107 files and 19.6 KB at 128 KB, table in 2.4).
- Warm revisits are unchanged (372 vs 379 ms mounted, script 336 vs 326 ms), so chunk size has no visible V8 code cache effect.
- Over HTTP/1.1 128 KB costs +12 ms (31 requests); one file per file costs +860 ms (132 requests).
- The cost of 128 KB is about +30 ms on a first visit with an empty cache.
- Turbolinks visit between pages with different vendor sets: before, `vgrid_demo` to `rack_demo` loaded a second 308 KB vendor bundle and the page failed (`Cannot read properties of null (reading 'useState')`). After, 60.7 KB and it mounts.

| Option | Result | Kept |
|---|---|---|
| 103 Early Hints, 150 ms simulated render time | first paint 1180 to 1016 ms | yes |
| `defer`, page with server-rendered header | first paint 1040 to 328 ms, mounted unchanged | removed (`config.defer_scripts` is gone, 2.3) |
| `defer`, page with an empty body | 1180 to 1176 ms | |
| `<link rel=preload>` in head | 1180 to 1172 ms | no |
| gzip level 9 | 866 to 863 KB | no |
| similarity ordering for gzip | 741,874 to 741,759 bytes | no |
| brotli | 866 to 743 KB, mounted 1029 to 931 ms | no, not in stdlib |
| Compression Dictionary Transport | one-line deploy 546 KB to 223 B (zstd CLI) | no, not in stdlib |
| speculation rules | not measurable, `HTMLScriptElement.supports("speculationrules")` is false in this browser | no |

## 4. Consequences

- Turbolinks and Turbo insert scripts they evaluate with `async = false`, so chunks run in document order. A synthetic page whose second chunk needs a top-level global of a first chunk delayed 400 ms ran correctly.
- Strict CSP: `script-src` must allow the chunk URLs (`'self'`). The 103 carries no nonce. Nothing is inline except the existing JSON config tag.
- 20 to 40 requests per page want HTTP/2 or 3.
- Early hints only help where the proxy passes 103 on and the browser connection is h2 or h3. The page's static roots decide the list, so a component named only at render time is fetched late as before.

## 5. Not checked

- nginx or another proxy passing a 103 through. Puma itself sends one combined 103 (checked on a live server).
- The host app booted in production (it needs a JS runtime for its own gems; the sweep swaps `Rails.env` inside a development boot). The dummy app was: precompiled, 3 forked Puma workers, 550 of 550 parallel requests answered 200.
- Turbo (Hotwire) in a browser. Only the tracked-attribute source of Turbo was read.
