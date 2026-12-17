module ReactManifest
  module Transform
    # In-process Sucrase, bundled with the analysis engine into one MiniRacer context (AstExtractor), created on
    # first use.
    class Sucrase
      # The pinned vendored build; a test holds it equal to what the bundle reports. A constant, so computing a
      # Store key never has to start V8.
      VERSION = "3.35.1".freeze

      # Digest of the vendored bundle (Sucrase plus the AST JSX lowering), so no manual bump.
      def id
        "sucrase@#{VERSION}+#{AstExtractor.engine_digest}"
      end

      # Top-level const/let/class to var, then JSX, in one V8 call and one parse.
      def lower(source, path:)
        out = AstExtractor.lower_source(source, path)
        return out["code"] if out["success"]

        e = out["error"]
        raise Error.new(e["message"], path: path, line: e["line"], column: e["column"])
      end
    end
  end
end
