require "digest"
require "erb"
require "json"
require "fileutils"
require "zlib"

require "react_manifest/pipeline/tree"
require "react_manifest/pipeline/sources"
require "react_manifest/pipeline/infer"
require "react_manifest/pipeline/graph"
require "react_manifest/pipeline/roots"
require "react_manifest/pipeline/vendor"
require "react_manifest/pipeline/vendor_shaker"
require "react_manifest/pipeline/store"
require "react_manifest/pipeline/bundler"
require "react_manifest/pipeline/server"
require "react_manifest/pipeline/precompile"

module ReactManifest
  # Native pipeline facade (docs/adr/0001-pipeline.md): every JS file is transformed once into the
  # on-disk Store and concatenated per page into vendor / shared / page bundles. Writes nothing
  # under app/. Analysis (Sources, Graph, Roots, Vendor) lives in pipeline/{sources,graph,roots,...}.rb.
  module Pipeline # rubocop:disable Metrics/ModuleLength
    Snapshot = Struct.new(:fingerprint, :graph, :static, :pages, :bundler, :view_calls, :vendor_calls,
                          keyword_init: true)

    SCRIPT_EXT = /\.(?:js|jsx|es6|erb|haml|slim|rb)\z/
    REGISTRY_LIMIT = 500
    # Part of every chunk digest: bump when the bytes a chunk is built from the same files change shape.
    CHUNK_FORMAT = "files-noted-3".freeze

    # A file changed after its digest was handed out; the old URL cannot be built any more.
    class StaleError < StandardError; end

    @mutex = Mutex.new
    @registry = {}

    class << self # rubocop:disable Metrics/ClassLength
      # config.pipeline wins. Unset, an app whose bundle has no Sprockets is native and every other app stays on
      # Sprockets: the Gemfile.lock decides, never the files on disk.
      def native?(config = ReactManifest.configuration)
        (config.pipeline || (defined?(::Sprockets) ? :sprockets : :native)) == :native
      end

      # Production and every environment that serves like it (staging): the tree is read once, the production React
      # build ships and precompiled files are served. Development and test re-read the tree per request.
      def frozen_tree?
        !(Rails.env.development? || Rails.env.test?)
      end

      def store
        dir = File.join(Rails.root.to_s, "tmp/cache/react_manifest")
        @store = nil if @store && @store.dir != dir
        @store ||= Store.new(dir)
      end

      # Forget the analysis so the next request re-reads the tree. The Store is never invalidated.
      def invalidate!
        @mutex.synchronize { @snapshot = nil }
      end

      # Files from the last analysis without rebuilding it; nil before the first build.
      def current_files
        @mutex.synchronize { @snapshot&.graph&.files }
      end

      def reset!
        @mutex.synchronize do
          @snapshot = nil
          @store = nil
          @registry = {}
        end
        Tree::DIRS.clear
        Ledger.reset!
      end

      # Transformed code for one file. The Store key is the file's digest plus the backend id, so an
      # unchanged file is never transformed twice, across restarts too. +digest+ saves a re-hash.
      def compile_file(path, digest: nil)
        path = path.to_s
        source = render_erb(path) if path.end_with?(".erb")
        digest = Digest::SHA256.hexdigest(source) if source
        expected = digest
        digest ||= Digest::SHA256.hexdigest(Sources.read(path))
        store.fetch_file(digest, Transform.backend.id, "jsx") do
          source ||= Sources.read(path)
          raise StaleError, path if expected && Digest::SHA256.hexdigest(source) != expected

          code = Sources.take_code(path, digest) unless path.end_with?(".erb")
          code ||= source if Vendor.identity?(digest) && !source.start_with?("\uFEFF")
          code || Transform.transform(source, path: path).code
        end
      end

      # The self-healing runtime with its name map (see runtime/heal.js), registered like any bundle.
      def heal_bundle
        register([snapshot.bundler.heal_bundle]).first
      end

      # Everything healing can ask for: the map and one chunk per file in it. Precompile writes them all.
      def heal_bundles
        bundler = snapshot.bundler
        [heal_bundle, *bundler.heal_map.keys.map { |id| bundler.heal_chunk(id, bundler.graph_digest) }]
      end

      # Digest of every app and vendor file and every page's roots: what Turbolinks tracks.
      def graph_digest
        snapshot.bundler.graph_digest
      end

      # [Bundle] for these root names, vendor first. Registered so Server can build them by URL.
      def bundles_for(names, loaded: [])
        bundler = snapshot.bundler
        bundles = register(bundler.bundles_for(names, loaded: loaded))
        # A bundle no known page has (a name read at render time, a component after the layout tag) cannot be rebuilt
        # from its URL by another worker or pod: store it now, once per digest, so any process on this cache serves it.
        unless loaded.empty? && bundler.page?(names)
          bundles.each { |b| store_bundle(b) unless bundler.known?(b) }
        end
        bundles
      end

      # The whole-file bundle of a config.lazy_vendor global, registered like any other. ArgumentError for a name
      # that is not listed or that no vendor file exports.
      def lazy_vendor(name)
        name = name.to_s
        listed = snapshot.graph.lazy_names
        unless listed.include?(name)
          raise ArgumentError, "#{name.inspect} is not lazy: add it to config.lazy_vendor or call react_vendor_tag " \
                               "(lazy: #{listed.join(', ')})"
        end

        bundle = snapshot.bundler.lazy_bundle(name) or raise ArgumentError, "no vendor file exports #{name}"
        register([bundle]).first
      end

      # Root names the views mention for "controller#action": the action's template, the controller's
      # partials ("users#*") and layouts/helpers ("*").
      def static_roots(page_key)
        snapshot.static.values_at(Roots::ALL_PAGES, "#{page_key.split('#').first}#*", page_key).compact.flatten.uniq
      end

      # Development only: remember which components a page rendered, so shared/page splits learn pages
      # no static scan could see. Persisted in tmp/react_manifest/roots.jsonl.
      def record_roots(page_key, names)
        return unless Rails.env.development? && names.any?

        snap = snapshot
        known = snap.pages[page_key] || []
        return if (names - known).empty?

        Roots.record!(ReactManifest.configuration, page_key, names - snap.static.fetch(Roots::ALL_PAGES, []))
        # As known_pages does: the roots of every page and of the controller's layouts and partials come with it.
        shared = snap.static.values_at(Roots::ALL_PAGES, "#{page_key.split('#').first}#*").compact.flatten
        snap.pages[page_key] = (known | names | shared).sort
        snap.bundler = new_bundler(snap.graph, snap.pages)
      end

      # Runs the block with the snapshot validated once: every Pipeline call inside reuses it instead of re-stat'ing
      # the tree. +pin+ is a Hash the caller keeps for as long as that should hold (a request).
      def with_snapshot(pin)
        outer = Thread.current[:react_manifest_pin]
        Thread.current[:react_manifest_pin] = pin
        yield
      ensure
        Thread.current[:react_manifest_pin] = outer
      end

      # Parsed graph, for callers that need to classify a path (hot swap).
      def graph
        snapshot.graph
      end

      # Infer::Note for every setting the gem worked out itself (not set in config).
      def inferences
        snap = snapshot
        explicit = ReactManifest.configuration.lazy_vendor.map(&:to_s)
        lazy = snap.vendor_calls.except(*explicit).map do |name, file|
          Infer::Note.new("lazy_vendor", name, "#{file} calls react_vendor_tag/path")
        end
        [*snap.graph.inferred_keep, *lazy]
      end

      # { path => [global names] } of the source files the layouts already load, which no bundle carries.
      def layout_files
        served = Sources.collect(ReactManifest.configuration).select { |e| e[:served] }
        served.to_h { |e| [e[:path], e[:analysis][:definitions]] }
      end

      # Component names that look like the app shell (see Infer.shell_candidates); only worth suggesting when one is
      # left and config.app_shell is unset.
      def shell_candidates
        snap = snapshot
        Infer.shell_candidates(snap.graph, snap.static.values.flatten)
      end

      # Bundle bytes by URL name, nil when this digest is not one of this graph's bundles (Server answers 404). A page
      # rendered by another process (a second Puma worker, another pod) registered nothing here, so a bundle missing
      # from the registry is found in the graph (Bundler#find).
      def bundle_source(name, digest)
        bundle = @mutex.synchronize { @registry["#{name}-#{digest}.js"] }
        bundle ||= snapshot.bundler.find(name, digest)
        return store.read_bundle(name, digest) unless bundle

        store.fetch_bundle(name, digest) { store.batch { concatenate(bundle) } }
      rescue StaleError
        nil
      end

      # Short stable id of a source file (what chunks note in window.__rmR).
      def file_id(path)
        snapshot.bundler.file_id(path)
      end

      # Ids of every file these bundles carry.
      def file_ids(bundles)
        bundler = snapshot.bundler
        bundles.flat_map { |b| b.files.map { |f| bundler.file_id(f.path) } }.uniq
      end

      # Existing absolute source directories.
      def source_dirs(config)
        config.source_roots.map { |r| File.expand_path(r, Rails.root.to_s) }.select { |d| Dir.exist?(d) }
      end

      def watch_pattern(config)
        native?(config) ? /\.(js|jsx|es6)(\.erb)?\z/ : config.extensions_pattern
      end

      # What the watcher listens on: the source roots when native, else the ux tree.
      def watch_dirs(config)
        native?(config) ? source_dirs(config) : [config.abs_ux_root].select { |d| Dir.exist?(d) }
      end

      # { page_key => root names } for every page the bundles are split over.
      def pages
        snapshot.pages
      end

      private

      # Best effort: a file that does not build is reported when its URL is fetched, not by the page that names it.
      def store_bundle(bundle)
        bundle_source(bundle.name, bundle.digest)
      rescue StandardError
        nil
      end

      def register(bundles)
        @mutex.synchronize do
          bundles.each do |b|
            @registry.delete(b.file_name) # re-registering moves it to the back of the eviction order
            @registry[b.file_name] = b
          end
          @registry.shift while @registry.size > REGISTRY_LIMIT
        end
        bundles
      end

      # The tree is re-stat'ed per development request (a few ms for ~500 files) unless a pin holds one; production
      # builds once.
      def snapshot
        pin = Thread.current[:react_manifest_pin]
        return pin[:snapshot] if pin&.key?(:snapshot)

        snap = @mutex.synchronize do
          fingerprint, entries = tree_fingerprint
          if @snapshot.nil? || @snapshot.fingerprint != fingerprint
            @snapshot = build_snapshot(fingerprint, @snapshot, entries)
          end
          @snapshot
        end
        pin[:snapshot] = snap if pin
        snap
      end

      # Each file is preceded by a note that it ran (window.__rmR), so the self-healing runtime never runs one twice,
      # even when a file reads a name of its own. A heal chunk puts the id on a line of its own instead, for the
      # runtime to run only the files the page lacks. A directive in a file is a plain statement here: a chunk joins
      # many files, so one file's "use strict" must not make its neighbours strict.
      def concatenate(bundle)
        return bundle.files.first.code if bundle.name == "heal"

        development = Rails.env.development?
        bundler = (@snapshot || snapshot).bundler # only for file ids: an asset request needs no scan of the tree
        heal = bundle.name.start_with?("heal-")
        lazy = bundler.lazy?(bundle)
        bundle.files.map do |file|
          code = if file.respond_to?(:code)
                   file.code
                 else
                   compile_for_page(file, development)
                 end
          code = minify(code, file.path) if minify?
          code = "#{code}\n//# sourceURL=#{relative(file.path)}" if development
          id = bundler.file_id(file.path)
          next "//#rm:#{id}\n#{code}" if heal
          next code if lazy

          # On the file's own first line in development, so the browser's line numbers are the file's.
          "(window.__rmR=window.__rmR||[]).push(#{id.inspect});#{"\n" unless development}#{code}"
        end.join("\n;\n")
      end

      # In development a file that does not compile ships a script that says where it broke (hot_swap_client.js shows
      # it), so the page names the syntax error and its other files still run.
      def compile_for_page(file, development)
        compile_file(file.path, digest: (file.digest unless file.path.end_with?(".erb")))
      rescue Transform::Error => e
        raise unless development

        error = ERB::Util.json_escape(JSON.generate(path: relative(file.path), line: e.line, column: e.column,
                                                    message: e.reason))
        "(function(e){(window.__rmErrors=window.__rmErrors||[]).push(e);" \
          "console.error('[react-manifest] '+e.path+(e.line?':'+e.line+':'+e.column:'')+' '+e.message)})(#{error});"
      end

      # Cache key part: the vendored minifier's own digest, so a gem upgrade never serves an older minifier's output.
      def minifier_id
        @minifier_id ||= "minify@#{AstExtractor.engine_digest}"
      end

      def minify?
        !Rails.env.development?
      end

      # Production ships every file minified in process (vendor/build/minify.js: comments, whitespace, local
      # renames, the output reparsed and checked against the input AST). Cached by content. A file the minifier
      # cannot parse or prove ships as it was.
      def minify(code, path)
        store.fetch_file(Digest::SHA256.hexdigest(code), minifier_id) do
          result = AstExtractor.minify(code)
          if result["success"]
            result["code"]
          else
            Rails.logger.warn("[ReactManifest] minify skipped #{relative(path)}: #{result.dig('error', 'message')}")
            code
          end
        end
      end

      def warn_without_sources(config)
        return unless frozen_tree? && source_dirs(config).empty?

        Rails.logger&.warn("[ReactManifest] no source directory (#{config.source_roots.join(', ')}): pages render " \
                           "without components. Deploy the sources, the script tags are worked out from them.")
      end

      def build_snapshot(fingerprint, prev = nil, entries = nil)
        config = ReactManifest.configuration
        warn_without_sources(config)
        patched = prev&.graph&.patch(entries) if entries
        # [source files, views and helpers]: only the second can change which roots a page names.
        views_same = fingerprint && prev&.fingerprint&.last == fingerprint.last
        static = views_same ? prev.static : Roots.static(config)
        view_calls = views_same ? prev.view_calls : Infer.vendor_calls(real_root, Infer.view_files(real_root))
        calls = Infer.vendor_calls(real_root, Infer.erb_files(config, real_root)).merge(view_calls) { |_, a, _| a }
        # A patched graph keeps its lazy set, which a new react_vendor_tag call in an edited .js.erb may have changed.
        patched = nil if patched && patched.lazy_names.sort != (config.lazy_vendor.map(&:to_s) | calls.keys).sort
        graph = patched || Graph.build(config, entries, lazy: calls.keys)
        lazy_same = prev && prev.graph.lazy_names.sort == graph.lazy_names.sort
        pages = known_pages(static.merge(Roots.recorded(config)) { |_, a, b| a | b })
        bundler = new_bundler(graph, pages)
        # A content-only edit changes no definition, usage, require or pin, so the shared split and the page
        # closures stay what they were. A changed lazy set moves vendor files out of (or into) every closure.
        bundler.inherit(prev.bundler) if lazy_same && prev.pages == pages && (patched || prev.graph.same_shape?(graph))
        Snapshot.new(fingerprint: fingerprint, graph: graph, static: static, pages: pages, bundler: bundler,
                     view_calls: view_calls, vendor_calls: calls)
      end

      # Each page ("users#show") widened with the roots every page shares. "users#*" and "*" stand for the actions that
      # name no component themselves: what those ship must be known too, for precompile and for other Puma workers.
      def known_pages(found)
        everywhere = found.fetch(Roots::ALL_PAGES, [])
        { Roots::ALL_PAGES => [] }.merge(found).to_h do |key, names|
          [key, (names | found.fetch("#{key.split('#').first}#*", []) | everywhere).sort]
        end
      end

      def new_bundler(graph, pages)
        config = ReactManifest.configuration
        salt = [CHUNK_FORMAT, Transform.backend.id, Rails.env.development?, *lazy_digests(graph)]
        salt << minifier_id if minify?
        # One file per script in development: an error's file and line are then the source's own.
        target = Rails.env.development? ? 1 : Bundler::TARGET
        Bundler.new(graph, pages, root: real_root, salt: salt, target: target, trims: trims(graph, config),
                                  extra_roots: [config.app_shell].compact.map(&:to_s),
                                  erb_digest: ->(path) { Digest::SHA256.hexdigest(render_erb(path)) })
      end

      # A .js.erb embeds react_vendor_path, which carries the lazy vendor's digest, so a lazy vendor edit must change
      # bundle digests (an erb file's own digest does not move).
      def lazy_digests(graph)
        graph.lazy_files.map { |path| graph.files[path].digest }
      end

      # Trimmed vendor files, production only: a development edit may start reading a member the trimmed file
      # dropped, and hot swap never reloads the vendor bundle.
      def trims(graph, config)
        return {} if Rails.env.development?

        VendorShaker.report(graph, config, store: store).select(&:trimmed?).to_h do |r|
          [r.path, Bundler::TrimmedFile.new(r.path, Digest::SHA256.hexdigest(r.code), r.code)]
        end
      end

      # [fingerprint, entries]; production has neither. Development scans the source tree for it: a file whose
      # stat has not moved costs one lstat and no read (Sources::CACHE), so the scan doubles as the change check
      # and a changed tree is not walked twice. Views and helpers are stat'ed separately (they feed the roots).
      def tree_fingerprint
        return if frozen_tree?

        entries = Sources.collect(ReactManifest.configuration)
        views = %w[app/views app/helpers].flat_map { |r| Tree.files(File.join(Rails.root.to_s, r)) }.grep(SCRIPT_EXT)
        stats = views.sum do |f|
          st = File.stat(f)
          f.hash ^ st.mtime.to_f.hash ^ st.size
        rescue SystemCallError
          0
        end
        [[entries.sum { |e| e[:path].hash ^ e[:digest].hash }, stats], entries]
      end

      # Source paths are realpaths; Rails.root may sit behind a symlink (macOS /var, Capistrano current).
      def real_root
        root = Rails.root.to_s
        @real_root = nil unless @real_root&.first == root
        @real_root ||= [root, File.realpath(root)]
        @real_root.last
      end

      def relative(path)
        path.delete_prefix("#{real_root}/")
      end

      # .js.erb: asset_path and friends come from the app's view helpers; react_vendor_path is added here.
      def render_erb(path)
        view = defined?(ActionController::Base) ? ActionController::Base.helpers : Object.new
        view.define_singleton_method(:react_vendor_path) do |name|
          url = ReactManifest::Pipeline.lazy_vendor(name).url
          respond_to?(:javascript_path) ? javascript_path(url, extname: false) : url # the same URL as the view helper
        end
        ERB.new(Sources.read(path)).result(view.instance_eval { binding })
      end
    end
  end
end
