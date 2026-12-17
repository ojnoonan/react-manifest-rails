# B input: which MaterialUI members the host app uses (Acorn+JSX AST walk, not grep). Writes out/mui_used.json.
require_relative "common"

ctx = Umd.spike_ctx
used = Hash.new(0)
dynamic = []
aliases = []
fail_files = []
files = Dir[File.join(Umd::APP_JS, "**/*")].select { |f| File.file?(f) && f =~ /\.(js|jsx)(\.erb)?\z/ }
files.each do |f|
  src = File.read(f, encoding: "UTF-8")
  next unless src.include?("MaterialUI")
  r = JSON.parse(ctx.eval("JSON.stringify(Spike.usageOf(#{src.to_json}, 'MaterialUI', true))"))
  r["members"].each { |m| used[m] += 1 }
  dynamic << [f.sub(Umd::APP_JS + "/", ""), r["dynamic"].size] unless r["dynamic"].empty?
  aliases << [f.sub(Umd::APP_JS + "/", ""), r["aliases"]] unless r["aliases"].empty?
rescue MiniRacer::Error => e
  fail_files << [f.sub(Umd::APP_JS + "/", ""), e.message[0, 80]]
end
FileUtils.mkdir_p(Umd::OUT)
File.write(File.join(Umd::OUT, "mui_used.json"), JSON.pretty_generate(used.keys.sort))
grep = `grep -rhoE "MaterialUI\\.[A-Za-z_]+" "#{Umd::APP_JS}" | sort -u | sed 's/MaterialUI\\.//'`.split
puts "files scanned: #{files.size}, files mentioning MaterialUI parsed ok; parse failures: #{fail_files.size}"
fail_files.first(5).each { |f| puts "  fail #{f.inspect}" }
puts "distinct members used (AST): #{used.size}"
puts used.sort_by { |k, v| [-v, k] }.map { |k, v| "#{k}(#{v})" }.join(" ")
puts "members only via `MaterialUI.X` grep: #{grep.size}; AST-only extras (destructuring etc): #{(used.keys - grep).sort.inspect}"
puts "dynamic/escaping references (NS[expr], rest, bare pass): #{dynamic.inspect}"
puts "aliases (const M = MaterialUI): #{aliases.inspect}"
