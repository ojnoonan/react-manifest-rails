require "set"
require "react_manifest/pipeline/graph"

module ReactManifest
  module Pipeline
    # Link check of a page's closure: every name an app file in it imports must be exported by some file in it (app or
    # vendor) or be a platform global. What the analysis cannot see (eval, `window[expr]`, ...) is reported as a
    # hazard instead of guessed at.
    module Linker
      # Names the browser provides, from TypeScript's lib.dom.d.ts (`declare var|function|let|const NAME`):
      #   grep -oE '^declare (var|function|let|const) [A-Za-z_$][A-Za-z0-9_$]*' lib.dom.d.ts | awk '{print $3}'
      BROWSER_GLOBALS_FILE = File.expand_path("browser_globals.txt", __dir__)

      module_function

      # JS builtins (read from V8 itself, so they track the engine) plus the browser list.
      def platform_globals
        @platform_globals ||= (js_builtins + File.readlines(BROWSER_GLOBALS_FILE, chomp: true)).to_set.freeze
      end

      def js_builtins
        require "mini_racer"
        JSON.parse(V8_LOCK.synchronize do
          MiniRacer::Context.new.eval("JSON.stringify(Object.getOwnPropertyNames(globalThis))")
        end)
      rescue LoadError
        []
      end

      # +page_roots+: the root names of one page. Returns
      #   { unresolved: { name => [paths of closure files importing it] }, hazards: [{file:, line:, kind:}] }
      # A root nothing defines is listed under "(root)" as its only file.
      def check(graph, page_roots, globals: platform_globals)
        closure = graph.closure(page_roots)
        files = (closure[:vendor] + closure[:app]).map { |p| graph.files[p] }
        exported = files.flat_map(&:definitions).to_set
        exported.merge(graph.lazy_files.flat_map { |p| graph.files[p].definitions }) # fetched on demand, still defined
        unresolved = Hash.new { |h, k| h[k] = [] }
        # vendor externals (react_ujs -> ReactDOMServer) are optional by design, so only app files are judged
        files.select { |f| f.kind == :app }.each do |f|
          f.usages.each { |name| unresolved[name] << f.path unless exported.include?(name) || globals.include?(name) }
        end
        graph.unresolved(page_roots).each { |name| unresolved[name] = ["(root)"] }
        hazards = files.flat_map { |f| f.hazards.map { |h| { file: f.path, line: h["line"], kind: h["kind"] } } }
        { unresolved: unresolved.sort.to_h, hazards: hazards.sort_by { |h| [h[:file], h[:line].to_i] } }
      end
    end
  end
end
