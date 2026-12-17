require "mini_racer"
require "json"
require "digest"
require "monitor"
require_relative "logging"

# V8's helper threads exist only in the process that started V8, so a forked child (Puma preload_app) can stall
# waiting on one, or on a lock one held at the fork. These flags keep garbage collection and recompilation off them.
# mini_racer's own :single_threaded goes further, but aborts a large vendor parse (SIGILL) here. Flags can only be set
# before V8 starts in the process: when another gem got there first this is a no-op and the host must set them in an
# initializer.
begin
  MiniRacer::Platform.set_flags!(:single_threaded_gc, :no_concurrent_recompilation)
rescue MiniRacer::PlatformAlreadyInitialized
  nil
end

module ReactManifest
  # Held around every V8 call the gem makes and around fork: a child forked while another thread is inside V8 inherits
  # V8's locks as that thread held them and hangs on its first own call (4 of 560 forks
  # under constant use, 0 of 749 with this lock).
  V8_LOCK = Monitor.new

  module ForkGuard
    def _fork
      V8_LOCK.synchronize do
        AstExtractor.close_before_fork
        super
      end
    end
  end

  # Ruby 3.0 has no _fork, so every public way to fork is wrapped. The block form never returns in the child, which
  # therefore gives the lock back before its threads need it.
  module LegacyForkGuard
    def fork
      V8_LOCK.synchronize do
        AstExtractor.close_before_fork
        next super() unless block_given?

        super() do
          V8_LOCK.exit
          yield
        end
      end
    end
  end

  if Process.respond_to?(:_fork)
    Process.singleton_class.prepend(ForkGuard)
  else
    [Process, Kernel].each { |mod| mod.singleton_class.prepend(LegacyForkGuard) }
    Kernel.prepend(LegacyForkGuard.dup.tap { |mod| mod.send(:private, :fork) })
  end

  # AST-based symbol extraction backed by an embedded V8 (mini_racer).
  # Mirrors SymbolExtractor's public interface exactly. Never raises — any
  # parse or runtime failure returns nil (after logging a warning) so the
  # caller (SymbolExtractor's dispatcher) can fall back to regex extraction
  # for that one file.
  module AstExtractor
    VENDOR_SCRIPT = File.expand_path("vendor/ast_extractor.js", __dir__)

    # Names the engine build: Store keys, bundle salts and the Ledger all derive from it, so an edit
    # to the vendored bundle can never leave one of them serving the old lowering.
    def self.engine_digest
      @engine_digest ||= Digest::SHA256.file(VENDOR_SCRIPT).hexdigest[0, 12]
    end

    GLUE = <<~JS.freeze
      function __reactManifestExtractDefinitions(content) {
        return JSON.stringify(__astExtractor.extractDefinitions(content));
      }
      function __reactManifestExtractLexicalBindings(content) {
        return JSON.stringify(__astExtractor.extractLexicalBindings(content));
      }
      function __reactManifestExtractUsages(content) {
        return JSON.stringify(__astExtractor.extractUsages(content));
      }
      function __reactManifestAnalyzeSource(content) {
        return JSON.stringify(__astExtractor.analyzeSource(content));
      }
      function __reactManifestAnalyzeVendor(content) {
        return JSON.stringify(__astExtractor.analyzeVendor(content));
      }
      function __reactManifestMemberUsage(content, ns) {
        return JSON.stringify(__astExtractor.memberUsage(content, ns));
      }
      function __reactManifestProcessSource(content, path) {
        return __astExtractor.processSource(content, path);
      }
      function __reactManifestLowerSource(content, path) {
        return __astExtractor.lowerSource(content, path);
      }
      function __reactManifestShake(content, used, mode) {
        return JSON.stringify(__astExtractor.shake(content, used, mode));
      }
      function __reactManifestMinify(content, opts) {
        return JSON.stringify(__astExtractor.minify(content, opts));
      }
      function __reactManifestBuiltins() {
        return JSON.stringify(Object.getOwnPropertyNames(globalThis));
      }
    JS

    # On Linux with these mini_racer versions, a child that starts V8 crashes (SIGSEGV) if its parent had a context
    # open at the fork. Only these: closing one before a fork can hang the child on 0.21.
    CLOSE_BEFORE_FORK = Gem::Version.new(MiniRacer::VERSION).between?(Gem::Version.new("0.9.0"),
                                                                      Gem::Version.new("0.16.0"))

    class << self
      include ReactManifest::Logging

      # Called by the fork guards, inside V8_LOCK. The parent opens a new context on its next call.
      def close_before_fork
        return unless CLOSE_BEFORE_FORK && @context && @pid == Process.pid

        @context.dispose
        @context = nil
      end

      def extract_definitions(content, file_path: nil)
        result = call_js("__reactManifestExtractDefinitions", content)
        return result["definitions"] if result["success"]

        report_error(file_path, result["error"])
        nil
      end

      def extract_lexical_bindings(content, file_path: nil)
        result = call_js("__reactManifestExtractLexicalBindings", content)
        return result["bindings"] if result["success"]

        report_error(file_path, result["error"])
        nil
      end

      def extract_usages(content, file_path: nil)
        result = call_js("__reactManifestExtractUsages", content)
        return result["usages"] if result["success"]

        report_error(file_path, result["error"])
        nil
      end

      # Native pipeline analyses (vendor/build/analysis.js). Each returns the raw result hash:
      # "success" plus the fields below, or "success" => false with "error"/"reason".
      #   analyze_source(content)           => "definitions", "usages", "pinned"
      #   analyze_vendor(content)           => "wrapper", "globals", "externals", "webpack", "exportsParam"
      #   member_usage(content, global)     => "members", "dynamic", "aliases"
      #   shake(content, used, mode)        => "code", "exportNames"
      def analyze_source(content) = call_js("__reactManifestAnalyzeSource", content)
      def analyze_vendor(content) = call_js("__reactManifestAnalyzeVendor", content)

      # analyze_source plus "code": the file lowered to a classic script, from the same parse (absent when it
      # cannot be made; Transform then reports why).
      def process_source(content, path) = call_js("__reactManifestProcessSource", content, path.to_s)

      # "code" of one file lowered to a classic script (top-level const/let/class to var, then JSX), one parse;
      # "error" like the other methods when it cannot.
      def lower_source(content, path) = call_js("__reactManifestLowerSource", content, path.to_s)

      # Names V8 itself provides. The engine's own globals start with __.
      def js_builtins = call_js("__reactManifestBuiltins").grep_v(/\A__/)

      def member_usage(content, global) = call_js("__reactManifestMemberUsage", content, global)
      def shake(content, used, mode) = call_js("__reactManifestShake", content, used, mode.to_s)
      def minify(content, **opts) = call_js("__reactManifestMinify", content, opts.transform_keys(&:to_s))

      private

      # One V8 context per process. A forked child (Puma preload_app, Spring) inherits the parent's context object
      # but not the V8 thread behind it, so a call would hang forever: the child builds its own. The parent's object
      # is kept referenced, because collecting it in the child would message that dead thread.
      # No persisted V8 snapshot: V8 aborts the process on a corrupt or foreign one, and a digest stored beside the
      # data does not stop whoever can write the file. Evaluating the bundle costs about 5 ms more per process.
      def context
        unless @pid == Process.pid
          (@inherited ||= []) << @context if @context
          @context = nil
          @pid = Process.pid
        end
        @context ||= MiniRacer::Context.new.tap { |ctx| ctx.eval(File.read(VENDOR_SCRIPT) + GLUE) }
      end

      def call_js(function_name, *args)
        JSON.parse(V8_LOCK.synchronize { context.call(function_name, *args) })
      rescue MiniRacer::Error => e
        @context = nil
        { "success" => false, "error" => { "message" => e.message, "line" => nil, "column" => nil } }
      rescue StandardError => e
        { "success" => false, "error" => { "message" => e.message, "line" => nil, "column" => nil } }
      end

      def report_error(file_path, error)
        location = file_path || "unknown file"
        location = "#{location} at line #{error['line']}, column #{error['column']}" if error && error["line"]
        message = error ? error["message"] : "unknown error"
        log_warn "AST parse failed for #{location}: #{message} — falling back to regex extraction for this file."
      end
    end
  end
end
