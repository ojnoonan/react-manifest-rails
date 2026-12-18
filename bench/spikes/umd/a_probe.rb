# A (supplement): dynamic probe. Evaluate each UMD in V8 with stub externals and read what it actually defines on the global object.
# Gives the exact `provides` list that static analysis cannot (flat UMDs that `return` their export object). Needs no Node.
require_relative "common"

load_order = %w[react react-dom]
Umd::CORPUS.each do |name|
  next if name == "babel-standalone"
  ctx = MiniRacer::Context.new
  ctx.eval("var self=this, global=this, window=this; var navigator={userAgent:'x'}; var document={createElement:function(){return {style:{},setAttribute:function(){},appendChild:function(){}}},addEventListener:function(){},documentElement:{style:{}},querySelectorAll:function(){return []},head:{}};")
  ctx.eval(File.read(Umd::SERVER_JS, encoding: "UTF-8")) if name == "material-ui" || name == "react-draggable"
  ctx.eval("var ReactDOM = { createPortal: function(c){return c}, findDOMNode: function(){}, version:'x' };") if %w[material-ui react-draggable].include?(name)
  before = JSON.parse(ctx.eval("JSON.stringify(Object.getOwnPropertyNames(this))"))
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  begin
    ctx.eval(Umd.vendor(name))
    ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000).round
    added = JSON.parse(ctx.eval("JSON.stringify(Object.getOwnPropertyNames(this))")) - before
    detail = added.map do |g|
      n = ctx.eval("(function(){try{var v=this[#{g.to_json}]; return (v&&(typeof v=='object'||typeof v=='function')) ? Object.keys(v).length : -1}catch(e){return -2}}).call(this)")
      "#{g}(#{n >= 0 ? "#{n} keys" : 'primitive'})"
    end
    puts format("%-20s %4d ms  new globals: %s", name, ms, detail.join(" "))
  rescue MiniRacer::Error => e
    puts format("%-20s FAILED to evaluate headless: %s", name, e.message[0, 90])
  end
end
