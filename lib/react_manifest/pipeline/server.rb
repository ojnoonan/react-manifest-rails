require "zlib"

module ReactManifest
  module Pipeline
    # Rack middleware for /rm-assets/<name>-<digest>.js. Inserted before the app. URLs are content
    # addressed, so every answer is immutable; a digest nobody built is a 404 (the next page load
    # carries fresh tags). With +public_dir+ (production), precompiled files win over building.
    class Server
      NOT_FOUND = [404, { "content-type" => "text/plain" }.freeze, [].freeze].freeze
      PATTERN = /\A#{Regexp.escape(Bundler::PREFIX)}([A-Za-z0-9_.-]+)-([0-9a-f]{16})\.js\z/
      CACHE_CONTROL = "public, max-age=31536000, immutable".freeze
      GZIP_MEMORY_LIMIT = 200

      def initialize(app, public_dir: nil)
        @app = app
        @public_dir = public_dir
        @gzipped = {}
      end

      def call(env)
        path = env["PATH_INFO"]
        # A vendor file's own sourceMappingURL comment: dev tools ask for it beside the script. Not the app's to route.
        return NOT_FOUND if path.start_with?(Bundler::PREFIX) && path.end_with?(".map")

        match = PATTERN.match(path)
        return @app.call(env) unless match && %w[GET HEAD].include?(env["REQUEST_METHOD"])

        name, digest = match.captures
        etag = %("#{digest}")
        return [304, { "etag" => etag, "cache-control" => CACHE_CONTROL }, []] if env["HTTP_IF_NONE_MATCH"] == etag

        respond(env, name, digest, etag)
      end

      private

      def respond(env, name, digest, etag)
        gzip = env["HTTP_ACCEPT_ENCODING"].to_s.match?(/\bgzip\b(?!\s*;\s*q=0(?:\.0*)?\s*(?:,|\z))/)
        body = public_body(name, digest, gzip) || built_body(name, digest, gzip)
        return [404, { "content-type" => "text/plain" }, ["unknown bundle #{name}-#{digest}"]] unless body

        headers = { "content-type" => "application/javascript; charset=utf-8", "cache-control" => CACHE_CONTROL,
                    "etag" => etag, "vary" => "Accept-Encoding", "content-length" => body.bytesize.to_s }
        headers["content-encoding"] = "gzip" if gzip
        [200, headers, env["REQUEST_METHOD"] == "HEAD" ? [] : [body]]
      end

      def public_body(name, digest, gzip)
        return unless @public_dir

        file = File.join(@public_dir, "#{name}-#{digest}.js")
        return unless File.file?(file)

        return File.binread("#{file}.gz") if gzip && File.file?("#{file}.gz")

        gzip ? Zlib.gzip(File.binread(file)) : File.binread(file)
      end

      def built_body(name, digest, gzip)
        source = Pipeline.bundle_source(name, digest)
        return unless source
        return source unless gzip

        @gzipped.clear if @gzipped.size >= GZIP_MEMORY_LIMIT
        @gzipped["#{name}-#{digest}"] ||= Zlib.gzip(source)
      end
    end
  end
end
