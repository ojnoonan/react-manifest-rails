# B2: Acorn top-level reachability shaker, run inside mini_racer (no esbuild). Writes out/mui.b2.<mode>.js
require_relative "common"

used = JSON.parse(File.read(File.join(Umd::OUT, "mui_used.json")))
ctx = Umd.spike_ctx
src = Umd.vendor("material-ui")
ctx.eval("var SRC = #{src.to_json}; var USED = #{used.to_json};")
%w[safe optimistic].each do |mode|
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  r = JSON.parse(ctx.eval("JSON.stringify((()=>{const r=Spike.shake(SRC, USED, {mode:#{mode.to_json}}); return {code:r.code, stats:r.stats}})())"))
  ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
  File.write(File.join(Umd::OUT, "mui.b2.#{mode}.js"), r["code"])
  puts "#{mode}: #{r['code'].bytesize} B (#{(100.0 * r['code'].bytesize / src.bytesize).round(1)}% of #{src.bytesize}), gz #{Umd.gz(r['code'])} vs #{Umd.gz(src)}, #{ms} ms"
  puts "  #{r['stats']}"
end

# Standalone cost of each used member (bytes kept when it is the only export), optimistic and safe.
%w[safe optimistic].each do |mode|
  sizes = used.map do |m|
    [m, ctx.eval("Spike.shake(SRC, [#{m.to_json}], {mode:#{mode.to_json}}).code.length")]
  end.sort_by { |_, s| s }
  med = sizes[sizes.size / 2]
  puts "standalone #{mode}: min #{sizes.first.inspect} median #{med.inspect} max #{sizes.last.inspect}; " \
       "cheapest 5 #{sizes.first(5).map { |n, s| "#{n}=#{s / 1024}K" }.join(' ')}; dearest 5 #{sizes.last(5).map { |n, s| "#{n}=#{s / 1024}K" }.join(' ')}"
end

# Negative control: a Box-only reduction must NOT contain Button (proves the harness can see missing members).
ctx.eval("var BOXONLY = Spike.shake(SRC, ['Box'], {mode:'optimistic'}).code;")
File.write(File.join(Umd::OUT, "mui.b2.boxonly.js"), ctx.eval("BOXONLY"))
puts "box-only optimistic: #{ctx.eval('BOXONLY.length')} B"
