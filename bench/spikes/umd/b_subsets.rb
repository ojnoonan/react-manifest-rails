# B correctness on subsets: reduce to a subset, render only that subset, compare with the original's output.
require_relative "common"

used = JSON.parse(File.read(File.join(Umd::OUT, "mui_used.json"))) - %w[styles]
ctx = Umd.spike_ctx
src = Umd.vendor("material-ui")
ctx.eval("var SRC = #{src.to_json};")
r = Umd.run_cases(File.join(Umd::VENDOR, "material-ui.js"), used, touched: true)
base = r["out"]
# a case may render other members (Select uses FormControl, MenuItem...): reduce to the closure of what each case touches
closure = ->(names) { names.flat_map { |n| r["touched"][n] }.uniq.select { |m| used.include?(m) } }
subsets = {
  "Box" => %w[Box], "Box+Typography+Button" => %w[Box Typography Button], "Select" => %w[Select], "Autocomplete" => %w[Autocomplete],
  "theme trio" => %w[ThemeProvider createTheme useTheme], "random20" => used.shuffle(random: Random.new(1)).first(20),
  "random40" => used.shuffle(random: Random.new(2)).first(40), "all 79" => used
}
bad = 0
%w[safe optimistic].each do |mode|
  subsets.each do |label, names0|
    names = closure.(names0)
    code = ctx.eval("Spike.shake(SRC, #{names.to_json}, {mode:#{mode.to_json}}).code")
    f = File.join(Umd::OUT, "subset.tmp.js")
    File.write(f, code)
    got = Umd.run_cases(f, names0)
    diff = names0.reject { |n| got[n] == base[n] }
    bad += diff.size
    puts format("%-10s %-24s %3d(+%d) members  %7d B (%4.1f%%)  identical %d/%d%s", mode, label, names0.size, names.size - names0.size, code.bytesize, 100.0 * code.bytesize / src.bytesize, names0.size - diff.size, names0.size, diff.empty? ? "" : " DIFF #{diff.inspect}")
  end
end
File.delete(File.join(Umd::OUT, "subset.tmp.js"))
puts "total diffs: #{bad}"
