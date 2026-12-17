require "digest"
require "set"
require "react_manifest/symbol_extractor"
require "react_manifest/ast_extractor"
require "react_manifest/pipeline/vendor"
require "react_manifest/pipeline/tree"
require "react_manifest/pipeline/ledger"
require "react_manifest/pipeline/layout_files"

module ReactManifest
  module Pipeline
    # path        absolute, realpath
    # digest      SHA256 hex of file bytes
    # kind        :app | :vendor
    # definitions the file's exports: every top-level binding of any casing, plus globals it assigns
    #             (`window.X =`, `Object.assign(window, {X})`, ...). Vendor: its exported globals
    # usages      the file's imports: free identifier references of any casing, resolved by scope analysis,
    #             plus static `window.X` reads. Vendor: the globals it reads
    # weak_imports free names seen only under `typeof`: pulled in when some file defines them, never an error
    # hazards     [{"line", "kind"}] dynamic global access no analysis can follow (eval, `window[expr]` ...)
    # requires    absolute paths from //= require, require_tree, require_directory (app files only)
    # pinned      reachability must not drop it: side effects, no definitions, .js.erb;
    #             vendor with unknown exports
    # assigned    the definitions made only by assigning the global object (`window.X =`), never a binding
    SourceFile = Struct.new(:path, :digest, :kind, :definitions, :usages, :requires, :pinned, :weak_imports,
                            :hazards, :assigned, keyword_init: true) do
      def weak_imports = self[:weak_imports] || []
      def assigned = self[:assigned] || []
      def hazards = self[:hazards] || []

      # Everything the graph and the bundle split read; the digest (content) and the hazards are not part of it.
      def shape = [path, kind, definitions, usages, weak_imports, assigned, requires, pinned]
    end

    # A //= directive names a file that is not under any source or vendor root.
    class DirectiveError < StandardError; end

    # Every js/jsx/es6/js.erb file under config.source_roots, classified and analysed. Cached per path: a file whose
    # stat (mtime, ctime, size, inode) is unchanged is not even read; one whose stat moved is re-read and re-parsed
    # only if its digest changed.
    module Sources # rubocop:disable Metrics/ModuleLength
      SOURCE_EXT = /\.(?:js|jsx|es6)(?:\.erb)?\z/
      # A line that only an ES module may hold. app/javascript/*.js with one belongs to importmap or a JS bundler; the
      # same line under app/assets/javascripts, or in JSX, is a mistake and stays an error.
      MODULE_LINE = /^\s*(?:import(?:\s*["'{*]|\s+[\w$]+\s*(?:,|from\b))|export\s*(?:\*|\{[^}]*\}\s*from\b))/
      MODULE_FILE = %r{/app/javascript/.*\.js\z}
      VENDOR_MODULE = /(?:\A|[\s;}])(?:export\s*(?:[{*]|default\b)|import\s*["'{*\w])/
      LIBRARY_HINT = /define\.amd|typeof\s+exports|typeof\s+module|__webpack_require__/
      GENERATED_HEADER = "AUTO-GENERATED".freeze
      BUNDLED_REACT = File.expand_path("../vendor/react-source", __dir__)

      # [path, vendor_root?] => { sig:, digest:, analysis: } (analysis nil: a generated manifest, skipped).
      # [path, :react_rails] => { sig:, digest: }
      CACHE = {} # rubocop:disable Style/MutableConstant

      module_function

      # A source as every digest sees it: UTF-8 with invalid bytes dropped. Read a file any other way and its digest
      # differs from the graph's, so a bundle that names it can never be built.
      def read(path) = File.binread(path).force_encoding(Encoding::UTF_8).scrub("")

      # { path => SourceFile }
      def scan(config, entries = nil)
        root = File.realpath(Rails.root.to_s)
        served, entries = (entries || collect(config, root)).partition { |e| e[:served] }
        files = entries.to_h { |e| [e[:path], source_file(e)] }
        add_react_rails(files, served.flat_map { |e| e[:analysis][:definitions] })
        settle_ledger
        Directives.resolve_all(dirs(config.source_roots, root) + dirs(config.vendor_roots, root), files,
                               entries.to_h { |e| [e[:path], e[:analysis][:directives]] })
        files.sort.to_h
      end

      # Tell the Ledger what the last collect found, once the react-rails files are in the caches too.
      def settle_ledger
        keys, misses = @scanned
        return unless keys

        @scanned = nil
        Ledger.changed!(keys.merge(react_rails_files.map { |p| [p, :react_rails] }), misses)
      end

      # The files of an earlier scan with only the contents that changed re-read: same result as scan when no file
      # appeared or vanished and no changed file moved an edge or a pin (its shape). nil otherwise, and the caller
      # scans in full.
      def rescan(prev, entries)
        files = prev.dup
        changed = {}
        entries = entries.reject { |e| e[:served] }
        return unless entries.all? { |e| prev.key?(e[:path]) }

        entries.each do |e|
          next if prev[e[:path]].digest == e[:digest]

          changed[e[:path]] = e
          files[e[:path]] = source_file(e)
        end
        return unless prev.size - entries.size == (react_rails_files & prev.keys).size
        return unless changed.all? { |path, e| prev[path].shape == files[path].shape && !directives?(e) }

        files
      end

      # A changed file with //= lines needs the directive index, which only a full scan builds.
      def directives?(entry)
        entry[:analysis][:directives].any?
      end

      # --- discovery ------------------------------------------------------------------------------------------

      # One entry per file; :served marks those a layout already loads (LayoutFiles), which no bundle carries.
      def collect(config, root = File.realpath(Rails.root.to_s))
        Ledger.load!
        vendor_dirs = dirs(config.vendor_roots, root)
        source_dirs = dirs(config.source_roots, root)
        seen = {}
        keys = Set.new
        @misses = 0
        (vendor_dirs.map { |d| [d, true] } + source_dirs.map { |d| [d, false] }).each do |dir, vendor_root|
          Tree.files(dir).each do |file|
            next unless file.match?(SOURCE_EXT)
            next if !vendor_root && config.excluded_path?(file.delete_prefix(dir))

            path, stat = resolve(file)
            next unless path

            keys << [path, vendor_root]
            seen[path] ||= entry(path, vendor_root, stat)
          end
        end
        @scanned = [keys, @misses]
        entries = seen.values.compact
        served = LayoutFiles.find(root, source_dirs + vendor_dirs, entries)
        entries.each { |e| e[:served] = true if served.key?(e[:path]) || e[:analysis][:module] }
        served[:react_gem] ? with_sprockets_react(entries) : entries
      end

      # [realpath, stat] of a regular file, nil otherwise. The dirs are realpaths and Dir.glob's ** does not enter
      # symlinked directories, so only a symlinked file itself needs File.realpath.
      def resolve(file)
        st = File.lstat(file)
        return [file, st] if st.file?
        return unless st.symlink?

        path = File.realpath(file)
        st = File.stat(path)
        [path, st] if st.file?
      rescue SystemCallError
        nil
      end

      def stat_sig(stat)
        mtime = stat.mtime
        ctime = stat.ctime
        [mtime.to_i, mtime.nsec, ctime.to_i, ctime.nsec, stat.size, stat.ino]
      end

      def dirs(list, root)
        list.map { |d| File.join(root, d.to_s) }.select { |d| File.directory?(d) }.map { |d| File.realpath(d) }
      end

      # nil for legacy generated manifests, which native mode replaces.
      def entry(path, vendor_root, stat)
        key = [path, vendor_root]
        sig = stat_sig(stat) # taken before the read: a write in between shows up as a changed stat next scan
        hit = CACHE[key]
        unless hit && hit[:sig] == sig
          @misses = (@misses || 0) + 1
          content = read(path)
          digest = Digest::SHA256.hexdigest(content)
          analysis = if content.lines.first(2).any? { |l| l.include?(GENERATED_HEADER) } then nil
                     elsif hit && hit[:digest] == digest then hit[:analysis]
                     else analyse(path, content, digest, vendor_root)
                     end
          hit = CACHE[key] = { sig: sig, digest: digest, analysis: analysis }
        end
        { path: path, digest: hit[:digest], analysis: hit[:analysis] } if hit[:analysis]
      end

      # --- analysis -------------------------------------------------------------------------------------------

      def analyse(path, content, digest, vendor_root)
        manifest = vendor_manifest(path, content, digest, vendor_root)
        # wrapper nil: it does not parse as a script (`bin/importmap pin` saves ES modules in vendor/javascript)
        if manifest
          return vendor_analysis(manifest).merge(module: manifest.wrapper.nil? && content.match?(VENDOR_MODULE))
        end

        app_analysis(path, content).merge(module: path.match?(MODULE_FILE) && content.match?(MODULE_LINE))
      end

      def vendor_manifest(path, content, digest, vendor_root)
        return Vendor.analyze(path, content: content, digest: digest) if vendor_root
        return unless content.match?(LIBRARY_HINT) && !path.match?(/\.erb\z/)

        manifest = Vendor.analyze(path, content: content, digest: digest)
        manifest if Vendor.library?(manifest)
      end

      # A vendor file with no detectable global cannot be judged by usage, so it is always kept.
      def vendor_analysis(manifest)
        { kind: :vendor, definitions: manifest.exports, usages: manifest.externals.values.uniq, directives: [],
          pinned: manifest.exports.empty? }
      end

      def app_analysis(path, content)
        erb = path.match?(/\.erb\z/)
        # ERB tags become a `0`, which parses wherever the tag sat inside a string or an expression. An ERB file is
        # always pinned and its edit list is not valid for the rendered text, so neither is taken from the analysis.
        source = erb ? content.gsub(/<%.*?%>/m, "0") : content
        ast = analyze_ast(source, path, fuse: !erb)
        if ast && ast["success"]
          pinned = erb || ast["pinned"] || (ast["definitions"].empty? && !ast["empty"])
          { kind: :app, definitions: ast["definitions"], usages: ast["usages"], weak_imports: ast["weak_imports"],
            assigned: ast["assigned"], hazards: ast["hazards"],
            directives: Directives.parse(content), pinned: pinned, code: ast["code"] }
        else
          defs = SymbolExtractor.regex_extract_definitions(source)
          { kind: :app, definitions: defs, usages: SymbolExtractor.regex_extract_usages(source) - defs,
            directives: Directives.parse(content), pinned: true }
        end
      end

      # One acorn parse for the analysis and, when +fuse+, the transformed code as well.
      def analyze_ast(source, path, fuse:)
        return unless SymbolExtractor.ast_engine_available?

        fuse ? AstExtractor.process_source(source, path) : AstExtractor.analyze_source(source)
      end

      # The transformed code the analysis parse produced for exactly this digest, once; nil otherwise.
      def take_code(path, digest)
        hit = CACHE[[path, false]]
        hit[:analysis].delete(:code) if hit && hit[:digest] == digest && hit[:analysis]
      end

      def source_file(entry)
        a = entry[:analysis]
        SourceFile.new(path: entry[:path], digest: entry[:digest], kind: a[:kind], definitions: a[:definitions],
                       usages: a[:usages], weak_imports: a[:weak_imports], assigned: a[:assigned],
                       hazards: a[:hazards], requires: [], pinned: a[:pinned])
      end

      # --- React ----------------------------------------------------------------------------------------------

      # `//= require react` in application.js already puts the react-rails gem's React on the page. A second copy has
      # its own contexts and hooks, so neither that file nor the app's own react.js is bundled as well.
      def with_sprockets_react(entries)
        react = react_rails_files.map do |path|
          digest = react_rails_digest(path)
          { path: path, digest: digest, analysis: vendor_analysis(Vendor.analyze(path, digest: digest)), served: true }
        end
        names = react.flat_map { |e| e[:analysis][:definitions] }
        entries.each do |e|
          e[:served] = true if e[:analysis][:kind] == :vendor && (e[:analysis][:definitions] & names).any?
        end
        entries + react
      end

      # React is added only for globals no other vendor file already provides, so the app's own react.js wins; then the
      # loaded react-rails gem's, then the 18.2.0 build this gem ships (MIT, vendor/react-source/LICENSE.react-rails).
      def add_react_rails(files, served_names = [])
        provided = served_names + files.values.select { |f| f.kind == :vendor }.flat_map(&:definitions)
        react_rails_files.each do |path|
          next if files.key?(path)

          manifest = Vendor.analyze(path, digest: react_rails_digest(path))
          next if (manifest.exports & provided).any?

          pinned = manifest.exports.empty?
          files[path] = SourceFile.new(path: path, digest: manifest.digest, kind: :vendor,
                                       definitions: manifest.exports, usages: manifest.externals.values.uniq,
                                       requires: [], pinned: pinned)
        end
      end

      def react_rails_digest(path)
        sig = stat_sig(File.stat(path))
        hit = CACHE[[path, :react_rails]]
        return hit[:digest] if hit && hit[:sig] == sig

        digest = Digest::SHA256.hexdigest(read(path))
        (CACHE[[path, :react_rails]] = { sig: sig, digest: digest })[:digest]
      end

      # react_ujs is never read: the native runtime replaces it. Never a glob of installed gems: the loaded one or ours.
      def react_rails_files
        flavour = defined?(Rails.env) && ReactManifest::Pipeline.frozen_tree? ? "production" : "development"
        dir = react_rails_dir&.then { |d| File.join(d, "lib/assets/react-source") }
        dir = BUNDLED_REACT unless dir && File.directory?(dir)
        [File.join(dir, flavour, "react.js")].select { |f| File.file?(f) }.map { |f| File.realpath(f) }
      end

      def react_rails_dir
        Gem.loaded_specs["react-rails"]&.full_gem_path
      end

      # //= require, require_tree and require_directory lines in a file's leading comment block become graph edges.
      module Directives
        LINE = %r{\A\s*(?://|\*|/\*)=\s*(require_tree|require_directory|require)\s+(\S.*?)\s*\z}
        STEM_EXT = /(?:\.(?:js|jsx|es6|erb))+\z/
        Index = Struct.new(:dirs, :files, :by_stem)

        module_function

        # [[kind, spec]] in file order.
        def parse(content)
          found = []
          content.each_line do |line|
            stripped = line.strip
            break unless stripped.empty? || stripped.start_with?("//", "/*", "*") || stripped.end_with?("*/")

            match = LINE.match(line)
            found << [match[1], match[2].delete("\"'")] if match
          end
          found
        end

        # Sets SourceFile#requires on every file that has directives.
        def resolve_all(dirs, files, directives)
          return if directives.each_value.all?(&:empty?)

          by_stem = Hash.new { |h, k| h[k] = [] }
          files.each_key { |p| by_stem[stem(p)] << p }
          index = Index.new(dirs, files, by_stem)
          files.each do |path, file|
            list = directives[path]
            next if list.nil? || list.empty?

            file.requires = list.flat_map do |kind, spec|
              resolve(kind, spec, path, index) ||
                missing(path, spec, index, comment_only: file.definitions.empty? && !file.pinned)
            end.uniq
          end
        end

        def stem(path_or_spec)
          path_or_spec.sub(STEM_EXT, "")
        end

        # Array of absolute paths, or nil when nothing matches. ./ and ../ are relative to the file, the rest to roots.
        def resolve(kind, spec, from, index)
          roots = relative?(spec) ? [File.dirname(from)] : index.dirs
          bases = roots.map { |d| File.expand_path(spec, d) }
          bases.each do |base|
            found = case kind
                    when "require_tree" then index.files.keys.select { |p| p.start_with?("#{base}/") }.sort
                    when "require_directory" then index.files.keys.select { |p| File.dirname(p) == base }.sort
                    else index.by_stem[stem(base)].sort + index.by_stem[File.join(base, "index")].sort
                    end
            return found if !found.empty? || (kind != "require" && File.directory?(base))
          end
          nil
        end

        def relative?(spec)
          spec.start_with?("./", "../") || [".", ".."].include?(spec)
        end

        # A manifest with no code of its own (a legacy application.js) may name gem assets we do not own, and so may
        # any file while Sprockets is loaded.
        def missing(path, spec, index, comment_only:)
          if comment_only || defined?(::Sprockets)
            why = comment_only ? "file has no code" : "left to Sprockets"
            Rails.logger.warn("[ReactManifest] #{path}: //= require #{spec} not found, ignored (#{why})")
            return []
          end

          raise DirectiveError, "#{path} requires #{spec} but no such file exists under #{index.dirs.join(', ')}"
        end
      end
    end
  end
end
