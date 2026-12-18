# What a chunk-size target costs, through the real Bundler, with the bytes a production build ships (minified, vendor
# trimmed, gzip level 6). For each target, one shared file's digest is perturbed at a time, as a deploy that edits
# just that file would, and the chunks of each page that change are what a returning visitor refetches.
#
#   cd <host app> && bin/rails runner <gem>/bench/chunk_sweep.rb [64 128 256 384 512]   # targets in KB, prints JSON
#
# The host boots in development and is switched to production before the first build (the app's production boot
# needs gems and secrets this bench does not): Rails.env = "production" turns on minifying, vendor trimming and the
# production React.
require "json"
require "zlib"

Rails.env = "production"
P = ReactManifest::Pipeline
B = P::Bundler
P.reset!

def gz(text) = Zlib.gzip(text, level: 6).bytesize

def with_target(kilobytes)
  B.send(:remove_const, :TARGET)
  B.const_set(:TARGET, kilobytes * 1024)
  P.invalidate!
  yield
end

# The same bundler with one file's digest changed (cuts follow paths, so the plan and the closures are the base's).
def perturbed(base, snapshot, path)
  graph = snapshot.graph.dup
  files = graph.files.dup
  files[path] = files[path].dup.tap { |f| f.digest = "perturbed-#{f.digest}" }
  graph.instance_variable_set(:@files, files)
  vars = %i[@salt @extra_roots @trims].to_h { |name| [name.to_s.delete("@").to_sym, base.instance_variable_get(name)] }
  B.new(graph, snapshot.pages, root: P.send(:real_root), **vars).tap { |bundler| bundler.inherit(base) }
end

def sweep(kilobytes) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  with_target(kilobytes) do
    snapshot = P.send(:snapshot)
    base = snapshot.bundler
    pages = snapshot.pages
    bytes = {} # chunk file list => gzip size
    size_of = lambda do |bundle|
      bytes[bundle.files.map(&:path)] ||= gz(P.send(:concatenate, bundle))
    end
    layout = pages.transform_values { |names| base.bundles_for(names) }
    sizes = layout.transform_values { |bundles| bundles.sum(&size_of) }
    first = "users#index"
    paths_of = layout.transform_values { |bundles| bundles.flat_map { |b| b.files.map(&:path) } }
    app = ->(path) { snapshot.graph.files[path]&.kind == :app }
    used_by_all = paths_of.values.reduce(:&).select(&app)
    cost = lambda do |path|
      changed = perturbed(base, snapshot, path)
      pages.filter_map do |key, names|
        next unless layout[key].any? { |b| b.files.any? { |f| f.path == path } }

        known = layout[key].map(&:digest)
        [key, changed.bundles_for(names).reject { |b| known.include?(b.digest) }.sum(&size_of)]
      end
    end
    all = paths_of.values.flatten.uniq.select(&app)
    per_file = all.to_h { |p| [p, cost.call(p)] }
    shared = used_by_all.map { |p| per_file[p].to_h[first] }.compact
    pairs = per_file.values.flatten(1).map(&:last)
    { "target_kb" => kilobytes, "first_visit_kb" => (sizes[first] / 1024.0).round(1),
      "requests" => layout[first].size + 1, # + the heal map
      "chunks_total" => layout.values.flatten.map(&:file_name).uniq.size,
      "mean_refetch_kb_shared_files" => (shared.sum / shared.size / 1024.0).round(1), "shared_files" => shared.size,
      "mean_refetch_kb_all_file_page_pairs" => (pairs.sum / pairs.size / 1024.0).round(1), "pairs" => pairs.size,
      "max_refetch_kb" => (pairs.max / 1024.0).round(1) }
  end
end

targets = ARGV.empty? ? [64, 128, 256, 384, 512] : ARGV.map(&:to_i)
puts JSON.pretty_generate(targets.map { |kilobytes| sweep(kilobytes) })
