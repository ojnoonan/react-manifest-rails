module ReactManifest
  module Pipeline
    # Zero-config inference. Each rule only widens what ships or names something the app already declares, so a wrong
    # guess costs bytes, never a broken page. `rake react_manifest:link` prints each decision with its reason.
    # Explicit config always adds to an inference. The app shell is never inferred: `shell_candidates` only suggests.
    module Infer
      Note = Struct.new(:setting, :value, :why) do
        def to_s = "#{setting} = #{value}  (#{why})"
      end

      # react_vendor_tag "Babel" / react_vendor_path('XLSX'): the call site is the declaration.
      VENDOR_CALL = /react_vendor_(?:tag|path)\s*\(?\s*(?::|["'])(\w+)/
      # Page-visit libraries nothing reads by name, but whose load side effect (Turbolinks.start) the runtime relies on.
      PAGE_LIBS = %w[Turbolinks Turbo].freeze
      ERB_TAG = /<%[-=]?(.*?)-?%>/m
      HTML_COMMENT = /<!--.*?-->/m
      RUBY_COMMENT = /(?:\A|\s)#(?!\{).*$/
      DECLARATION = /^(?:export\s+)?(?:const|let|var|function|class)\s/

      module_function

      def view_files(root)
        Dir.glob(File.join(root, "app/{views,helpers}/**/*.{erb,haml,slim,rb}"))
      end

      def erb_files(config, root)
        config.source_roots.flat_map { |dir| Dir.glob(File.join(root, dir, "**/*.js.erb")) }
      end

      # { "Babel" => "app/views/layouts/x.erb" } for the react_vendor_tag/path calls in these files (views, helpers,
      # .js.erb sources); calls in comments do not count.
      def vendor_calls(root, files)
        files.each_with_object({}) do |file, found|
          ruby_code(file).scan(VENDOR_CALL).flatten.each { |name| found[name] ||= file.delete_prefix("#{root}/") }
        rescue SystemCallError, ArgumentError
          next
        end
      end

      def keep(files)
        names = files.values.select { |f| f.kind == :vendor }.flat_map(&:definitions) & PAGE_LIBS
        why = "page-visit library: the runtime needs its load side effect, nothing reads it by name"
        names.map { |n| Note.new("keep", n, why) }
      end

      # Component names no view renders whose own declaration reads `children` and renders a `.Provider`: what an app
      # shell looks like. Only `rake react_manifest:link` uses it, to suggest config.app_shell when exactly one is left.
      def shell_candidates(graph, rendered)
        graph.files.values.select { |f| f.kind == :app }.flat_map do |file|
          bodies = declarations(js_code(file.path))
          file.definitions.select do |name|
            next false if rendered.include?(name) || !name.match?(/\A[A-Z]/) || graph.defined_in(name) != file.path

            body = bodies[name]
            body&.match?(/\bchildren\b/) && body.match?(/\.Provider\b/)
          end
        end
      end

      # { name => text from its first declaration to the next one }: one pass, not one search per name.
      def declarations(source)
        source.split(/(?=#{DECLARATION})/).each_with_object({}) do |part, bodies|
          name = part[/\A#{DECLARATION}([\w$]+)/, 1]
          bodies[name] ||= part if name
        end
      end

      # The Ruby of a view, helper or .js.erb with its comments removed (ERB, HTML and Ruby ones).
      def ruby_code(file)
        text = File.read(file, encoding: "utf-8")
        return text.gsub(RUBY_COMMENT, "") unless file.end_with?(".erb")

        text.gsub(HTML_COMMENT, "").scan(ERB_TAG).flatten.join("\n").gsub(RUBY_COMMENT, "")
      end

      def js_code(path)
        Sources.read(path).gsub(%r{/\*.*?\*/}m, "").gsub(%r{(?<!:)//[^\n]*}, "")
      rescue SystemCallError, ArgumentError
        ""
      end
    end
  end
end
