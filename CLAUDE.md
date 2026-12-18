# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

```bash
# Tests
bundle exec rake test                                           # full suite
bundle exec rake test TEST=test/react_manifest/generator_test.rb  # single file
bundle exec rake test:stress                                    # stress tests

# Linting
bundle exec rubocop --parallel

# Ruby version (managed via asdf)
asdf local ruby 3.3.3
bundle install
```

Coverage is written to `coverage/` via simplecov after every test run.

## Architecture

This is a Rails gem (`react-manifest-rails`) that serves each page only the React code it uses. It has two modes, chosen by `config.pipeline` (unset: native when Sprockets is not loaded):

- **Native** (`:native`): compiles and serves the JS itself from `/rm-assets/`, writes nothing under `app/`. See "Native pipeline" below and `docs/adr/`.
- **Sprockets**: generates per-controller Sprockets manifests (`ux_<controller>.js`). The next sections, up to "Railtie hooks", describe this mode.

### Native pipeline

`Sources` (scan, parse) → `Graph` (who defines and uses each global) → `Roots` (components each view renders) → `Bundler` (chunks per page) → `Server` (dev) or `Precompile` (production). Files are in `lib/react_manifest/pipeline/`, the facade is `pipeline.rb`.

- **`Transform`** (`transform.rb`, `transform/`): JSX to a classic script, top-level `const`/`let`/`class` to `var`. Output keeps every source line. Raises `Transform::Error` with `path`, `line`, `column`, `reason`.
- **`AstExtractor`** (`ast_extractor.rb`): the JS engine (Acorn, Sucrase, minifier) in mini_racer. Source in `vendor/build/`, committed bundle in `vendor/ast_extractor.js`; `vendor/build/README.md` says how to rebuild it.
- **`Vendor`, `VendorShaker`**: read UMD wrappers for their globals and trim unused members in production.
- **`runtime/mount.js`** replaces react_ujs; **`runtime/heal.js`** fetches a component the static scan missed.
- **`HotSwap`** (`hot_swap.rb`, `hot_swap_client.js`): development live update, in both modes. It long-polls `/__react_manifest/changes`, or uses `HotSwapChannel` (ActionCable) when the app loaded it, with the poll as the fallback. `error_overlay.js` is the error screen, opened from a button in the corner (nothing is drawn in the page); "Open in mbeditor" talks to open editors over `BroadcastChannel("mbeditor")`, with `Mbeditor.file_url` for the link; `GET /__react_manifest/frame` gives it source lines, from source dirs only.
- Development serves one file per script so error lines match the source. Other environments use chunks of about 256 KB.
- Sources are UMD files and globals: no `import`, and no TypeScript (`.ts`/`.tsx` are ignored).

### Generated file layout (inside a host app)

```
app/assets/javascripts/ux/
├── app/              ← per-controller source (one subdir → one ux_<name>.js)
│   ├── users/
│   └── notifications/
├── components/       ← shared code → feeds ux_shared.js
├── hooks/
└── lib/
app/assets/javascripts/
├── ux_shared.js      ← AUTO-GENERATED: requires all shared files
├── ux_users.js       ← AUTO-GENERATED: requires ux_shared + users/ files
└── ux_notifications.js
```

### Pipeline

```
TreeClassifier → Scanner → Generator
                         ↘ DependencyMap (reporting only)
```

Both Scanner and Generator delegate all JS symbol work to `SymbolExtractor`.

1. **`TreeClassifier`** (`tree_classifier.rb`) — walks `ux_root` and produces two lists: `shared_dirs` (anything not under `app_dir`) and `controller_dirs` (immediate subdirs of `app_dir`). Uses `File.realpath` to follow symlinks.

2. **`Scanner`** (`scanner.rb`) — Phase 1: regex-indexes exported symbols from shared dirs into a `symbol_index` (`"PrimaryButton" → "ux/components/…"`). Phase 2: scans controller files for usages (JSX tags, hook calls, lib calls) and maps them to the shared files they reference. Delegates all symbol extraction to `SymbolExtractor`; calls `config.excluded_path?` for path filtering.

3. **`Generator`** (`generator.rb`) — builds all manifest content in memory first (`build_shared`, `build_controller`), then writes atomically (temp file + rename) so no partial state is left on failure. Skips files without the `AUTO-GENERATED` header (user-pinned). Idempotent via SHA-256 digest comparison. Delegates symbol extraction to `SymbolExtractor`; calls `config.excluded_path?` for path filtering.
   With `config.auto_shared` (default on), a controller-owned file used by any other
   bundle is promoted into `ux_shared` (transitively) so each file is emitted into
   exactly one bundle; `auto_shared = false` restores legacy cross-app inlining.

4. **`Configuration`** (`configuration.rb`) — single config object. Key options: `ux_root`, `app_dir`, `output_dir`, `extensions` (`%w[js jsx]` by default), `shared_bundle`, `always_include`, `exclude_paths`, `dry_run`, `verbose`. Provides `excluded_path?(abs_path)` (shared predicate used by Scanner and Generator) and `cache_key` (hash over the six fields that affect component maps, used to auto-invalidate `@component_maps_cache` on mutation).

5. **`SymbolExtractor`** (`symbol_extractor.rb`) — `module_function` module with two methods: `extract_definitions(content)` returns all PascalCase/hook symbols defined in a JS/JSX string; `extract_usages(content)` returns all external symbols referenced (filters out locally-defined names and `JS_BUILTINS`). Single source of truth for all regex patterns and builtins. Called by Scanner, Generator, and `ReactManifest.resolve_bundles_for_component_direct`.

6. **`Watcher`** (`watcher.rb`) — wraps the `listen` gem (soft dependency; silently disabled if absent). Started by the Railtie in development. Uses `config.extensions_pattern` for the file filter regex.

7. **`ViewHelpers`** / **`ReactManifest.resolve_bundles`** (`lib/react_manifest.rb`) — `react_bundle_tag` in views calls `resolve_bundles(controller_path)`, which checks disk for matching `ux_*.js` files. Namespace fallback: `admin/reports/summary` tries `ux_admin_reports_summary`, `ux_admin_reports`, `ux_admin`, then `ux_summary` (leaf segment).

8. **`ApplicationAnalyzer` / `ApplicationMigrator`** — one-time tools for migrating an existing monolithic `application.js`. Analyzer classifies each `//= require` line; Migrator rewrites the file (with `.bak` at `chmod 0600`).

9. **`DependencyMap`** (`dependency_map.rb`) — read-only view over scan results. Maintains an inverted index for O(1) `controllers_using(file)` lookups. Used by `react_manifest:analyze`.

### Railtie hooks

- Starts `Watcher` in development if not already running.
- Includes `ViewHelpers` into `ActionView::Base`.
- Prepends `react_manifest:generate` as a prerequisite to `assets:precompile`.
- In development, also reconciles `.gitignore` (adds the manifest-dir ignore entry if
  missing) via `ReactManifest.reconcile_gitignore!` / `GitignorePatcher`. Dev-only;
  production never writes to the app tree at boot.

### Testing

Tests use a minimal FakeRails stub (defined in `test/test_helper.rb`) instead of loading the full Rails stack. Fixture files live in `test/fixtures/dummy/app/assets/javascripts/ux/`. Each test wraps examples in `with_temp_rails_root { }` which copies fixtures to a tmpdir and points `Rails.root` there.

The `ReactManifest` module (including `resolve_bundles` and `controller_candidates`) is redefined inline in `test_helper.rb` for isolation — the production version lives in `lib/react_manifest.rb`.

### Key constraints

- No Node.js at install or run time. JS is parsed with Acorn in mini_racer; `SymbolExtractor` falls back to Ruby regex per file when that fails.
- Ruby 3.0+, and no runtime gem dependency beyond railties and mini_racer.
- The `listen` gem is a soft dependency; never make it required at runtime.
- Generated files carry an `AUTO-GENERATED` header; the generator never touches files without it.
- All manifest writes are atomic (tmp + rename). Content is built fully in memory before any I/O begins.

## Agent skills

### Issue tracker

Issues live in GitHub Issues (`github.com/ojnoonan/react-manifest-rails`). See `docs/agents/issue-tracker.md`.

### Triage labels

Default canonical labels (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout: `docs/adr/`, plus a `CONTEXT.md` at the repo root once one exists. See `docs/agents/domain.md`.
