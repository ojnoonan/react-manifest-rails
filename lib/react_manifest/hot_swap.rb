require "json"
require "uri"
require "erb"

module ReactManifest
  # Dev-only hot swap transport: an in-memory change log the watcher appends to,
  # and a Rack middleware that long-polls it (plus serves the browser client).
  # When the app has ActionCable (HotSwapChannel is loaded) each push is also broadcast, and the client holds one
  # WebSocket instead of polling; it falls back to the long-poll when the socket cannot be used.
  #
  # Long-poll rather than SSE: SSE pins a Puma thread per open tab for good.
  module HotSwap
    PREFIX = "/__react_manifest".freeze
    CLIENT_PATH = "#{PREFIX}/client.js".freeze
    CLIENT_FILE = File.expand_path("hot_swap_client.js", __dir__)
    OVERLAY_FILE = File.expand_path("error_overlay.js", __dir__)
    FRAME_EXT = /\.(js|jsx|es6)(\.erb)?\z/
    FRAME_CONTEXT = 4
    MAX_EVENTS = 200
    POLL_TIMEOUT = 25
    STREAM = "react_manifest_hot_swap".freeze

    @mutex  = Mutex.new
    @cond   = ConditionVariable.new
    @seq    = 0
    @events = []
    @broken = {}

    class << self
      include ReactManifest::PathUtils

      def seq
        @mutex.synchronize { @seq }
      end

      # Appends an event, returns its sequence number.
      def push(event)
        entry = @mutex.synchronize do
          @seq += 1
          @events << event.merge(seq: @seq)
          @events.shift while @events.size > MAX_EVENTS
          @cond.broadcast
          @events.last
        end
        broadcast(entry)
        entry[:seq]
      end

      # Only when the app loaded ActionCable (see the railtie). A bad adapter must not break the watcher.
      def broadcast(entry)
        return unless defined?(ReactManifest::HotSwapChannel)

        ActionCable.server.broadcast(STREAM, { seq: entry[:seq], events: [entry] })
      rescue StandardError => e
        return if @broadcast_failed

        @broadcast_failed = true
        Rails.logger&.warn("[ReactManifest] Hot swap broadcast failed, clients keep polling: #{e.message}")
      end

      # Where the client opens its WebSocket; nil without the channel or when the app sets neither url nor mount path.
      def cable_url
        return unless defined?(ReactManifest::HotSwapChannel)

        config = ActionCable.server.config
        config.url || config.mount_path
      end

      # Events with seq > +after+, waiting up to +timeout+ seconds if there are none yet.
      # A client ahead of the server (server restarted) gets an immediate empty answer
      # so it can notice seq went backwards.
      def since(after, timeout: POLL_TIMEOUT)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        @mutex.synchronize do
          loop do
            fresh = @events.select { |e| e[:seq] > after }
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return [@seq, fresh] if fresh.any? || after > @seq || remaining <= 0

            @cond.wait(@mutex, remaining)
          end
        end
      end

      def reset!
        @mutex.synchronize do
          @seq = 0
          @events = []
          @broken = {}
          @broadcast_failed = false
        end
      end

      def reload(reason)
        push(kind: "reload", reason: reason)
      end

      # Compiles just this file (never a bundle) and publishes it; anything that
      # cannot be re-evaluated in place becomes a reload, a compile failure an error.
      def publish_modified(file, config)
        rel = file.delete_prefix("#{Rails.root}/")
        return reload("#{rel} is outside the ux tree") unless file.start_with?(config.abs_ux_root + File::SEPARATOR)

        if File.extname(file) == ".js" &&
           SymbolExtractor.extract_lexical_bindings(Pipeline::Sources.read(file), file_path: file).any?
          return reload("#{rel} has top-level const/let/class and cannot be re-evaluated")
        end

        logical = strip_asset_extension(file.delete_prefix("#{config.abs_output_dir}/"))
        asset = Rails.application.assets.find_asset("#{logical}.js", pipeline: :self)
        raise "Sprockets could not find #{logical}.js" unless asset

        push(kind: "js", path: rel, logical: logical, source: asset.source)
      rescue StandardError => e
        push(kind: "error", path: rel, message: e.message)
      end

      # Native mode regenerates nothing: bundles are computed per request from the Store. The swap reads the
      # analysis it already has and rebuilds it off the hot path. An added or removed file, or an edit that
      # changes what a file defines or uses, changes some page's closure, which a swap cannot express.
      def publish_native_changes(modified, added, removed, _config)
        known = Pipeline.current_files || Pipeline.graph.files
        Pipeline.invalidate!
        return reload("files added or removed") if added.any? || removed.any?

        modified.each { |file| publish_native(file, file.delete_prefix("#{Rails.root}/"), known) }
      ensure
        Thread.new { Pipeline.graph rescue nil } # rubocop:disable Style/RescueModifier
      end

      # Top-level const/let/class become var, so any app file is safe to re-evaluate. Compile first so a syntax error is
      # an overlay.
      # A file that failed to compile keeps its last good analysis, so fixing it swaps instead of reloading.
      def publish_native(file, rel, known)
        path = File.realpath(file)
        before = @broken.delete(path) || known[path]
        return reload("#{rel} is not a known app source") unless before&.kind == :app

        begin
          source = Pipeline.compile_file(path)
        rescue Transform::Error => e
          @broken[path] = before
          return push(kind: "error", path: rel, line: e.line, column: e.column, message: e.reason)
        end
        after = Pipeline::Sources.app_analysis(file, Pipeline::Sources.read(file))
        return reload("#{rel} changed what it defines or uses") unless same_shape?(before, after)

        push(kind: "js", path: rel, id: Pipeline.file_id(path), source: source)
      rescue StandardError => e
        push(kind: "error", path: rel, message: e.message)
      end

      def same_shape?(before, after)
        before.definitions.sort == after[:definitions].sort && before.usages.sort == after[:usages].sort &&
          before.pinned == after[:pinned] && before.weak_imports.sort == Array(after[:weak_imports]).sort
      end

      # Second listener (the ux listener only sees script extensions); nil when there is no stylesheet dir.
      def watch_stylesheets(latency)
        dir = Rails.root.join("app/assets/stylesheets").to_s
        return unless Dir.exist?(dir)

        Listen.to(dir, only: /\.(css|scss|sass)$/, latency: latency, wait_for_delay: latency) do |*changes|
          publish_stylesheet_changes(*changes, dir)
        end.tap(&:start)
      end

      def sprockets_assets?
        Rails.application.assets.respond_to?(:find_asset)
      end

      # A partial (_x.scss) does not say which stylesheet imports it, so it reloads.
      def publish_stylesheet_changes(modified, added, removed, dir)
        return reload("stylesheet added or removed") if added.any? || removed.any?

        modified.each do |file|
          next reload("#{File.basename(file)} is a partial") if File.basename(file).start_with?("_")
          # Propshaft keeps its own caches and a manifest that lags edits; a swap would risk a stale href.
          next reload("#{File.basename(file)} is served without Sprockets: reload") unless sprockets_assets?

          logical = file.delete_prefix("#{dir}/").sub(/(\.(css|scss|sass))+\z/, "")
          # Not asset_path: it answers from a precompiled public/assets manifest when one
          # exists, and that manifest lags every edit in development.
          asset = Rails.application.assets.find_asset("#{logical}.css")
          push(kind: "css", href: "#{Rails.application.config.assets.prefix}/#{asset.digest_path}")
        end
      rescue StandardError => e
        Rails.logger&.warn("[ReactManifest] Stylesheet hot swap failed: #{e.message}")
        reload("stylesheet hot swap failed")
      end
    end

    class Middleware
      def initialize(app)
        @app = app
      end

      def call(env)
        case env["PATH_INFO"]
        when "#{PREFIX}/changes" then changes(env)
        when "#{PREFIX}/frame" then frame(env)
        when CLIENT_PATH then respond("application/javascript", "#{File.read(OVERLAY_FILE)}\n#{File.read(CLIENT_FILE)}")
        else @app.call(env)
        end
      end

      private

      def changes(env)
        since = URI.decode_www_form(env["QUERY_STRING"].to_s).to_h["since"]
        return json(HotSwap.seq, []) unless since.to_s.match?(/\A\d+\z/)
        return json(*HotSwap.since(since.to_i)) unless env["rack.hijack"]

        wait_detached(env["rack.hijack"].call, since.to_i)
      end

      # The lines around path:line for the error overlay, and a URL that opens it in an editor. Only a script inside
      # a source dir is ever read: anything else, a missing file or a bad param included, is a 404.
      def frame(env)
        params = URI.decode_www_form(env["QUERY_STRING"].to_s).to_h
        file = source_file(params["path"].to_s)
        line, column = params.values_at("line", "column").map { |v| v.to_s.match?(/\A\d+\z/) ? v.to_i : 1 }
        return not_found unless file

        lines = File.read(file, encoding: "utf-8").scrub.lines(chomp: true)
        line = line.clamp(1, [lines.size, 1].max)
        start = [line - FRAME_CONTEXT, 1].max
        window = lines[(start - 1)...(line + FRAME_CONTEXT)] || []
        mbeditor = mbeditor_url(file, line, column)
        respond("application/json", JSON.generate(start: start, lines: window, mbeditor: !mbeditor.nil?,
                                                  editor: mbeditor || editor_url(file, line, column)))
      rescue ArgumentError # a malformed query or a NUL in the path
        not_found
      end

      def not_found
        [404, { "content-type" => "text/plain" }, ["not found"]]
      end

      def source_file(rel)
        return if rel.empty? || rel.start_with?("/")

        path = File.realpath(rel, File.realpath(Rails.root.to_s))
        dirs = Pipeline.watch_dirs(ReactManifest.configuration).map { |d| File.realpath(d) + File::SEPARATOR }
        path if path.match?(FRAME_EXT) && File.file?(path) && dirs.any? { |d| path.start_with?(d) }
      rescue SystemCallError
        nil
      end

      # nil without the mbeditor gem, or with one too old to open a file from a URL.
      def mbeditor_url(path, line, column)
        return unless defined?(::Mbeditor) && ::Mbeditor.respond_to?(:file_url)

        ::Mbeditor.file_url(path, line: line, column: column)
      end

      def editor_url(path, line, column)
        editor = ActiveSupport::Editor.current if defined?(ActiveSupport::Editor)
        return editor.url_for(path, line) if editor

        "vscode://file#{path.split('/').map { |s| ERB::Util.url_encode(s) }.join('/')}:#{line}:#{column}"
      end

      # Full hijack hands the socket to our own thread, so a waiting tab does not
      # hold one of Puma's (few) request threads for the whole poll.
      def wait_detached(io, since)
        Thread.new do
          body = JSON.generate(%i[seq events].zip(HotSwap.since(since)).to_h)
          io.write("HTTP/1.1 200 OK\r\ncontent-type: application/json; charset=utf-8\r\n" \
                   "cache-control: no-store\r\ncontent-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
        rescue IOError, SystemCallError
          nil
        ensure
          io.close unless io.closed?
        end
        [200, {}, []]
      end

      def json(seq, events)
        respond("application/json", JSON.generate(seq: seq, events: events))
      end

      def respond(type, body)
        [200, { "content-type" => "#{type}; charset=utf-8", "cache-control" => "no-store" }, [body]]
      end
    end
  end
end
