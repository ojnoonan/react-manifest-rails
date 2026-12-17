require "set"
require "react_manifest/pipeline/sources"
require "react_manifest/pipeline/infer"

module ReactManifest
  module Pipeline
    # File-level linker graph. Each file exports the globals it defines and imports every free name it references
    # (any casing, scope-resolved). An edge A -> B exists when A imports a name B exports (a `typeof` name only if
    # something defines it), or A requires B by directive. Every ambiguity resolves to "keep": a name with several
    # definers pulls in all of them.
    class Graph
      attr_reader :files, :inferred_keep

      # +entries+: Sources.collect's result when the caller already has it. +lazy+: vendor globals the views and .js.erb
      # files already declare lazy (Infer.vendor_calls).
      def self.build(config, entries = nil, lazy: [])
        new(config, Sources.scan(config, entries), lazy: lazy)
      end

      # This graph with the contents of changed files swapped in, nil when Sources.rescan cannot say it is only that:
      # the definers, duplicates and cycles are shared, since a file's shape is all they read.
      def patch(entries)
        files = Sources.rescan(@files, entries) or return
        dup.tap { |graph| graph.instance_variable_set(:@files, files) }
      end

      def initialize(config, files, lazy: [])
        @config = config
        @files = files
        @lazy_hint = lazy.map(&:to_s)
        @inferred_keep = Infer.keep(files)
        @deps = {}
        @definers = Hash.new { |h, k| h[k] = [] }
        files.keys.sort.each do |path|
          file = files[path]
          # Patching a platform global (`window.fetch = ...`) does not make every fetch reader depend on the patch.
          patches = file.assigned.select { |name| Linker.platform_globals.include?(name) }
          (file.definitions - patches).each { |name| @definers[name] << path }
        end
        @definers.default_proc = nil
      end

      # True when no file was added, removed or changed in a way that alters edges, kinds or pins.
      def same_shape?(other)
        files.size == other.files.size && files.all? { |path, f| other.files[path]&.shape == f.shape }
      end

      # First writer by sorted path.
      def defined_in(name)
        @definers[name]&.first
      end

      # { name => [paths] } for every name more than one file defines.
      def duplicates
        @duplicates ||= @definers.select { |_, paths| paths.size > 1 }
      end

      # Strongly cyclic groups among app files, each rotated to start at its smallest path.
      def cycles
        @cycles ||= order(@files.select { |_, f| f.kind == :app }.keys.sort).last
      end

      def lazy_names = @config.lazy_vendor.map(&:to_s) | @lazy_hint

      def keep = @config.keep.map(&:to_s) | @inferred_keep.map(&:value)

      # Vendor files exporting a lazy name. closure never picks them; Pipeline.lazy_vendor serves them.
      def lazy_files
        @lazy_files ||= @files.select { |_, f| f.kind == :vendor && (f.definitions & lazy_names).any? }.keys
      end

      def lazy_path(name)
        lazy_files.find { |p| @files[p].definitions.include?(name) }
      end

      # Root names (and config.keep) that nothing defines.
      def unresolved(root_names)
        root_names.reject { |name| @definers.key?(name) }.uniq
      end

      # { vendor: [paths in load order], app: [paths, dependencies first] }
      def closure(root_names, keep: self.keep)
        picked = Set.new
        queue = @files.select { |_, f| f.pinned }.keys
        names = (root_names + keep).uniq
        loop do
          queue.concat(definers_of(names.shift)) until names.empty?
          path = queue.shift or break
          next if lazy_files.include?(path) || !picked.add?(path)

          file = @files[path]
          names.concat(file.usages, file.weak_imports)
          queue.concat(file.requires)
        end
        vendor, app = picked.partition { |p| @files[p].kind == :vendor }
        { vendor: order(vendor.sort).first, app: order(app.sort).first }
      end

      private

      # App files: all definers. Vendor files: the first, since two libraries exporting one global are alternatives.
      def definers_of(name)
        paths = @definers[name] || []
        app, vendor = paths.partition { |p| @files[p].kind == :app }
        app + vendor.first(1)
      end

      # Memoised: a shape fixes it, and every closure and ordering walks the same files again.
      def deps(path)
        @deps[path] ||= begin
          file = @files[path]
          names = file.usages + file.weak_imports
          (file.requires + names.flat_map { |n| @definers[n] || [] }).reject { |p| p == path }.uniq
        end
      end

      # Depth-first from each path in order; dependencies come out first, cycles are cut where they close.
      def order(paths)
        wanted = paths.to_set
        done = Set.new
        ordered = []
        cycles = []
        visit = lambda do |path, stack|
          if (at = stack.index(path))
            cycles << rotate(stack[at..])
            next
          end
          next unless done.add?(path)

          stack.push(path)
          deps(path).select { |d| wanted.include?(d) }.each { |d| visit.call(d, stack) }
          stack.pop
          ordered << path
        end
        paths.each { |p| visit.call(p, []) }
        [ordered, cycles.uniq]
      end

      def rotate(cycle)
        cycle.rotate(cycle.index(cycle.min))
      end
    end
  end
end

require "react_manifest/pipeline/linker" # Graph reads Linker.platform_globals; Linker builds on Graph
