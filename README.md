# react-manifest-rails

Serve each Rails page only the React code it uses, without Node.

There are two modes. The [native pipeline](#native-pipeline-no-sprockets) compiles and serves the JavaScript itself. The Sprockets mode, described first, generates per-controller Sprockets manifests.

Instead of one monolithic `application.js`, each controller gets a lean `ux_<controller>.js` bundle that only loads what it needs. Shared components, hooks, and libraries are automatically bundled into a single `ux_shared.js` included on every page.

## Quick Start

### 1. Add to Gemfile

```ruby
gem "react-manifest-rails"

group :development do
  gem "listen", "~> 3.0"  # optional: live updates as you save (both modes)
end
```

```bash
bundle install
```

### 2. Add initializer

```ruby
# config/initializers/react_manifest.rb
ReactManifest.configure do |config|
  # All defaults shown — only override what you need to change.
  config.ux_root    = "app/assets/javascripts/ux"
  config.app_dir    = "app"
  config.output_dir = "app/assets/javascripts"
end
```

### 3. Run setup

```bash
bundle exec rails react_manifest:setup
```

This one command:
- Patches `application.js` to remove globally-required React files (they'll be per-controller instead)
- Patches `app/assets/config/manifest.js` to add the `link_tree` directive Sprockets needs to compile the bundles
- Patches your layout(s) to insert `react_bundle_tag`
- Generates the initial `ux_*.js` manifests

Preview changes without writing anything:

```bash
DRY_RUN=1 bundle exec rails react_manifest:setup
```

### 4. Organise your React files

```text
app/assets/javascripts/ux/
  app/
    users/          → compiled into ux_users.js
      users_index.jsx
    dashboard/      → compiled into ux_dashboard.js
      dashboard.jsx
  components/       → compiled into ux_shared.js (included on every page)
    nav.jsx
    button.jsx
  hooks/            → also goes into ux_shared.js
    use_modal.js
  lib/              → also goes into ux_shared.js
    helpers.js
```

### 5. Start the server

```bash
bundle exec rails s
```

In development:
- Missing `ux_*.js` files are generated automatically on boot.
- If `listen` is installed, saving any file under `ux/` regenerates affected manifests instantly.
- Without `listen`, run `bundle exec rails react_manifest:generate` after adding files.

## How Bundle Inclusion Works

Generation is **directory-based** — deterministic and conservative by design.

- `ux_shared.js`: every file from directories outside `ux/app/` (i.e. `components/`, `hooks/`, `lib/`, etc.)
- `ux_<controller>.js`: every file under `ux/app/<controller>/`, plus transitive controller dependencies inferred from component usage across `ux/app/*`

`ux_shared.js` is loaded as a separate script by `react_bundle_tag` and `react_component` helpers. It is intentionally not inlined into every `ux_<controller>.js` manifest to avoid duplicating shared code across controller bundles.

Namespace fallback for nested controllers: `admin/reports/summary` tries `ux_admin_reports_summary`, then `ux_admin_reports`, then `ux_admin`, then `ux_summary`. The most specific match wins.

When using `react-rails`, `react_component("ComponentName")` is also component-aware: the helper infers the matching controller bundle from the component symbol and includes it at render time. This provides a fallback when controller naming and bundle naming do not align perfectly.

The gem's scanner uses regex to detect which shared symbols are referenced in each controller directory (for the `react_manifest:analyze` report). Generation itself stays directory-based to avoid brittle runtime misses from dynamic component references.

## What Gets Generated

```
app/assets/javascripts/ux_manifests/   ← generated; do not edit
  ux_shared.js
  ux_users.js
  ux_dashboard.js
  ...
```

Files carry an `AUTO-GENERATED` header. Any file without it is never overwritten — you can pin a manifest by removing the header.

Writes are atomic (temp file + rename) and idempotent (SHA-256 comparison skips unchanged files).

If a `ux/app/<controller>/` directory is renamed or deleted, its manifest is removed automatically on the next generation (dev file watcher, boot, or `rails react_manifest:generate`) — pinned files are never removed this way.

## Asset Compilation & Minification

The generated files are standard Sprockets manifests — `//= require` directives only. Sprockets processes them identically to `application.js`:

- **Development**: concatenated and served from memory.
- **Production** (`assets:precompile`): concatenated, minified (with whatever JS compressor your app uses — `uglifier`/`mini_racer`, `terser`, libv8, etc.), digested, and gzipped.

The gem hooks into `assets:precompile` as a prerequisite, so manifest generation always runs before Sprockets begins compiling.

## Configuration

```ruby
ReactManifest.configure do |config|
  config.ux_root          = "app/assets/javascripts/ux"
  config.app_dir          = "app"          # subdirectory of ux_root containing per-controller dirs
  config.output_dir       = "app/assets/javascripts"
  config.manifest_subdir  = "ux_manifests" # subdirectory of output_dir for generated files
  config.shared_bundle    = "ux_shared"
  config.extensions       = %w[js jsx]     # Sprockets mode only; see the note on TypeScript
  config.always_include   = []             # extra shared files always added to every bundle
  config.ignore           = []             # controller dir names to skip entirely
  config.isolated_app_dirs = []            # controller dir names that must never leak into other bundles
  config.exclude_paths    = ["react", "react_dev", "vendor"]  # path segments to exclude
  config.size_threshold_kb = 500           # warn if a bundle exceeds this
  config.dry_run          = false          # never write; only print what would change
  config.verbose          = false          # extra diagnostic detail
  config.stdout_logging   = false          # also print status lines directly to stdout (see note below)
end
```

### Key option notes

- **`ignore`**: skips entire controller dirs under `ux/app/`. `ignore = ["admin"]` excludes `ux/app/admin/`.
- **`isolated_app_dirs`**: a controller dir's own `ux_<name>.js` is generated as usual, but its files/symbols are never inferred as a dependency of any *other* controller. When the AST engine below is unavailable (e.g. `mini_racer` failed to load), symbol usage detection is regex-based, so a generic component name can collide with an unrelated word appearing as plain JSX text elsewhere (e.g. a `Show` component vs. a "Show More" button label in a different controller) and get wrongly inlined everywhere. Use this as a manual, always-available fallback for self-contained dirs — e.g. a page-builder tool bundling its own vendored library — that should never leak into other pages, whether or not `mini_racer` is installed. `isolated_app_dirs = ["rvb"]` isolates `ux/app/rvb/`.
- **`exclude_paths`**: excludes files whose path contains any listed segment. Not based on `application.js`.
- **`dry_run`**: also honoured by `DRY_RUN=1` environment variable at runtime.
- **`extensions`** (Sprockets mode only): `ts` and `tsx` make the generator list TypeScript files; Sprockets still needs a compiler of its own for them. The native pipeline reads `.js`, `.jsx` and `.es6` (and `.erb` of each) and ignores `.ts` and `.tsx`.
- **`external_roots` / `external_providers`**: do not point these at files already inside shared `ux/` dirs (`components/`, `hooks/`, `lib/`, etc.). The generator now skips those overlaps to prevent duplicate declarations in browser runtime.
- **`stdout_logging`**: `Rails.logger` always receives status lines regardless of this flag. Turn this on only if your `Rails.logger` does *not* already print to your terminal in development — if it does (common with `RAILS_LOG_TO_STDOUT`, Docker, or `bin/dev`/Foreman setups), enabling this prints every line twice.
- **`lazy_vendor`** (native pipeline only): keeps a vendor global out of every bundle and serves it as its own immutable file. Any global named by a `react_vendor_tag`/`react_vendor_path` call in a view, helper or `.js.erb` is lazy already (calls in comments do not count); `config.lazy_vendor = %w[Babel XLSX]` adds to that. Load one with `<%= react_vendor_tag("XLSX") %>`, or get its URL from `react_vendor_path("XLSX")` (also available in `.js.erb`). See ADR 0002 section 2.4.
- **Component index**: `react_manifest:generate` (and dev boot/watch) also writes `ux_manifests/component_index.json`, a gitignored build artifact. `react_component` reads it instead of parsing `ux/app` with V8 on the first call in each web process. It is used only when its fingerprint (gem version, config, file list and contents) matches; otherwise the runtime parses as before.
- **AST-based symbol extraction**: `mini_racer` is a dependency of this gem. Definitions and usages are derived from a real JS/JSX AST (Acorn) instead of regex, which fixes false positives like a `Show` component colliding with unrelated text such as a "Show More" button label. Falls back to regex extraction per-file on any parse failure (always logged via `Rails.logger.warn` with file/line/column when available) — generation never breaks because of this.

## Native pipeline (no Sprockets)

`config.pipeline = :native` serves every page's JS from `/rm-assets/` with no generated files in `app/`. Left unset, an app whose bundle does not load Sprockets gets it automatically (`mini_racer` is already a dependency); an app that loads Sprockets stays on Sprockets until it asks. Nothing is decided from files on disk.

Sprockets can stay installed for other gems (active_scaffold, jQuery plugins). Keep your `javascript_include_tag "application"`: files a layout already loads, through it or through a plain `<script src="/vendor/react.js">`, are left out of the bundles. Delete a tag to let the gem ship that file instead, in every layout that has `react_bundle_tag`. `rake react_manifest:link` lists the files left out.

react-rails, react_ujs, turbo-rails, importmap-rails and stimulus-rails can stay too:

- `react_component` is this gem's own, with the same markup as react-rails, wherever the Gemfile lists the two. `prerender: true` raises an error, and a controller's `render component: "X"` still needs react-rails (with `prerender: false` it uses this gem's bundles).
- `window.ReactRailsUJS` is this gem's too (`mountComponents`, `unmountComponents`, `getConstructor`, `handleEvent` and the rest). A real react_ujs on the page is stopped from mounting, so nothing renders twice.
- `//= require react` in `application.js` keeps the react-rails gem's React, and no second copy ships.
- ES modules in `app/javascript` and `vendor/javascript`, and files an importmap pins, are left to importmap. `.jsx` files there are still bundled.
- A component inside a lazily loaded Turbo Frame needs `ReactRailsUJS.handleEvent("turbo:frame-load", ReactRailsUJS.handleMount)`, as with react_ujs. One that a Turbo Stream inserts needs `ReactManifest.mount()` after the stream has rendered.

To remove react-rails while Sprockets stays, nothing Sprockets compiles may contain JSX. Delete the generated `ux_*.js` files, any `//= link_tree` for them in `app/assets/config/manifest.js`, every `//= require` of a `.jsx` file in `application.js`, and initializers that set `config.react`.

- **Inferred, shown by `rake react_manifest:link`:** `lazy_vendor` from `react_vendor_tag/path` calls, and a vendor Turbolinks or Turbo is kept. `vendor_roots` defaults include `vendor/assets/javascripts` and `lib/assets/javascripts`.
- **React:** your own `react.js` in a vendor root wins, then the loaded react-rails gem's, then React 18.2.0 bundled in this gem.
- **App shell:** never guessed. When `config.app_shell` is unset and exactly one component no view renders reads `children` and renders a Provider, `rake react_manifest:link` prints it as a suggestion.
- **Deploys:** the layout tag adds `<meta name="react-manifest-digest" data-turbolinks-track="reload" data-turbo-track="reload">`, the same on every page and different whenever any app or vendor file changes or a view moves a root between pages, so Turbolinks and Turbo reload a tab that would mix old and new chunks. Chunks are about 256 KB of source each; early hints are sent where the server supports them.
- **CSP:** when the app has a `content_security_policy_nonce_generator`, every script tag the gem emits carries the nonce.
- **Self-healing:** a component or hook name the static scan missed (a name built at runtime, `eval`, `window[name]`) is fetched synchronously on first use, once, with a `console.warn` naming it; only that file is fetched, and whatever it reads at load is healed the same way, so nothing runs twice. It needs no `eval`, so a nonce-only CSP is enough; under a CSP that blocks inline scripts the failed read logs an error naming the global. Production serves from the source tree, so the app's sources must ship with it (precompiled files are served by URL, not read for the tags). `rake assets:precompile` emits everything it can ask for. See `docs/adr/0004-zero-config-and-self-healing.md`.

## Hot swap (development)

Saving a component updates the open page in a few hundred milliseconds with no full reload.
The watcher compiles only the changed file (through Sprockets, or by itself in the native pipeline), a long-poll endpoint
(`/__react_manifest/changes`) hands it to a small script that `react_bundle_tag` adds in development, and the
script re-evaluates it and re-renders every mounted `react_component` node (`data-hydrate` nodes are skipped).

If the app loads ActionCable, the script uses it (one WebSocket, no ActionCable JS needed) and falls back to the long-poll when the socket cannot be used.

- An error adds to a button in the bottom right corner; nothing is drawn in the page. Click the button for the code around the line, the stack, a copy button and a link that opens the line in your editor. The next good save clears it.
- Syntax errors, render errors, components that could not mount, and errors from event handlers, timers and promises are all listed there. In Sprockets mode only syntax errors and errors from hot-swapped files appear.
- With the mbeditor gem (a version with `Mbeditor.file_url`) the link opens the file there: in an mbeditor tab that is already open, at the line, or in a new one. Browsers do not let a page bring forward a tab it did not open itself, so for a tab you opened by hand the overlay says where the file went. Without mbeditor the editor is Rails' own setting (`RAILS_EDITOR` or `EDITOR`, Rails 8.1+), otherwise VS Code.
- An app with its own error boundary can call `window.ReactManifestHot?.report(error, { component, componentStack })` from `componentDidCatch`, and with `{ component, mount: true }` for a component it could not mount.
- Native pipeline: the overlay also appears when a page loads with a broken file. Each file is its own script in development, so runtime errors in the console and in stack traces name the source file and its real line.
- An app with its own mounter (a `react_wrapper`) reloads the page on each good save instead of swapping.
- Stylesheet saves under `app/assets/stylesheets` swap the matching `<link>` with Sprockets; partials, and every save under Propshaft, reload the page.
- Added or removed files, raw `.js` files with top-level `const`/`let`/`class`, and anything outside `ux/` reload.
- Nothing changes in production: the middleware and the script tag exist only when `Rails.env.development?`.

Add `gem "mini_racer"` to your Gemfile if ExecJS is using JavaScriptCore. It compiles JSX about 17x faster,
and the gem logs a one-time warning at boot when it detects the slower runtime.

## Commands

```bash
# First-time setup (patches application.js, manifest.js, layouts; generates manifests)
bundle exec rails react_manifest:setup

# Regenerate all manifests
bundle exec rails react_manifest:generate

# Preview any command without writing
DRY_RUN=1 bundle exec rails react_manifest:setup
DRY_RUN=1 bundle exec rails react_manifest:generate

# CI gate: writes nothing; exits 1 and prints each "declared twice" warning to stderr
# (cross-bundle top-level const/let/class clashes, always_include double-declares)
bundle exec rails react_manifest:check

# Analyse which shared symbols are used per controller
bundle exec rails react_manifest:analyze

# Print bundle size report
bundle exec rails react_manifest:report

# Watch for changes in foreground (debugging only — dev server already does this)
bundle exec rails react_manifest:watch

# Remove all generated manifests
bundle exec rails react_manifest:clean
```

## Releasing

The publish workflow runs on tag pushes (`v*`), not on branch pushes.

1. Bump `ReactManifest::VERSION` in `lib/react_manifest/version.rb`.
2. Run `bundle install` to refresh the local path spec version in `Gemfile.lock`.
3. Commit and push to `main`/`master`.
4. Create and push a matching annotated tag:

```bash
git tag -a vX.Y.Z -m "Release vX.Y.Z"
git push origin vX.Y.Z
```

This tag push triggers `.github/workflows/release.yml`, which runs tests, creates a GitHub Release, and publishes to RubyGems.

## Troubleshooting

### `AssetNotPrecompiledError` for `ux_*.js`

Sprockets 4 requires an explicit `link_tree` directive to compile files from non-standard paths. Run setup (or manually add the directive):

```bash
bundle exec rails react_manifest:setup
```

This adds `//= link_tree ../javascripts/ux_manifests .js` to `app/assets/config/manifest.js`.

### `react_manifest` tasks not found

```bash
bundle exec rails -T | grep react_manifest
```

If nothing appears:
- Confirm the gem is in `Gemfile` and installed (`bundle show react-manifest-rails`).
- Ensure it is not loaded with `require: false`.
- Restart Spring: `bin/spring stop`.

### Server starts but no bundles are served

Check in order:
1. `app/assets/javascripts/ux/` exists.
2. Controller files are under `ux/app/<controller>/`.
3. Your layout includes `<%= react_bundle_tag %>`.
4. Run `bundle exec rails react_manifest:generate` and confirm files appear in `ux_manifests/`.
5. Confirm `app/assets/config/manifest.js` contains the `link_tree` directive (run setup again if missing).

### Auto-watch not running in development

- Add `listen` to the development group in your Gemfile and `bundle install`.
- Restart the Rails server.
- Without `listen`, run `react_manifest:generate` manually after making changes.

### `ComponentName is not defined` from `react_component`

If you see errors like `UserSignInForm is not defined` (often from `eval` inside `react-rails`), ensure your layout does **not** defer the bundle tag:

```erb
<%= react_bundle_tag %>
```

Using `defer: true` can cause `react_component` inline scripts to run before your `ux_*.js` bundles are executed.

### `Identifier '<Name>' has already been declared`

This usually means the same component/function is being loaded from two separate bundles.

Common cause: a file outside `ux/` (for example `app/assets/javascripts/components/navbar/*` loaded by `application.js`) references a symbol defined in `ux/app/<controller>/...`, while that controller bundle is also loaded via `react_bundle_tag`.

Recommended fix:
- Move globally reused symbols out of `ux/app/*` into a shared dir (`ux/components`, `ux/hooks`, `ux/lib`) so they are emitted once via `ux_shared.js`.
- Keep controller-specific symbols in `ux/app/*` and avoid importing/using them from non-ux global assets.

If you use `external_roots`, `react_manifest:analyze` and generation warnings will now flag this pattern explicitly.

## Compatibility

- Ruby: 3.0+
- mini_racer: 0.6.4+
- Rails: 7.x – 8.x
- Asset pipeline: Sprockets 3 and 4
- JS compressors: uglifier / mini_racer, terser, libv8 / therubyracer — all work transparently

## License

MIT
