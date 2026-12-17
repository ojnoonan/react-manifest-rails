require "digest"
require "json"
require "zlib"

module ReactManifest
  module Pipeline
    Bundle = Struct.new(:name, :files, :digest, keyword_init: true) do
      def file_name = "#{name}-#{digest}.js"
      def url = "#{Bundler::PREFIX}#{file_name}"
    end

    # Splits a request's root names into content-addressed chunks. Pure data: it never transforms anything;
    # Pipeline builds the bytes from the Store when a URL is fetched.
    #
    # Every file gets a signature, the set of known pages whose closure holds it. Files are ordered
    # widest signature first (a file's dependencies always have a signature at least as wide, so this is still
    # dependencies first) and each run of equal signature is cut into chunks of about +target+ bytes. Cuts land
    # where a hash of the file's path says so, never on content or exact size, so an edit refetches one chunk and
    # not the whole run. Contiguous slices of one dependency order cannot depend on each other cyclically.
    #
    #   vendor   the closure's vendor files (react, UMDs ...)
    #   runtime  mount.js, after the vendor chunks
    #   shared   app chunks every known page uses
    #   group    app chunks used by some pages
    #   page     app chunks used by one page, plus whatever a request needs that no known page has (dev edits)
    #   heal     the name map of the self-healing runtime (one for the whole graph), and heal-<id>, one app file,
    #            built when a missed name asks for it (see runtime/heal.js)
    class Bundler
      PREFIX = "/rm-assets/".freeze
      RUNTIME = File.expand_path("../runtime/mount.js", __dir__)
      HEAL = File.expand_path("../runtime/heal.js", __dir__)
      # Chunk size in source bytes. Smaller chunks refetch less after a deploy and cost more requests.
      TARGET = 256 * 1024
      # The mount runtime renders with these, and a page of pure JSX never names React: a root of every page.
      RUNTIME_GLOBALS = %w[React ReactDOM].freeze
      RuntimeFile = Struct.new(:path, :digest) # all a bundle reads of a file
      TrimmedFile = Struct.new(:path, :digest, :code) # a vendor file shipped as VendorShaker trimmed it
      Chunk = Struct.new(:name, :paths, :kind)

      # pages: { "users#index" => ["UsersIndex", ...] } (static + recorded roots)
      # target: chunk size in source bytes, 0 for one chunk per signature, 1 for one file per bundle.
      # salt: whatever else changes a bundle's bytes (backend id, development), root: the app root.
      # erb_digest: digest of what a .js.erb file renders to (its raw digest does not move when ENV or a helper does).
      def initialize(graph, pages, salt:, root:, target: TARGET, extra_roots: [], trims: {}, erb_digest: nil) # rubocop:disable Metrics/ParameterLists
        @graph = graph
        @trims = trims
        @pages = pages
        @target = target
        @salt = salt
        @root = root.to_s
        @extra_roots = extra_roots
        @erb_digest = erb_digest
        @memo = {}
        @closures = {}
        @erb_digests = {}
      end

      # Reuse what +other+ computed for a graph of the same shape and pages (Graph#same_shape?): the chunk plan
      # and the page closures hold paths only, so a content-only edit leaves them valid.
      def inherit(other)
        return unless other.target == @target

        @plan = other.plan
        @closures = other.closures
        @file_ids = other.file_ids
      end

      attr_reader :target

      # No names is a page without components: it still gets React, the runtime and the pinned (side effect) files, as
      # ux_shared was on every page. A visit from it to a page with components finds them there.
      def bundles_for(names, loaded: [])
        names = names.map(&:to_s).uniq.sort
        done = loaded.flat_map { |b| b.files.map(&:path) }.to_set
        (@memo[names] ||= build(names)).filter_map do |bundle|
          files = bundle.files.reject { |f| done.include?(f.path) }
          next if files.empty?

          files.size == bundle.files.size ? bundle : bundle_of(bundle.name, files)
        end
      end

      # The bundle of this graph called name-digest, nil when it has none. A process that rendered no page (a second
      # Puma worker, another pod) builds what a URL names from here.
      def find(name, digest)
        return heal_chunk(name.delete_prefix("heal-"), digest) if name.start_with?("heal-")
        return heal_bundle if name == "heal" && digest == graph_digest

        lazy = @graph.lazy_names.filter_map { |n| lazy_bundle(n) }
        known = @pages.values.flat_map { |names| bundles_for(names) } + lazy
        known.find { |b| b.name == name && b.digest == digest }
      end

      # True when +names+ is one of the known pages' own root lists, so every bundle for it is one find can build.
      def page?(names)
        @page_names ||= @pages.values.to_set { |n| n.map(&:to_s).uniq.sort }
        @page_names.include?(names.map(&:to_s).uniq.sort)
      end

      # True when find can build this bundle by its URL.
      def known?(bundle)
        @known ||= (@pages.values.flat_map { |n| bundles_for(n) } +
                    @graph.lazy_names.filter_map { |n| lazy_bundle(n) }).to_set(&:file_name)
        @known.include?(bundle.file_name)
      end

      # The whole file of a config.lazy_vendor global as a bundle of its own, nil when no vendor file exports it.
      def lazy_bundle(name)
        path = @graph.lazy_path(name) or return
        @lazy ||= {}
        @lazy[name] ||= begin
          file = TrimmedFile.new(path, @graph.files.fetch(path).digest, Sources.read(path))
          bundle_of(File.basename(path, ".js").gsub(/[^A-Za-z0-9_.-]/, "_"), [file])
        end
      end

      # One digest for everything the graph holds (every app and vendor file, the runtimes, the salt, the page list).
      # Identical on every page and every server of one deploy, and different whenever any file or the set of
      # roots a page names changes (that moves files between chunks): Turbolinks tracks it to
      # reload a tab that would otherwise mix old and new chunks. It also keys the heal map and heal chunks.
      def graph_digest
        @graph_digest ||= begin
          files = @graph.files.values.map { |f| "#{ref(f.path)}\0#{f.digest}" }.sort
          runtimes = [runtime_file.digest, Digest::SHA256.file(HEAL).hexdigest]
          Digest::SHA256.hexdigest((@salt + runtimes + files + [JSON.generate(@pages.sort)]).join("\n"))[0, 16]
        end
      end

      # A short stable id for a file, the same on every machine (a path outside the app root keeps its last 3 parts).
      def file_id(path)
        (@file_ids ||= {})[path] ||= Digest::SHA1.hexdigest(ref(path))[0, 10]
      end

      # { file id => [names] } of the app files that define a global and that a page does not carry anyway (pinned
      # files are in every closure). The first definer of a name owns it. Every global, not just components and hooks:
      # a healed file reads the helpers and constants of its own closure the same way.
      def heal_map
        @heal_map ||= @graph.files.each_value.with_object({}) do |file, map|
          next if file.kind != :app || file.pinned

          names = file.definitions.select { |n| @graph.defined_in(n) == file.path }
          map[file_id(file.path)] = names.sort if names.any?
        end.sort.to_h
      end

      # A lazy vendor file is a whole library served as it is, outside every closure: it lists nothing.
      def lazy?(bundle)
        bundle.files.all? { |f| @graph.lazy_files.include?(f.path) }
      end

      # The name map and the runtime that reads it, as one small asset.
      def heal_bundle
        @heal_bundle ||= Bundle.new(name: "heal", files: [TrimmedFile.new(HEAL, graph_digest, heal_source)],
                                    digest: graph_digest)
      end

      def heal_source
        data = { u: "#{PREFIX}heal-%-#{graph_digest}.js", f: heal_map }
        "window.__rmH=#{JSON.generate(data)};\n#{File.read(HEAL, encoding: 'utf-8')}"
      end

      # The one file. What it needs at load time is healed the same way (its own reads hit the accessors), so a chunk
      # never drags in the closure, which in this app is most of the code. nil for an id the map does not hold or a
      # digest of another graph.
      def heal_chunk(id, digest)
        return unless digest == graph_digest && heal_map.key?(id)

        path = @graph.files.each_key.find { |p| file_id(p) == id }
        Bundle.new(name: "heal-#{id}", files: files_of([path]), digest: graph_digest)
      end

      # [Chunk] of every known page, vendor first, each in load order.
      def plan
        @plan ||= begin
          sig = Hash.new { |h, p| h[p] = [] }
          @pages.each { |key, names| closure(names).values.flatten.each { |path| sig[path] << key } }
          all = closure(@pages.values.flatten.uniq)
          %i[vendor app].flat_map do |kind|
            runs = all[kind].each_with_index.sort_by { |path, i| [-sig[path].size, sig[path], i] }.map(&:first)
            runs.slice_when { |a, b| sig[a] != sig[b] }.flat_map do |run|
              cut(run).map { |paths| Chunk.new(chunk_name(kind, sig[run.first]), paths, kind) }
            end
          end
        end
      end

      protected

      attr_reader :closures, :file_ids

      private

      def chunk_name(kind, pages)
        return "vendor" if kind == :vendor

        return "shared" if pages.size == @pages.size

        pages.size == 1 ? "page" : "group"
      end

      def cut(run)
        return [run] if @target.zero?

        taken = 0
        run.slice_after do |path|
          weight = weight_of(path)
          taken += weight
          hit = taken >= 2 * @target || cut_after?(path, weight)
          taken = 0 if hit
          hit
        end.to_a
      end

      def cut_after?(path, weight)
        Zlib.crc32(path.delete_prefix(@root)) % 1000 < 1000 * [weight.fdiv(@target), 1].min
      end

      # Source size rounded to a power of two: a small edit does not move a cut.
      def weight_of(path)
        2**Math.log2([File.size(path), 1].max).round
      rescue SystemCallError
        1
      end

      def build(names)
        needed = closure(names)
        vendor = assemble(:vendor, needed[:vendor]) << bundle_of("runtime", [runtime_file])
        vendor + assemble(:app, needed[:app])
      end

      # The plan's chunks this request needs, in plan order. A chunk that is only partly needed (a request that is not
      # a known page) ships as an ad-hoc bundle at its own position, which keeps dependencies first; files no known
      # page has come last.
      def assemble(kind, paths)
        have = paths.to_set
        adhoc = kind == :vendor ? "vendor" : "page"
        return paths.map { |p| bundle_of(adhoc, [p]) } if @target == 1

        known = plan.select { |c| c.kind == kind }
        parts = known.filter_map do |chunk|
          mine = chunk.paths.select { |p| have.include?(p) }
          next if mine.empty?

          mine.size == chunk.paths.size ? [chunk.name, mine, false] : [adhoc, mine, true]
        end
        extra = paths - known.flat_map(&:paths)
        parts << [adhoc, extra, true] if extra.any?
        merge_adhoc(parts).map { |name, files| bundle_of(name, files) }
      end

      # Neighbouring ad-hoc parts become one bundle.
      def merge_adhoc(parts)
        parts.slice_when { |a, b| !(a[2] && b[2]) }.map do |run|
          run.first[2] ? [run.first[0], run.flat_map { |part| part[1] }] : run.first.first(2)
        end
      end

      # The app shell is a root of every page. react_ujs never ships: the runtime replaces it, after React.
      def closure(names)
        key = names.map(&:to_s).uniq.sort
        @closures[key] ||= closure_of(names)
      end

      def closure_of(names, extra: @extra_roots)
        closure = @graph.closure(names + extra + RUNTIME_GLOBALS)
        closure.merge(vendor: closure[:vendor].reject { |p| File.basename(p) == "react_ujs.js" })
      end

      def runtime_file
        @runtime_file ||= RuntimeFile.new(RUNTIME, Digest::SHA256.file(RUNTIME).hexdigest)
      end

      def bundle_of(name, items)
        files = files_of(items)
        return if files.empty?

        Bundle.new(name: name, files: files, digest: digest(files))
      end

      def files_of(items)
        items.map { |f| f.is_a?(String) ? @trims[f] || @graph.files.fetch(f) : f }
      end

      def digest(files)
        parts = @salt + files.map { |f| "#{ref(f.path)}\0#{file_digest(f)}" }
        Digest::SHA256.hexdigest(parts.join("\n"))[0, 16]
      end

      def file_digest(file)
        return file.digest unless @erb_digest && file.path.end_with?(".erb")

        @erb_digests[file.path] ||= @erb_digest.call(file.path)
      end

      def ref(path)
        path.start_with?("#{@root}/") ? path.delete_prefix("#{@root}/") : path.split("/").last(3).join("/")
      end
    end
  end
end
