# B1: unwrap the UMD factory into an ES module, bundle only the used names with the esbuild binary (no Node).
require_relative "common"

used = JSON.parse(File.read(File.join(Umd::OUT, "mui_used.json"))) - %w[styles]
dir = File.join(Umd::OUT, "b1")
FileUtils.mkdir_p(dir)
src = Umd.vendor("material-ui")
ctx = Umd.spike_ctx
ctx.eval("var SRC = #{src.to_json};")
r = JSON.parse(ctx.eval("JSON.stringify(Spike.toEsm(SRC))"))
File.write(File.join(dir, "mui.esm.js"), r["esm"])
File.write(File.join(dir, "shim_react.js"), "module.exports = globalThis.React;\n")
File.write(File.join(dir, "shim_react_dom.js"), "module.exports = globalThis.ReactDOM;\n")
File.write(File.join(dir, "entry_used.js"), "export { #{used.map { |n| n.to_json }.join(', ')} } from \"./mui.esm.js\";\n")
File.write(File.join(dir, "entry_all.js"), "export * from \"./mui.esm.js\";\n")
puts "unwrapped ESM: #{r['esm'].bytesize} B, #{r['exports'].size} exports, #{r['funcNames'].size} top-level functions"

def esbuild(dir, entry, out, extra = [])
  args = [Umd::ESBUILD, File.join(dir, entry), "--bundle", "--format=iife", "--global-name=MaterialUI", "--outfile=#{out}",
          "--alias:react=#{dir}/shim_react.js", "--alias:react-dom=#{dir}/shim_react_dom.js", "--log-level=error", *extra]
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  _o, e, st = Open3.capture3(*args)
  ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
  abort e unless st.success?
  ms
end

ann = JSON.parse(ctx.eval("JSON.stringify((()=>{const a=Spike.annotateSrc(SRC); return {count:a.count, esm:Spike.toEsm(a.src).esm}})())"))
File.write(File.join(dir, "mui.esm.pure.js"), ann["esm"])
File.write(File.join(dir, "entry_used_pure.js"), "export { #{used.map { |n| n.to_json }.join(', ')} } from \"./mui.esm.pure.js\";\n")
puts "injected #{ann['count']} /* @__PURE__ */ annotations (optimistic)"
pure_names = r["funcNames"].map { |n| "--pure:#{n}" }
react_pure = r["reactNs"].flat_map { |ns| %w[forwardRef createContext memo lazy createElement].map { |m| "--pure:#{ns}.#{m}" } }
variants = {
  "all_exports.min"      => ["entry_all.js",  ["--minify"]],
  "used.nominify"        => ["entry_used.js", []],
  "used.min"             => ["entry_used.js", ["--minify"]],
  "used.min+purefn"      => ["entry_used.js", ["--minify", *pure_names, *react_pure]],
  "used.min+injectpure"  => ["entry_used_pure.js", ["--minify"]],
}
variants.each do |name, (entry, extra)|
  out = File.join(Umd::OUT, "mui.b1.#{name}.js")
  ms = esbuild(dir, entry, out, extra)
  s = File.read(out, encoding: "UTF-8")
  puts format("%-18s %8d B  gz %7d  %4d ms  (%.1f%% of original)", name, s.bytesize, Umd.gz(s), ms, 100.0 * s.bytesize / src.bytesize)
end
orig_min = Umd.vendor("material-ui")
puts "original: #{orig_min.bytesize} B gz #{Umd.gz(orig_min)}"
