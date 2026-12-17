require "fileutils"
require "json"
require "securerandom"

module ReactManifest
  module Pipeline
    # Sources::CACHE and Vendor::CACHE on disk (tmp/cache/react_manifest/ledger.json), so a restart analyses nothing:
    # an entry whose file stat is unchanged is trusted without a read, a hash or a parse. One JSON file replaced
    # atomically; a missing, torn or foreign-version file loads as empty and everything is re-derived. Pure cache:
    # whoever writes last wins and a lost entry costs one re-analysis.
    module Ledger
      FORMAT = 3
      KEYS = %i[kind definitions usages weak_imports assigned hazards directives pinned module].freeze
      BULK = 25 # misses that justify writing now instead of after the debounce
      DEBOUNCE = 1.0
      # A stat this recent may not have moved yet on a filesystem with coarse timestamps: never trust it.
      RACY = 2

      @mutex = Mutex.new
      @loaded = false
      @pending = 0
      @gen = 0

      class << self
        # Fill the caches once per process (and again after reset!).
        def load!
          @mutex.synchronize do
            return if @loaded

            @loaded = true
            read_file
          end
        end

        # Called after a scan: +seen+ is the cache keys of the tree as last read (the only entries worth keeping),
        # +misses+ how many files had to be analysed. Writes now after a bulk of misses, else after a debounce.
        def changed!(seen, misses)
          at_exit { flush } unless @exit_hook
          @exit_hook = true
          @mutex.synchronize do
            @seen = seen
            @pending += misses
            return if @pending.zero?

            @pending >= BULK ? write_now : debounce
          end
        end

        def flush
          @mutex.synchronize { write_now if @pending.positive? }
        end

        # Forget loaded state and cancel any queued write (a wiped cache dir must stay wiped).
        def reset!
          @mutex.synchronize do
            @loaded = false
            @pending = 0
            @gen += 1
            @seen = nil
          end
        end

        # Changes whenever the analysis code could: gem version, the vendored engine's digest, sources.rb's mtime.
        def engine_id
          @engine_id ||= begin
            rb = File.expand_path("sources.rb", __dir__)
            [VERSION, AstExtractor.engine_digest, File.mtime(rb).to_i].join("-")
          end
        end

        def path
          return unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

          File.join(Rails.root.to_s, "tmp/cache/react_manifest/ledger.json")
        end

        # Temp file and rename: a reader (or a crash) sees the old file or the whole new one, never half of it.
        def atomic_write(file, content)
          FileUtils.mkdir_p(File.dirname(file))
          tmp = "#{file}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
          File.binwrite(tmp, content)
          File.rename(tmp, file)
        end

        private

        def read_file
          file = path
          return unless file && File.file?(file)

          data = JSON.parse(File.binread(file))
          return unless data.is_a?(Hash) && data["format"] == FORMAT && data["engine"] == engine_id

          data["app"].each do |p, vendor, sig, digest, analysis|
            Sources::CACHE[[p, vendor]] ||= { sig: sig, digest: digest, analysis: analysis && revive(analysis) }
          end
          data["rails"].each { |p, sig, digest| Sources::CACHE[[p, :react_rails]] ||= { sig: sig, digest: digest } }
          data["vendor"].each { |digest, v| Vendor::CACHE[digest] ||= vendor_revive(v) }
        rescue JSON::ParserError, SystemCallError, NoMethodError, TypeError
          nil # torn or hand-edited: start empty
        end

        def revive(hash)
          out = hash.transform_keys(&:to_sym)
          out[:kind] = out[:kind].to_sym
          out
        end

        def vendor_revive(hash)
          hash.transform_keys(&:to_sym).tap { |h| h[:shape] = h[:shape].to_sym }
        end

        def debounce
          gen = @gen
          Thread.new do
            sleep DEBOUNCE
            @mutex.synchronize { write_now if gen == @gen && @pending.positive? }
          end
        end

        def write_now
          file = path or return
          @pending = 0
          now = Time.now.to_f
          app = []
          digests = []
          Sources::CACHE.to_a.each do |(p, vendor), hit| # to_a: another thread may be adding keys
            next unless @seen&.include?([p, vendor]) && hit[:sig] && now - hit[:sig][2] > RACY

            digests << hit[:digest]
            app << [p, vendor, hit[:sig], hit[:digest], hit[:analysis]&.slice(*KEYS)] unless vendor == :react_rails
          end
          rails = Sources::CACHE.to_a.select { |(_, v), _| v == :react_rails }.map { |(p, _), h| [p, h[:sig], h[:digest]] }
          digests.concat(rails.map(&:last))
          vendor = Vendor::CACHE.slice(*digests)
          atomic_write(file, JSON.generate("format" => FORMAT, "engine" => engine_id, "app" => app, "rails" => rails,
                                           "vendor" => vendor))
        rescue SystemCallError
          nil # read-only tmp: keep working from memory
        end
      end
    end
  end
end
