# D: V8 parse+eval cost (mini_racer, N=10 median) and bytes per page for MUI full vs reduced.
# A "page" = ux_shared (everything outside ux/app/) + one ux/app/<controller>/ directory, as the gem's bundles are laid out.
require_relative "common"

N = 10
ctx = Umd.spike_ctx
by_group = Hash.new { |h, k| h[k] = Set.new }
Dir[File.join(Umd::APP_JS, "**/*")].select { |f| File.file?(f) && f =~ /\.(js|jsx)\z/ && !f.include?("/ux_manifests/") && !f.include?("__rvb_preview__") && !f.end_with?(".bak") }.each do |f|
  src = File.read(f, encoding: "UTF-8")
  next unless src.include?("MaterialUI")
  rel = f.sub(Umd::APP_JS + "/", "")
  group = rel[%r{\Aux/app/([^/]+)/}, 1] || "shared"
  JSON.parse(ctx.eval("JSON.stringify(Spike.usageOf(#{src.to_json}, 'MaterialUI', true).members)")).each { |m| by_group[group] << m }
end
shared = by_group.delete("shared") || Set.new
pages = by_group.keys.sort.to_h { |c| [c, (shared | by_group[c]).to_a - %w[styles]] }
all_app = (shared | by_group.values.reduce(Set.new, :|)).to_a - %w[styles]
src = Umd.vendor("material-ui")
ctx.eval("var SRC = #{src.to_json};")
puts "shared uses #{shared.size} members; controllers: #{by_group.transform_values(&:size)}; whole app #{all_app.size}"

def shake(ctx, names, mode) = ctx.eval("Spike.shake(SRC, #{names.to_json}, {mode:#{mode.to_json}}).code")

def time_load(code)
  ts = Array.new(N) do
    c = Umd.render_ctx # React + ReactDOM stub preloaded, not timed
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c.eval(code)
    ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000)
  end
  Umd.median(ts)
end

def time_parse(code)
  ts = Array.new(N) do
    c = MiniRacer::Context.new
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    c.eval("var __f = function(){" + code + "\n}") # compile only, never runs
    ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000)
  end
  Umd.median(ts)
end

rows = []
rows << ["full (original)", src]
rows << ["B2 safe, whole-app set (#{all_app.size})", shake(ctx, all_app, "safe")]
rows << ["B2 optimistic, whole-app set (#{all_app.size})", shake(ctx, all_app, "optimistic")]
b1 = File.join(Umd::OUT, "mui.b1.used.min+injectpure.js")
rows << ["B1 esbuild+injected PURE, whole-app set", File.read(b1, encoding: "UTF-8")] if File.exist?(b1)
pages.each { |c, names| rows << ["B2 optimistic, page #{c} (#{names.size})", shake(ctx, names, "optimistic")] }

puts format("%-52s %9s %8s %9s %9s", "variant", "raw", "gzip", "parse ms", "eval ms")
base = nil
rows.each do |name, code|
  parse = time_parse(code)
  ev = time_load(code)
  base ||= [code.bytesize, ev]
  puts format("%-52s %9d %8d %9.1f %9.1f   (%.0f%% bytes, %.0f%% eval)", name, code.bytesize, Umd.gz(code), parse, ev, 100.0 * code.bytesize / base[0], 100.0 * ev / base[1])
end
