require "react_manifest/ast_extractor"

module ReactManifest
  # Source -> browser-ready classic script (JSX lowered, top-level lexical bindings turned
  # into var so a file can be re-evaluated), in process. See docs/adr/0001-pipeline.md.
  module Transform
    Result = Struct.new(:code, keyword_init: true)

    class Error < StandardError
      attr_reader :path, :line, :column, :reason

      def initialize(message, path: nil, line: nil, column: nil)
        @path = path
        @line = line
        @column = column
        @reason = message.sub(/\s*\(\d+:\d+\)\z/, "") # acorn repeats the position
        super("#{path}#{":#{line}:#{column}" if line} #{message}".strip)
      end
    end

    module_function

    # Sources read from disk may carry a BOM; the AST lowering handles it.
    def transform(source, path:)
      source = source.dup.force_encoding(Encoding::UTF_8)
      raise Error.new("source is not valid UTF-8", path: path) unless source.valid_encoding?

      keep_directives(source, Result.new(code: backend.lower(source, path: path)))
    end

    # Sprockets `//= require` lines in the leading comment block must survive the lowering.
    def keep_directives(source, result)
      header = source.lines.take_while { |l| l.strip.empty? || l.lstrip.start_with?("//") }.grep(%r{\A\s*//=})
      missing = header.reject { |l| result.code.include?(l.strip) }
      return result if missing.empty?

      Result.new(code: missing.map { |l| "#{l.strip}\n" }.join + result.code)
    end

    def backend
      @backend ||= Sucrase.new
    end
  end
end

require "react_manifest/transform/sucrase"
