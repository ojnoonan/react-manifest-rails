require "json"
require "mini_racer"

module ReactManifest
  module Pipeline
    # Evaluates a vendor file and its trimmed version in MiniRacer under one minimal browser shim and compares
    # what the namespace exposes for the used members.
    module VendorVerifier
      EVAL_TIMEOUT_MS = 5000

      module_function

      SHIM = <<~JS.freeze
        var window = this, self = this, global = this;
        var navigator = { userAgent: "", platform: "" };
        var __el = function () {
          return { style: {}, setAttribute: function () {}, appendChild: function () {}, insertBefore: function () {},
                   removeChild: function () {}, addEventListener: function () {}, childNodes: [], sheet: null };
        };
        var document = { createElement: __el, createTextNode: __el, addEventListener: function () {}, documentElement: __el(),
                         querySelector: function () { return null; }, querySelectorAll: function () { return []; },
                         getElementsByTagName: function () { return []; }, head: __el(), body: __el() };
        function __stub() {
          return new Proxy(function () {}, {
            get: function (t, k) { return typeof k === "symbol" ? (k === Symbol.toPrimitive ? function () { return ""; } : undefined) : __stub(); },
            apply: function () { return __stub(); },
            construct: function () { return __stub(); }
          });
        }
        // Stands in for an external library (React, ReactDOM): rollup's interop helper copies its own keys.
        var __keys = ("Children Component Fragment Profiler PureComponent StrictMode Suspense cloneElement createContext " +
          "createElement createFactory createRef forwardRef isValidElement lazy memo startTransition useCallback " +
          "useContext useDebugValue useDeferredValue useEffect useId useImperativeHandle useInsertionEffect useLayoutEffect " +
          "useMemo useReducer useRef useState useSyncExternalStore useTransition version createPortal findDOMNode " +
          "flushSync hydrate render unmountComponentAtNode createRoot hydrateRoot unstable_batchedUpdates").split(" ");
        function __defineExternals(names) { names.forEach(function (n) { globalThis[n] = __external(); }); }
        function __external() {
          return new Proxy({}, {
            get: function (t, k) { return typeof k === "symbol" ? undefined : __stub(); },
            has: function () { return true; },
            ownKeys: function () { return __keys; },
            getOwnPropertyDescriptor: function (t, k) { return { value: __stub(), enumerable: true, configurable: true, writable: true }; }
          });
        }
      JS

      SIGNATURE = <<~JS.freeze
        function __signature(global, names) {
          var out = {}, root = globalThis[global];
          if (root === undefined || root === null) throw new Error(global + " was not defined");
          names.forEach(function (n) {
            try {
              var v = root[n], t = typeof v, own = "";
              if (v !== null && (t === "object" || t === "function")) own = Object.getOwnPropertyNames(v).sort().join(",");
              out[n] = t + ":" + own;
            } catch (e) { out[n] = "throw:" + (e && e.name); }
          });
          return JSON.stringify(out);
        }
      JS

      # nil when the trimmed file behaves like the original for every used member, else the reason it does not.
      def verify(manifest, original, trimmed, global, members)
        externals = manifest.externals.values.uniq
        base = signature(original, externals, global, members)
        return "verification impossible, original did not evaluate: #{base}" if base.is_a?(String)

        got = signature(trimmed, externals, global, members)
        return "trimmed file failed to evaluate: #{got}" if got.is_a?(String)

        bad = members.reject { |m| base[m] == got[m] }
        return nil if bad.empty?

        "verification mismatch on #{bad.first(5).join(', ')}#{' ...' if bad.size > 5}"
      end

      # Hash member => "type:ownProps", or a String error message.
      def signature(...) = V8_LOCK.synchronize { read_signature(...) }

      def read_signature(code, externals, global, members)
        ctx = MiniRacer::Context.new(timeout: EVAL_TIMEOUT_MS)
        ctx.eval(SHIM)
        ctx.call("__defineExternals", externals)
        ctx.eval(code)
        ctx.eval(SIGNATURE)
        JSON.parse(ctx.call("__signature", global, members))
      rescue MiniRacer::Error, StandardError => e
        e.message.lines.first.to_s.strip[0, 160]
      ensure
        ctx&.dispose
      end
    end
  end
end
