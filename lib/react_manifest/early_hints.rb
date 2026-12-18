module ReactManifest
  # 103 Early Hints for the page's chunks, sent before the action renders, so the browser fetches them while the
  # server is still thinking. The list is what the layout tag will ship unless a view names a component the static scan
  # cannot see; a wrong hint costs a wasted fetch, never a broken page.
  # Always on: it does nothing where the server has no early hints support.
  module EarlyHints
    module_function

    # A before_action (Railtie). No-op where the server has no early hints support (rack.early_hints absent).
    def call(controller)
      request = controller.request
      return unless request.get_header("rack.early_hints") && Pipeline.native? && document_request?(request)

      key = "#{controller.controller_path}##{controller.action_name}"
      # The pin the view helpers use, so the tree is scanned once per request.
      pin = request.env["react_manifest.snapshot_pin"] ||= {}
      bundles = Pipeline.with_snapshot(pin) { Pipeline.bundles_for(Pipeline.static_roots(key)) }
      return if bundles.empty?

      # The URL the script tag will carry (relative_url_root, asset_host), or the browser fetches both.
      view = controller.view_context
      links = bundles.map { |bundle| "<#{view.javascript_path(bundle.url, extname: false)}>; rel=preload; as=script" }
      request.send_early_hints("link" => links.join(","))
    rescue StandardError => e
      Rails.logger&.warn("[ReactManifest] early hints skipped: #{e.message}")
    end

    # A page load, not an API call or a Turbolinks visit (an XHR, which ignores 103).
    def document_request?(request)
      request.get? && request.format.html? && !request.xhr? && !request.headers["Turbolinks-Referrer"]
    end
  end
end
