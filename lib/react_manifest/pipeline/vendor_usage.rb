require "set"
require "react_manifest/ast_extractor"
require "react_manifest/pipeline/vendor"
require "react_manifest/pipeline/sources"

module ReactManifest
  module Pipeline
    # Which members of a vendor namespace the whole app reads. Anything that is not a static read
    # (NS.X, NS["X"], const { X, Y: Z } = NS) makes the answer "unknown", with the first offending file:line.
    module VendorUsage
      module_function

      DYNAMIC_REASON = "dynamic use of %s (computed, spread, rest, alias or bare value)".freeze

      # [Array<String>, nil] or [nil, "why trimming is off"]. Whole app, never per page. The files a layout already
      # loads are outside the graph but still read the namespace.
      def members(graph, global, own, config)
        members = Set.new(graph.keep)
        served = Sources.collect(config).select { |e| e[:served] }
        readers = graph.files.values.map { |f| [f.path, f.digest, f.kind] } +
                  served.map { |e| [e[:path], e[:digest], e[:analysis][:kind]] }
        readers.each do |path, digest, kind|
          next if path == own.path

          rel = relative(path)
          content = read(path) or return [nil, "#{rel}: unreadable, #{global} use unknown"]
          next unless content.match?(word(global))
          return [nil, "#{rel}:#{locate(content, global)}: another vendor file reads #{global}"] if kind == :vendor

          usage = usage_of(digest, content, global)
          return [nil, "#{rel}:#{usage[:line]}: #{usage[:problem]}"] if usage[:problem]

          members.merge(usage[:members])
        end
        from_views = view_members(global)
        return [nil, from_views] if from_views.is_a?(String)

        [(members | from_views).to_a.sort, nil]
      end

      def read(path)
        Vendor.read(path)
      rescue SystemCallError
        nil
      end

      USAGE = {} # rubocop:disable Style/MutableConstant -- [file digest, global] => usage, one parse per file change

      def usage_of(digest, content, global)
        USAGE[[digest, global]] ||= begin
          usage = AstExtractor.member_usage(content, global)
          problem =
            if !usage["success"] then "file does not parse, namespace use unknown"
            elsif usage["dynamic"].positive? || usage["aliases"].positive? then DYNAMIC_REASON % global
            elsif content.match?(/["'`]\s*#{Regexp.escape(global)}\s*["'`]/) then "#{global} named in a string"
            end
          { members: usage["members"] || [], problem: problem, line: problem ? locate(content, global) : nil }
        end
      end

      def static_reads(global)
        n = Regexp.escape(global)
        [/\b#{n}\s*\.\s*[\w$]+/, /\b#{n}\s*\[\s*(["'])[^"'\n]*\1\s*\]/,
         /\}\s*=\s*(?:window\.|globalThis\.|self\.)?#{n}\b/]
      end

      # 1-based line of the first mention that is not a plain static read; the first mention when all are.
      def locate(content, global)
        lines = content.lines
        reads = static_reads(global)
        idx = lines.index { |l| reads.inject(l) { |s, re| s.gsub(re, "") }.match?(word(global)) } ||
              lines.index { |l| l.match?(word(global)) } || 0
        idx + 1
      end

      def word(global) = /\b#{Regexp.escape(global)}\b/

      COMMENTS = /<%#.*?%>|<!--.*?-->/m
      VIEW_GLOB = "app/views/**/*".freeze

      # Set of members views read statically, or a String reason when a view uses the namespace any other way.
      def view_members(global)
        members = Set.new
        Dir.glob(File.join(Rails.root.to_s, VIEW_GLOB)).each do |path|
          next unless File.file?(path)

          text = File.binread(path).force_encoding(Encoding::UTF_8).scrub("").gsub(COMMENTS, "")
          next unless text.match?(word(global))

          found = static_members(text, global)
          unless found
            return "#{relative(path)}:#{locate(text,
                                               global)}: view uses #{global} other than as static member reads"
          end

          members.merge(found)
        end
        members
      end

      # Members read statically in +text+, or nil when it also uses the namespace any other way.
      def static_members(text, global)
        n = Regexp.escape(global)
        found = text.scan(/\b#{n}\s*\.\s*([\w$]+)/).flatten + text.scan(/\b#{n}\s*\[\s*["']([^"'\n]+)["']\s*\]/).flatten
        patterns = text.scan(/\{([^{}]*)\}\s*=\s*(?:window\.|globalThis\.|self\.)?#{n}\b/).flatten
        return if patterns.any? { |pattern| pattern.include?("...") }

        found += patterns.flat_map { |pattern| pattern.split(",").map { |part| part.split(":").first.strip } }
        rest = static_reads(global).inject(text) { |s, re| s.gsub(re, "") }
        return if rest.match?(word(global)) || text.match?(/["'`]\s*#{n}\s*["'`]/)

        found.reject(&:empty?)
      end

      def relative(path)
        root = File.realpath(Rails.root.to_s)
        path.delete_prefix("#{root}/").delete_prefix("#{Rails.root}/")
      rescue SystemCallError
        path
      end
    end
  end
end
