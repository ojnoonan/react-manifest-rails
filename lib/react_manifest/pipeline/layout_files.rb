require "react_manifest/pipeline/infer"
require "react_manifest/pipeline/tree"

module ReactManifest
  module Pipeline
    # Source files the app's own layouts already put on the page: through Sprockets (`javascript_include_tag
    # "application"`, for active_scaffold or jQuery plugins) or a plain <script src="/vendor/react.js">. Shipping one
    # again in a bundle runs its side effects twice, and a top-level `const` in it makes the second copy a SyntaxError
    # that takes the whole chunk down. So the bundles leave out:
    # - what a layout with react_bundle_tag loads: a script's file, or a Sprockets file and everything it requires. A
    #   layout without that tag lacks those names, as it did before;
    # - any other file a view names in javascript_include_tag, and the side-effect files it requires;
    # - what importmap-rails pins out of app/javascript.
    # Deleting the tag (or the //= require) hands the file to the pipeline.
    # `//= require react` names the react-rails gem's file, which no root holds: it comes back as the key :react_gem.
    module LayoutFiles
      INCLUDE_TAG = /javascript_include_tag\s*\(?\s*((?:(?:["'][^"'\n]+["']|:\w+)(?!\s*(?::|=>))\s*,?\s*)+)/
      SCRIPT_TAG = %r{\bscript\b[^>]*?\bsrc["']?\s*(?:=>?|:)\s*["'](/[^"'\s?]+\.js)}
      ERB_COMMENT = /<%#.*?%>/m
      VIEW = /\.(?:erb|haml|slim|rb)\z/

      TAGS = {} # rubocop:disable Style/MutableConstant -- view path => [mtime, size, names, react layout?]

      module_function

      # Paths among +entries+ (Sources.collect's), as a Hash for lookup.
      def find(root, dirs, entries)
        views = %w[app/views app/helpers].flat_map { |d| Tree.files(File.join(root, d)) }.grep(VIEW).map { |f| tags(f) }
        react = views.select(&:last).flat_map(&:first).uniq
        static, logical = (react | views.flat_map(&:first)).partition { |name| name.start_with?("/") }
        served = (static & react).to_h { |src| [File.join(root, "public", src), true] }
        files = entries.to_h { |e| [e[:path], e[:analysis]] }
        dirs = dirs.reject { |d| d.start_with?("#{root}/public/") } # Sprockets does not look there
        sprockets_files(logical, react, dirs, files, served)
        importmap_files(root, files, served)
        served
      end

      # What config/importmap.rb pins out of app/javascript the browser loads as a module.
      def importmap_files(root, files, served)
        map = Rails.application.importmap if defined?(::Importmap) && Rails.application.respond_to?(:importmap)
        return unless map

        base = "#{root}/app/javascript/"
        pins = map.packages.values.map { |pin| "#{base}#{pin.path}" }
        trees = map.directories.values.map { |tree| "#{File.join(root, tree.dir.to_s)}/" }
        files.each_key do |path|
          next unless path.end_with?(".js") && path.start_with?(base)

          served[path] = true if pins.include?(path) || path.start_with?(*trees)
        end
      end

      def sprockets_files(names, react, dirs, files, served)
        return if names.empty? || !defined?(::Sprockets)

        by_stem = files.keys.group_by { |path| Sources::Directives.stem(path) }
        by_stem.default = [].freeze
        index = Sources::Directives::Index.new(dirs, files, by_stem)
        names.each do |name|
          own = Sources::Directives.resolve("require", name, dirs.first, index) || []
          closure(own, index).each do |path|
            served[path] = true if own.include?(path) || react.include?(name) || files[path][:pinned]
            served[:react_gem] = true if react.include?(name) && gem_react?(path, index)
          end
        end
      end

      def gem_react?(path, index)
        Gem.loaded_specs.key?("react-rails") && index.files[path][:directives].include?(%w[require react]) &&
          !Sources::Directives.resolve("require", "react", path, index)
      end

      def closure(paths, index)
        seen = {}
        queue = paths.dup
        while (path = queue.shift)
          next if seen[path]

          seen[path] = true
          index.files[path][:directives].each do |kind, spec|
            queue.concat(Sources::Directives.resolve(kind, spec, path, index) || [])
          end
        end
        seen.keys
      end

      # [names and /paths of the scripts a view loads, is it a layout with react_bundle_tag?]
      def tags(file)
        stat = File.stat(file)
        hit = TAGS[file]
        return hit.last(2) if hit && hit[0] == stat.mtime && hit[1] == stat.size

        code = Infer.ruby_code(file)
        html = File.read(file, encoding: "utf-8").gsub(Infer::HTML_COMMENT, "").gsub(ERB_COMMENT, "")
        names = code.scan(INCLUDE_TAG).flatten.flat_map { |list| list.scan(/["']([^"'#]+)["']|:(\w+)/) }.flatten.compact
        names = names.grep_v(/\Ahttps?:/).map { |n| n.delete_suffix(".js") }
        names = names.map { |n| n.start_with?("/") ? "#{n}.js" : n }
        react = file.include?("/app/views/layouts/") && code.include?("react_bundle_tag")
        (TAGS[file] = [stat.mtime, stat.size, names | html.scan(SCRIPT_TAG).flatten, react]).last(2)
      rescue SystemCallError, ArgumentError
        [[], false]
      end
    end
  end
end
