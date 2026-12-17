# Correctness: render every used MUI member through original and reduced builds, diff the output.
# usage: bundle exec ruby bench/spikes/umd/b_verify.rb out/mui.b2.safe.js [more files...]
require_relative "common"

used = JSON.parse(File.read(File.join(Umd::OUT, "mui_used.json"))) - %w[styles]
orig_path = File.join(Umd::VENDOR, "material-ui.js")
base = Umd.run_cases(orig_path, used)
errs = base.select { |_, v| v.start_with?("ERR") || v == "UNDEFINED" }
puts "original: #{used.size} cases, #{errs.size} errors/undefined in baseline #{errs.keys.inspect}"
puts "  non-trivial (>40 chars) outputs: #{base.count { |_, v| v.size > 40 }}; total output #{base.values.sum(&:size)} chars"

ARGV.each do |f|
  path = File.expand_path(f, Dir.pwd)
  got = Umd.run_cases(path, used)
  diff = used.reject { |n| got[n] == base[n] }
  puts "#{File.basename(f)}: #{used.size - diff.size}/#{used.size} identical#{diff.empty? ? '' : ' DIFF ' + diff.first(12).map { |n| "#{n}=#{got[n].to_s[0, 60].inspect}" }.join(' ')}"
end
