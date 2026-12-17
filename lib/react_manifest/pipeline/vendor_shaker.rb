require "digest"
require "json"
require "set"
require "zlib"
require "mini_racer"
require "react_manifest/ast_extractor"
require "react_manifest/pipeline/graph"
require "react_manifest/pipeline/vendor_usage"
require "react_manifest/pipeline/vendor_verifier"
require "react_manifest/pipeline/vendor"

module ReactManifest
  module Pipeline
    # Automatic, safe-mode member trimming of vendor namespaces (MaterialUI). One whole-app member set, so a
    # single trimmed vendor file stays cacheable across pages. Every doubt ships the file untrimmed:
    #
    #   - the file must be an exports-parameter UMD (the AST shaker rejects anything else with a reason)
    #   - every app file, vendor file and view that mentions the namespace must read it statically
    #     (NS.X, NS["X"], const { X, Y: Z } = NS); any other use disables trimming for that vendor
    #   - the trimmed file is evaluated in MiniRacer next to the original and every used member must have the
    #     same typeof and own property names; a mismatch or a throw falls back to the original
    #
    # Only the AST shaker's :safe mode is used: every module whose top level may have side effects is kept.
    module VendorShaker
      VERSION = 1 # part of the cache key: bump when the shaker or the verification changes
      SETTINGS = [:auto, false].freeze # config.vendor_shake

      Result = Struct.new(:path, :global, :code, :reason, :used, :raw_before, :raw_after,
                          :gzip_before, :gzip_after, keyword_init: true) do
        def trimmed? = !code.nil?
        def name = File.basename(path, ".*")

        def to_s
          return "#{name.ljust(24)} untrimmed: #{reason}" unless trimmed?

          "#{name.ljust(24)} trimmed #{raw_before} -> #{raw_after} bytes " \
            "(gzip #{gzip_before} -> #{gzip_after}), #{used} members used"
        end
      end

      module_function

      # [Result] for every vendor file in the graph, sorted by path. Result#code is the trimmed source when
      # Result#trimmed?; otherwise ship the original file.
      def report(graph, config, store: nil)
        graph.files.values.select { |f| f.kind == :vendor }.sort_by(&:path).map do |file|
          trim(file, graph: graph, config: config, store: store)
        end
      end

      def trim(file, graph:, config:, store: nil)
        content = Vendor.read(file.path)
        setting = config.vendor_shake
        return untrimmed(file, content, "disabled by config.vendor_shake = false") if setting == false
        return untrimmed(file, content, "unrecognised config.vendor_shake #{setting.inspect}") unless setting == :auto

        manifest = Vendor.analyze(file.path, content: content, digest: file.digest)
        if manifest.shape == :webpack
          return untrimmed(file, content,
                           "webpack module registry, no exports object to trim")
        end
        unless manifest.exports.one?
          return untrimmed(file, content,
                           "#{manifest.exports.size} globals, trimming needs one namespace")
        end

        global = manifest.exports.first
        members, reason = VendorUsage.members(graph, global, file, config)
        return untrimmed(file, content, reason, global) unless members
        return untrimmed(file, content, "nothing reads #{global}", global) if members.empty?

        outcome = cached(store, file.digest, members) { build(manifest, content, global, members) }
        return untrimmed(file, content, outcome["reason"], global) unless outcome["code"]

        Result.new(path: file.path, global: global, code: outcome["code"], used: members.size,
                   raw_before: content.bytesize, raw_after: outcome["code"].bytesize,
                   gzip_before: gzip(content), gzip_after: gzip(outcome["code"]))
      end

      def untrimmed(file, content, reason, global = nil)
        size = content.bytesize
        zipped = gzip(content)
        Result.new(path: file.path, global: global, reason: reason, used: 0,
                   raw_before: size, raw_after: size, gzip_before: zipped, gzip_after: zipped)
      end

      def gzip(text) = Zlib.gzip(text, level: 9).bytesize

      # { "code" => String|nil, "reason" => String|nil }, memoised in the Store under
      # (vendor digest, member set digest, shaker version) so shake + verification run once per change.
      def cached(store, digest, members, &block)
        return block.call unless store

        json = store.fetch_file("vendor-shake", VERSION, digest, Digest::SHA256.hexdigest(members.join("\0"))) do
          JSON.generate(block.call)
        end
        JSON.parse(json)
      end

      def build(manifest, content, global, members)
        shaken = AstExtractor.shake(content, members, "safe")
        unless shaken["success"]
          return { "reason" => "shaker refused: #{shaken['reason'] || shaken.dig('error', 'message') || 'unknown'}" }
        end

        code = shaken["code"]
        return { "reason" => "trimming saves nothing" } if code.bytesize >= content.bytesize

        mismatch = VendorVerifier.verify(manifest, content, code, global, members)
        mismatch ? { "reason" => mismatch } : { "code" => code }
      end
    end
  end
end
