# C: cross-UMD duplicated inner code. Structural fingerprints of every named function (identifiers anonymised, literals and
# property names kept), then bytes in a file that already occurred in an earlier corpus file.
require_relative "common"

MINSER = (ENV["MINSER"] || 60).to_i
ctx = Umd.spike_ctx
files = Umd::CORPUS - %w[babel-standalone] # 3 MB, shares nothing with the rest; keep the pass fast
markers = {
  "react-is"        => ['Symbol.for("react.module.reference")', "react.forward_ref"],
  "emotion"         => ["data-emotion"],
  "stylis"          => ["@-webkit-keyframes", "-webkit-box"],
  "prop-types"      => ["SECRET_DO_NOT_PASS_THIS_OR_YOU_WILL_BE_FIRED", "Failed prop type"],
  "clsx-ish"        => [],
  "babel-typeof"    => ['"function"==typeof Symbol&&"symbol"==typeof Symbol.iterator', "typeof Symbol===\"function\" && typeof Symbol.iterator === \"symbol\""],
  "scheduler"       => ["MessageChannel"],
  "tslib"           => ["Copyright (c) Microsoft Corporation"],
  "regenerator"     => ["regeneratorRuntime", "tryEntries"],
  "hoist-statics"   => ["getDerivedStateFromProps"],
  "react-dom-ref"   => ["__SECRET_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED"],
}
puts "marker counts per file (substring occurrences):"
puts format("%-20s %s", "file", markers.keys.reject { |k| markers[k].empty? }.join(" "))
files.each do |f|
  s = Umd.vendor(f)
  puts format("%-20s %s", f, markers.reject { |_, v| v.empty? }.map { |k, v| v.sum { |m| s.scan(m).size }.to_s.rjust(k.size) }.join(" "))
end

seen = {}
total_extra = 0
closed_extra = 0
groups = Hash.new { |h, k| h[k] = [] }
files.each do |f|
  src = Umd.vendor(f)
  ctx.eval("var SRC = #{src.to_json};")
  fps = JSON.parse(ctx.eval("JSON.stringify(Spike.fingerprints(SRC, #{MINSER}))"))
  dup_ranges = []
  closed_ranges = []
  fps.each do |e|
    groups[e["fp"]] << [f, e["end"] - e["start"], e["free"], src[e["start"], 90].gsub(/\s+/, " ")]
    next unless seen.key?(e["fp"]) && seen[e["fp"]] != f
    dup_ranges << [e["start"], e["end"]]
    closed_ranges << [e["start"], e["end"]] if e["free"].zero?
  end
  fps.each { |e| seen[e["fp"]] ||= f }
  union = ->(rs) { rs.sort.each_with_object([]) { |(s, e), acc| acc.last && s <= acc.last[1] ? acc.last[1] = [acc.last[1], e].max : acc << [s, e] }.sum { |s, e| e - s } }
  d = union.(dup_ranges)
  c = union.(closed_ranges)
  total_extra += d
  closed_extra += c
  puts format("%-20s functions>=#{MINSER}ser: %4d  bytes already present in an earlier file: %6d  of which closed (no free refs): %5d", f, fps.size, d, c)
end
puts "TOTAL redundant bytes: #{total_extra} (#{Umd.kb(total_extra)}); closed/extractable-without-rewrite: #{closed_extra} (#{Umd.kb(closed_extra)}); corpus size #{Umd.kb(files.sum { |f| Umd.vendor(f).bytesize })}"
puts "top shared function groups (copies in distinct files):"
groups.select { |_, v| v.map(&:first).uniq.size > 1 }.sort_by { |_, v| -v.map { |x| x[1] }.max }.first(12).each do |_, v|
  puts "  #{v.map(&:first).uniq.join('+')}  #{v.first[1]} B free=#{v.map { |x| x[2] }.uniq}  #{v.first[3][0, 80]}"
end
