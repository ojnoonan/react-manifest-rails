module ReactManifest
  # The native pipeline's half of ViewHelpers (config.pipeline == :native); see view_helpers.rb.
  module NativeViewHelpers
    private

    # --- native pipeline (config.pipeline == :native) ---

    # The layout tag. Names come from the react_component calls already rendered in this request
    # (the template renders before the layout) plus the roots the views of controller#action
    # statically mention, so a component added by a partial or a conditional still ships.
    def native_bundle_tag(html_options)
      request_store["react_manifest.bundle_tag_rendered"] = true
      return "".html_safe unless respond_to?(:controller_path, true) && controller_path
      return "".html_safe if defined?(::ActionMailer::Base) && controller.is_a?(::ActionMailer::Base) # mail

      bundles = native_snapshot do
        names = (native_names + ReactManifest::Pipeline.static_roots(native_page_key)).uniq
        ReactManifest::Pipeline.record_roots(native_page_key, names)
        ReactManifest::Pipeline.bundles_for(names)
      end
      native_bundles.concat(bundles)

      tags = [native_config_tag, native_track_tag]
      # Ahead of the chunks, so the error overlay catches what one throws while it loads.
      tags << native_script_tag(HotSwap::CLIENT_PATH, data: { cable: HotSwap.cable_url }) if hot_swap_client_needed?
      # The heal runtime goes in before the first app chunk: a file may read a name the static scan missed as it loads.
      # It is told which files this page's own chunks carry, so a read ahead of the chunk that defines a name waits for
      # that chunk instead of fetching and running the file a second time.
      carried = native_snapshot { ReactManifest::Pipeline.file_ids(bundles) }.join(",")
      heal = native_script_tag(native_snapshot { ReactManifest::Pipeline.heal_bundle }.url,
                               html_options.merge(data: (html_options[:data] || {}).merge(rm_files: carried)))
      bundles.each do |bundle|
        tags << native_script_tag(bundle.url, html_options)
        tags << heal if bundle.name == "runtime"
      end
      safe_join(tags, "\n")
    end

    # One value on every page that changes whenever any app or vendor file does: Turbolinks and Turbo reload a tab
    # whose tracked head elements differ from the new page's, so a deploy never leaves old and new chunks side by side.
    # (The chunks themselves are not tracked: a page lists the ones it needs, and those differ per page.)
    def native_track_tag
      tag(:meta, name: "react-manifest-digest", content: native_snapshot { ReactManifest::Pipeline.graph_digest },
                 data: { turbolinks_track: "reload", turbo_track: "reload" })
    end

    # A script tag of the gem's own: the app's CSP nonce when it has a nonce generator, so a strict policy lets it run.
    def native_script_tag(url, html_options)
      nonce = content_security_policy_nonce if respond_to?(:content_security_policy_nonce)
      html_options = html_options.merge(nonce: nonce) if nonce
      # EarlyHints already sends one list for the page; Rails would add a 103 per tag.
      javascript_include_tag(url, extname: false, preload_links_header: false, **html_options)
    end

    # The runtime's configuration: shell component and props, Turbolinks switch. Emitted ahead of the
    # bundles so it is parsed when the runtime script runs; JSON is escaped so it cannot close the tag.
    def native_config_tag
      config = ReactManifest.configuration
      props = config.app_shell_props
      props = props.call(self) if props.respond_to?(:call)
      attrs = { type: "application/json", id: "react-manifest-shell" }
      attrs[:data] = { component: config.app_shell, turbolinks: (false if config.turbolinks == false) }.compact
      content_tag(:script, ERB::Util.json_escape((props || {}).to_json).html_safe, attrs)
    end

    # Same markup as react-rails' component_mount.rb (data-react-class/props/cache-id, html options, block), written
    # here so the gem needs no react-rails. Prerendering is not supported: the mount runtime renders client-side.
    def native_react_component(*args, **kwargs, &block)
      name, props, options = kwargs.empty? ? args : [*args, kwargs]
      options = { tag: options } if options.is_a?(Symbol)
      options = (options || {}).dup
      props ||= {}
      raise ArgumentError, "react_component: prerender is not supported by the native pipeline" if options[:prerender]

      props = native_camelize(props) if options.fetch(:camelize_props, ReactManifest.configuration.camelize_props)
      data = bundle_tag_rendered? ? { react_persist: true } : {}
      data.merge!(options[:data] || {})
      data.merge!(react_class: name, react_props: (props.is_a?(String) ? props : props.to_json),
                  react_cache_id: "#{name}-0")
      html_options = { data: data }.merge(options.except(:tag, :prerender, :camelize_props, :data))
      html = content_tag(options[:tag] || :div, "", html_options, &block)
      native_component(name, html)
    end

    def native_camelize(props)
      case (json = props.as_json)
      when Hash then json.to_h { |key, value| [key.to_s.camelize(:lower), native_camelize(value)] }
      when Array then json.map { |item| native_camelize(item) }
      else json
      end
    end

    # Before the layout tag this only records the name; after it (layout chrome) a component whose files the tag
    # did not ship brings just the missing bundles.
    def native_component(name, html)
      names = native_names
      names << name.to_s unless names.include?(name.to_s)
      return html unless bundle_tag_rendered?

      extra = native_snapshot do
        ReactManifest::Pipeline.record_roots(native_page_key, names)
        ReactManifest::Pipeline.bundles_for(names, loaded: native_bundles)
      end
      tags = extra.map do |bundle|
        native_bundles << bundle
        native_script_tag(bundle.url, {})
      end
      tags.empty? ? html : safe_join(tags + [html])
    end

    def native_page_key
      action = respond_to?(:action_name, true) ? action_name : nil
      "#{controller_path if respond_to?(:controller_path, true)}##{action}"
    end

    # The tree is stat'ed once per request: every Pipeline call the request makes reuses that snapshot.
    def native_snapshot(&block)
      ReactManifest::Pipeline.with_snapshot(request_store["react_manifest.snapshot_pin"] ||= {}, &block)
    end

    def native_names
      request_store["react_manifest.native_names"] ||= []
    end

    def native_bundles
      request_store["react_manifest.native_bundles"] ||= []
    end
  end
end
