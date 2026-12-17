require "digest"
require "fileutils"
require "json"
require "zlib"

module ReactManifest
  module Pipeline
    # `react_manifest:native:precompile`: every known page's bundles and the self-healing map and chunks as plain files
    # (.js, .js.gz) plus
    # manifest.json, for Server (or a CDN) to serve without building anything.
    module Precompile
      module_function

      def call(dir)
        FileUtils.mkdir_p(dir)
        manifest = { version: 1, gem: VERSION, backend: Transform.backend.id, pages: {}, bundles: {} }
        Pipeline.pages.each do |page, names|
          manifest[:pages][page] = Pipeline.bundles_for(names).map do |bundle|
            manifest[:bundles][bundle.file_name] ||= write(dir, bundle)
            bundle.file_name
          end
        end
        Pipeline.graph.lazy_names.each do |name|
          bundle = Pipeline.lazy_vendor(name)
          manifest[:bundles][bundle.file_name] ||= write(dir, bundle)
        end
        # Everything the self-healing runtime can ask for, so a missed name works with the server only serving files.
        Pipeline.heal_bundles.each { |bundle| manifest[:bundles][bundle.file_name] ||= write(dir, bundle) }
        Ledger.atomic_write(File.join(dir, "manifest.json"), JSON.pretty_generate(manifest))
        manifest
      end

      # Old digests stay on purpose: a rolling deploy still serves them, and assets:clobber clears the folder.
      def write(dir, bundle)
        source = Pipeline.bundle_source(bundle.name, bundle.digest)
        raise "cannot build #{bundle.file_name}: a source changed during precompile" unless source

        Ledger.atomic_write(File.join(dir, bundle.file_name), source)
        Ledger.atomic_write(File.join(dir, "#{bundle.file_name}.gz"), Zlib.gzip(source))
        { integrity: "sha256-#{[Digest::SHA256.digest(source)].pack('m0')}",
          files: bundle.files.map { |f| f.path.delete_prefix("#{File.realpath(Rails.root.to_s)}/") } }
      end
    end
  end
end
