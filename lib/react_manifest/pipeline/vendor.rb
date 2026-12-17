require "digest"
require "react_manifest/ast_extractor"

module ReactManifest
  module Pipeline
    # Vendor files are UMD/IIFE bundles that define browser globals. Their wrapper tells us the globals
    # they export and the globals they read (externals), which is all the graph and the load order need.
    module Vendor
      #   exports   [String] global names it defines (["MaterialUI"])
      #   externals { "react" => "React" } package => global it reads
      #   shape     :rollup (flat scope: rollup, closure or hand written) | :webpack | :iife | :unknown
      #   wrapper   "umd-param" | "umd-inline" | "none" | nil (analysis failed)
      Manifest = Struct.new(:path, :digest, :exports, :externals, :shape, :wrapper, keyword_init: true)

      WRAPPED = %w[umd-param umd-inline].freeze
      CACHE = {} # rubocop:disable Style/MutableConstant -- digest => analysis hash, a changed file re-parses once

      module_function

      # content/digest are optional: Sources already holds both and passes them to avoid a second read.
      def analyze(path, content: nil, digest: nil)
        digest ||= Digest::SHA256.hexdigest(content ||= read(path))
        result = CACHE[digest] ||= analysis(content || read(path))
        Manifest.new(path: path, digest: digest, **result.except(:identity))
      end

      # True when analysis proved the file needs no transform (see analysis.js); false when unknown.
      def identity?(digest)
        CACHE.dig(digest, :identity) == true
      end

      def read(path) = Sources.read(path)

      # True when the manifest says "this file is a library that sets globals" (as opposed to app code).
      def library?(manifest)
        WRAPPED.include?(manifest.wrapper) || manifest.shape == :webpack
      end

      def analysis(content)
        raw = AstExtractor.analyze_vendor(content)
        return { exports: [], externals: {}, shape: :unknown, wrapper: nil, identity: false } unless raw["success"]

        globals = raw["globals"].uniq
        externals = raw["externals"].to_h { |e| [e["module"] || e["global"].downcase, e["global"]] }
        { exports: globals, externals: externals, wrapper: raw["wrapper"], shape: shape(raw, globals),
          identity: raw["identity"] }
      end

      def shape(raw, globals)
        if raw["webpack"] then :webpack
        elsif WRAPPED.include?(raw["wrapper"]) then :rollup
        elsif globals.any? then :iife
        else :unknown
        end
      end
    end
  end
end
