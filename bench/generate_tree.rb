# Deterministic synthetic ux tree: 150 shared files + 350 controller components.
#   ruby bench/generate_tree.rb /path/to/rails_root [seed]
# Layout matches the gem defaults: <root>/app/assets/javascripts/ux/{components,hooks,lib,app/<ctrl>}.
require "fileutils"

module BenchTree
  SHARED_DIRS = { "components/buttons" => 20, "components/forms" => 25, "components/data" => 25,
                  "components/feedback" => 15, "components/layout" => 15 }.freeze # 100 components
  N_HOOKS = 25
  N_LIBS  = 25
  CONTROLLERS = %w[users orders products reports settings admin auth billing invoices teams projects tasks inbox
                   calendar files audit webhooks plans coupons shipping].freeze # 20 dirs, 17-18 files each = 350

  WORDS = %w[Primary Danger Link Icon Text Select Date Range Switch Table Row Cell Card Badge Toast Modal Drawer
             Tabs Menu Nav Header Footer Sidebar Panel Chip Tag Avatar Tooltip Popover Banner Alert Spinner
             Progress Stepper Slider Upload Search Filter Sort Page Grid List Tree Chart Stat Kpi Form Field].freeze
  VIEWS = %w[Index Show Edit Summary Filters Timeline Activity Header Detail Editor Sidebar Toolbar Stats].freeze

  module_function

  def generate(root, seed: 42)
    rng = Random.new(seed)
    base = File.join(root, "app/assets/javascripts/ux")
    FileUtils.rm_rf(base)
    shared = SHARED_DIRS.flat_map do |dir, n|
      Array.new(n) { |i| [dir, "#{WORDS[i % WORDS.size]}#{dir.split('/').last.capitalize.chomp('s')}#{i}"] }
    end
    names = shared.map(&:last)
    hooks = Array.new(N_HOOKS) { |i| "use#{WORDS[i % WORDS.size]}#{i}" }
    libs  = Array.new(N_LIBS)  { |i| "#{WORDS[(i * 3) % WORDS.size].downcase}Helpers#{i}" }

    shared.each { |dir, name| write(base, dir, name, component(name, [], hooks.sample(1, random: rng), [], rng)) }
    hooks.each  { |h| write(base, "hooks", h, hook(h, rng)) }
    libs.each   { |l| write(base, "lib", l, lib(l, rng)) }

    CONTROLLERS.each_with_index do |area, ci|
      (17 + (ci < 10 ? 1 : 0)).times do |i|
        name = "#{area.capitalize}#{VIEWS[i % VIEWS.size]}#{i}"
        uses = names.sample(2 + rng.rand(4), random: rng) # 2..5 shared components
        write(base, "app/#{area}", name,
              component(name, uses, hooks.sample(1 + rng.rand(2), random: rng), libs.sample(1 + rng.rand(2), random: rng), rng))
      end
    end
    root
  end

  def write(base, dir, name, src)
    path = File.join(base, dir, "#{name.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase}.jsx")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, src)
  end

  def component(name, uses, hooks, libs, rng)
    handlers = Array.new(rng.rand(3..22)) do |i|
      "  const handle#{i} = (e) => {\n    e.preventDefault();\n    setCount((c) => c + #{i + 1});\n    setLabel('#{name} action #{i}');\n  };\n"
    end
    rows = Array.new(rng.rand(1..20)) do |i|
      "        <li key={#{i}} className=\"row row-#{i}\">{props.items[#{i}] && props.items[#{i}].title}</li>\n"
    end
    kids = uses.map { |u| "      <#{u} value={count} label={label} onClick={handle0} />\n" }
    hook_lines = hooks.map { |h| "  const #{h.sub(/\Ause/, '').downcase}State = #{h}(props.id);\n" }
    lib_lines = libs.map { |l| "  const #{l}Out = #{l}.format(props.value, { locale: 'en' });\n" }
    <<~JS
      // #{name}: synthetic benchmark component.
      const #{name} = (props) => {
        const { useState, useEffect } = React;
        const [count, setCount] = useState(0);
        const [label, setLabel] = useState('#{name}');
      #{hook_lines.join}#{lib_lines.join}
        useEffect(() => {
          document.title = label + ' (' + count + ')';
        }, [count, label]);

      #{handlers.join("\n")}
        return (
          <section className="#{name.downcase}" data-count={count}>
            <h2>{label}</h2>
      #{kids.join}      <ul>
      #{rows.join}      </ul>
          </section>
        );
      };
    JS
  end

  def hook(name, rng)
    body = Array.new(rng.rand(36..110)) { |i| "  const [v#{i}, setV#{i}] = useState(#{i});\n" }
    "const #{name} = (id) => {\n  const { useState, useEffect } = React;\n#{body.join}  useEffect(() => { setV0(id); }, [id]);\n  return { v0, setV0 };\n};\n"
  end

  def lib(name, rng)
    fns = Array.new(rng.rand(35..110)) { |i| "  fn#{i}: (x) => (x == null ? '' : String(x) + '#{i}'),\n" }
    cap = "#{name[0].upcase}#{name[1..]}"
    "const #{cap} = {\n  format: (v, o) => (v == null ? '' : String(v)),\n#{fns.join}};\nconst #{name} = #{cap};\n"
  end
end

BenchTree.generate(ARGV[0], seed: (ARGV[1] || 42).to_i) if $PROGRAM_NAME == __FILE__ && ARGV[0]
