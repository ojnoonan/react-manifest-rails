require "rails/railtie"

module ReactManifest
  class Railtie < Rails::Railtie
    # ----------------------------------------------------------------
    # In development, always regenerate manifests on boot so that files
    # added between restarts (e.g. via git merge) are picked up immediately.
    # The generator is idempotent — it skips writes when content is unchanged.
    # ----------------------------------------------------------------
    initializer "react_manifest.ensure_manifests", after: :load_config_initializers do
      next unless Rails.env.development?
      next if defined?(Rails::Console)

      config = ReactManifest.configuration
      if ReactManifest::Pipeline.native?(config) # generates nothing
        ReactManifest::SprocketsManifestPatcher.new(config).ensure_linked_dir!
        next
      end

      begin
        results = ReactManifest::Generator.new(config).run!
        written = results.count { |r| r[:status] == :written }
        if written.positive?
          done = "[ReactManifest] Boot generation complete: #{written} written"
          Rails.logger&.info(done)
          $stdout.puts(done) if config.stdout_logging?
        end
      rescue StandardError => e
        error = "[ReactManifest] Could not generate manifests on boot: #{e.message}"
        Rails.logger&.warn(error)
        $stdout.puts(error) if config.stdout_logging?
      end

      begin
        ReactManifest.reconcile_gitignore!(config)
      rescue StandardError => e
        Rails.logger&.warn("[ReactManifest] gitignore reconcile failed: #{e.message}")
      end
    end

    # Expose config as Rails.application.config.react_manifest
    config.react_manifest = ReactManifest.configuration

    # Keep generated manifests in a dedicated folder while preserving logical
    # asset names (ux_shared, ux_users, etc.) via an explicit Sprockets path.
    initializer "react_manifest.assets_path" do |app|
      next unless app.config.respond_to?(:assets)

      manifest_dir = ReactManifest.configuration.abs_manifest_dir
      app.config.assets.paths.delete(manifest_dir)
      app.config.assets.paths.unshift(manifest_dir)

      app.config.assets.configure do |env|
        next if ReactManifest::Pipeline.native? # native mode never touches react-rails
        next unless defined?(React::JSX::Processor)

        begin
          env.register_mime_type("application/jsx", extensions: [".jsx", ".js.jsx", ".es.jsx", ".es6.jsx"])
        rescue StandardError
          nil
        end

        begin
          env.register_transformer("application/jsx", "application/javascript", React::JSX::Processor)
        rescue StandardError
          nil
        end
      end
    end

    # ----------------------------------------------------------------
    # Start the file watcher in development
    # ----------------------------------------------------------------
    initializer "react_manifest.start_watcher" do
      next if defined?(Rails::Console)

      if Rails.env.development? && !ReactManifest::Watcher.running?
        begin
          ReactManifest::Watcher.start(ReactManifest.configuration)
          Rails.logger&.info("[ReactManifest] Development watcher is active") if ReactManifest.configuration.verbose?
        rescue StandardError => e
          Rails.logger.warn "[ReactManifest] Could not start file watcher: #{e.message}"
        end
      end
    end

    # Dev-only hot swap: long-poll endpoint + client script. Behind HostAuthorization (a rebound host gets 403 like any
    # page) and ahead of the executor, so the 25 s wait never holds the executor or the reload lock.
    initializer "react_manifest.hot_swap" do |app|
      next unless Rails.env.development?

      app.middleware.insert_before ActionDispatch::Executor, ReactManifest::HotSwap::Middleware
      # Only an app that loaded ActionCable itself; the gem never requires it.
      require "react_manifest/hot_swap_channel" if defined?(ActionCable::Engine)
      ReactManifest.warn_slow_execjs_runtime unless ReactManifest::Pipeline.native?
    end

    # Native bundles at /rm-assets, all environments. In production a precompiled public/assets/rm wins.
    initializer "react_manifest.native_server", after: :load_config_initializers do |app|
      next unless ReactManifest::Pipeline.native?

      public_dir = app.root.join("public/assets/rm").to_s if ReactManifest::Pipeline.frozen_tree?
      app.middleware.insert_before 0, ReactManifest::Pipeline::Server, public_dir: public_dir
    end

    # Early hints for the page's chunks (native only; EarlyHints skips itself otherwise).
    initializer "react_manifest.early_hints" do
      ActiveSupport.on_load(:action_controller_base) do
        before_action { |controller| ReactManifest::EarlyHints.call(controller) }
      end
    end

    # ----------------------------------------------------------------
    # Include react_bundle_tag in all ActionView templates
    # ----------------------------------------------------------------
    # After react-rails' own, or its react_component hides this one when the Gemfile lists react-rails last.
    initializer "react_manifest.view_helpers", after: "react_rails.setup_view_helpers" do
      ActiveSupport.on_load(:action_view) do
        include ReactManifest::ViewHelpers
      end
    end

    # ----------------------------------------------------------------
    # Hook manifest generation into assets:precompile
    # (safety net for CI/production — dev uses the watcher)
    #
    # Using prepend_actions so generation runs as a block before
    # Sprockets begins compiling, rather than as a Rake prerequisite
    # (which is subject to parallel task ordering under rake -j).
    # ----------------------------------------------------------------
    rake_tasks do
      load File.expand_path("../../tasks/react_manifest.rake", __dir__)

      # Both are no-ops unless their pipeline is active; config is not loaded yet when tasks are defined.
      # An app with no asset pipeline gem has no assets:precompile; deploy scripts still call it, so define it.
      Rake::Task.define_task("assets:precompile") unless Rake::Task.task_defined?("assets:precompile")
      precompile = Rake::Task["assets:precompile"]
      # After the asset pipeline's own work, in a fresh process: a .js.erb's asset_path reads the manifest the pipeline
      # just wrote, and this process loaded its copy before that. A failure fails assets:precompile.
      # Added by a prerequisite, when every gem has defined its tasks: the pipeline's action is added after this line
      # when the Gemfile lists it after this gem.
      last = Rake::Task.define_task("react_manifest:native:last") do
        precompile.enhance do
          next unless ReactManifest::Pipeline.native?

          ran = system(Gem.ruby, "-S", "rake", "react_manifest:native:precompile", chdir: Rails.root.to_s)
          raise "react_manifest:native:precompile failed" unless ran
        end
      end
      precompile.enhance(["react_manifest:generate", last.name])
    end
  end
end
