require "json"
require "set"
require "fileutils"

module ReactManifest
  module Pipeline
    # A root is a component name a page renders. Static roots come from a regex over views and helpers;
    # dev roots are recorded at render time (tmp/react_manifest/roots.jsonl) and are advisory.
    module Roots
      CALL = /react_component\(?\s*["':]?([A-Z]\w*)/
      VIEW_EXT = "*.{erb,haml,slim}".freeze
      ALL_PAGES = "*".freeze
      RECORD_FILE = "roots.jsonl".freeze

      module_function

      # { page_key => [names] }. Page keys:
      #   "users#index"   app/views/users/index.html.erb
      #   "users#*"       a partial in app/views/users (rendered by any action of that controller or by others)
      #   "*"             layouts and helpers: every page
      def static(_config)
        root = Rails.root.to_s
        found = Hash.new { |h, k| h[k] = [] }
        Dir.glob(File.join(root, "app/views/**", VIEW_EXT)).each do |file|
          add(found, view_key(file.delete_prefix("#{root}/app/views/")), file)
        end
        Dir.glob(File.join(root, "app/helpers/**/*.rb")).each { |file| add(found, ALL_PAGES, file) }
        found.transform_values { |names| names.uniq.sort }.reject { |_, names| names.empty? }.sort.to_h
      end

      def view_key(relative)
        dir = File.dirname(relative)
        base = File.basename(relative).split(".").first
        return ALL_PAGES if dir == "layouts" || dir.start_with?("layouts/")

        base.start_with?("_") ? "#{dir}#*" : "#{dir}##{base}"
      end

      def add(found, key, file)
        names = File.read(file, encoding: "utf-8").scan(CALL).flatten
        found[key].concat(names) unless names.empty?
      rescue SystemCallError, Encoding::InvalidByteSequenceError, ArgumentError
        nil
      end

      def record_path(_config)
        File.join(Rails.root.to_s, "tmp/react_manifest", RECORD_FILE)
      end

      # Append one {page, names} line unless the same page already recorded these names.
      def record!(config, page_key, names)
        names = names.uniq.sort
        return if names.empty? || (names - recorded(config).fetch(page_key, [])).empty?

        FileUtils.mkdir_p(File.dirname(record_path(config)))
        File.open(record_path(config), "a") { |f| f.puts(JSON.generate("page" => page_key, "names" => names)) }
      end

      # { page_key => [names] }; unreadable lines are skipped.
      def recorded(config)
        path = record_path(config)
        return {} unless File.file?(path)

        pages = Hash.new { |h, k| h[k] = Set.new }
        File.foreach(path) do |line|
          row = JSON.parse(line)
          pages[row["page"]].merge(row["names"])
        rescue JSON::ParserError, TypeError
          next
        end
        pages.transform_values { |set| set.to_a.sort }
      end
    end
  end
end
