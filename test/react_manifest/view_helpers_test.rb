require "test_helper"
require "action_view"

# Shared helper to build the fake view base class used across ViewHelpers tests.
module ViewHelperClassBuilder
  def base_class
    @base_class ||= Class.new do
      # Same arity as react-rails: trailing keywords arrive as the options hash.
      def react_component(name, _props = {}, options = {})
        marks = (options[:data] || {}).map { |k, v| " data-#{k.to_s.tr('_', '-')}=\"#{v}\"" }.join
        "<div data-react-component='#{name}'#{marks}></div>"
      end

      def javascript_include_tag(*names, **opts)
        marks = (opts[:data] || {}).compact.map { |k, v| " data-#{k.to_s.tr('_', '-')}=\"#{v}\"" }.join
        names.map { |name| "<script src='#{name}.js'#{marks}></script>" }.join
      end

      def safe_join(parts, sep = "")
        parts.join(sep)
      end
    end
  end

  def host_class
    @host_class ||= Class.new(base_class) { include ReactManifest::ViewHelpers }
  end

  def host_with_bundle_tag_class
    @host_with_bundle_tag_class ||= Class.new(base_class) do
      include ReactManifest::ViewHelpers

      attr_reader :controller_path

      def initialize(ctrl)
        super()
        @controller_path = ctrl
      end

      def respond_to?(sym, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
        sym == :controller_path || super
      end
    end
  end

  # Unlike host_with_bundle_tag_class, this simulates a real Rails view context
  # where `request` is available — matching production, where react_bundle_tag
  # and react_component share the same request.env across the layout + template.
  def host_with_view_flow_class
    @host_with_view_flow_class ||= Class.new(host_with_request_class) do
      attr_reader :view_flow

      def initialize(ctrl)
        super
        @view_flow = ActionView::OutputFlow.new
      end

      def respond_to?(sym, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
        sym == :view_flow || super
      end
    end
  end

  def host_with_request_class
    @host_with_request_class ||= Class.new(base_class) do
      include ReactManifest::ViewHelpers

      attr_reader :controller_path, :request

      def initialize(ctrl)
        super()
        @controller_path = ctrl
        @request = Struct.new(:env).new({})
      end

      def respond_to?(sym, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
        %i[controller_path request].include?(sym) || super
      end
    end
  end
end

# Tests for ReactManifest module methods that require manifests to already be generated.
# rubocop:disable Metrics/ClassLength
class ReactManifestModuleTest < ReactManifestTest
  include ViewHelperClassBuilder

  def setup
    super
    @config = ReactManifest.configuration
    ReactManifest::Generator.new(@config).run!
  end

  # --- component_maps memoization ---

  def test_tree_classifier_runs_only_once_for_multiple_resolve_calls
    call_count = 0
    original_new = ReactManifest::TreeClassifier.method(:new)
    ReactManifest::TreeClassifier.define_singleton_method(:new) do |*args, &blk|
      call_count += 1
      original_new.call(*args, &blk)
    end

    10.times { ReactManifest.resolve_bundles_for_component_direct("UsersIndex") }

    assert_equal 1, call_count
  ensure
    begin
      ReactManifest::TreeClassifier.singleton_class.remove_method(:new)
    rescue StandardError
      nil
    end
  end

  def test_tree_classifier_reruns_after_reset
    call_count = 0
    original_new = ReactManifest::TreeClassifier.method(:new)
    ReactManifest::TreeClassifier.define_singleton_method(:new) do |*args, &blk|
      call_count += 1
      original_new.call(*args, &blk)
    end

    ReactManifest.resolve_bundles_for_component_direct("UsersIndex")
    ReactManifest.reset!
    fixture_config(@tmpdir)
    ReactManifest.resolve_bundles_for_component_direct("UsersIndex")

    assert_equal 2, call_count
  ensure
    begin
      ReactManifest::TreeClassifier.singleton_class.remove_method(:new)
    rescue StandardError
      nil
    end
  end

  # --- component_maps cache key invalidation ---

  def test_extensions_mutation_without_reset_reflects_newly_scanned_component
    tsx_dir = Rails.root.join("app/assets/javascripts/ux/app/users")
    File.write(tsx_dir.join("users_ts_component.tsx"),
               "var UsersTsComponent = function() { return React.createElement('div'); };")

    ReactManifest.resolve_bundles_for_component_direct("UsersIndex")

    ReactManifest.configure { |c| c.extensions = %w[js jsx ts tsx] }

    bundles = ReactManifest.resolve_bundles_for_component_direct("UsersTsComponent")
    assert_equal %w[ux_manifests/ux_shared ux_manifests/ux_users], bundles
  end

  def test_always_include_mutation_without_reset_is_reflected_in_resolve_bundles
    ReactManifest.resolve_bundles_for_component_direct("UsersIndex")

    main_path = File.join(@config.abs_manifest_dir, "ux_main.js")
    File.write(main_path, "// AUTO-GENERATED\n//= require ux_shared\n")
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }

    bundles = ReactManifest.resolve_bundles("users")
    assert_includes bundles, "ux_manifests/ux_main"
  end

  def test_exclude_paths_mutation_without_reset_does_not_break_component_resolution
    ReactManifest.resolve_bundles_for_component_direct("UsersIndex")

    ReactManifest.configure { |c| c.exclude_paths = %w[react react_dev vendor custom_exclude] }

    bundles = ReactManifest.resolve_bundles_for_component_direct("UsersIndex")
    assert_equal %w[ux_manifests/ux_shared ux_manifests/ux_users], bundles
  end

  # --- resolve_bundles ---

  def test_resolve_bundles_includes_controller_specific_bundle_when_it_exists
    bundles = ReactManifest.resolve_bundles("notifications")
    assert_includes bundles, "ux_manifests/ux_notifications"
  end

  def test_resolve_bundles_returns_only_shared_for_controller_with_no_jsx
    bundles = ReactManifest.resolve_bundles("sessions")
    refute_includes bundles, "ux_sessions"
  end

  def test_resolve_bundles_includes_always_include_bundles_when_configured
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }
    bundles = ReactManifest.resolve_bundles("notifications")
    assert_includes bundles, "ux_manifests/ux_main"
  end

  def test_resolve_bundles_returns_only_shared_when_no_controller_bundle_and_no_always_include
    ReactManifest.configure { |c| c.always_include = [] }
    bundles = ReactManifest.resolve_bundles("sessions")
    assert_equal %w[ux_manifests/ux_shared], bundles
  end

  def test_resolve_bundles_falls_back_from_ux_admin_users_to_ux_admin
    admin_path = File.join(@config.abs_output_dir, "ux_admin.js")
    File.write(admin_path, "// AUTO-GENERATED\n//= require ux_shared\n")

    bundles = ReactManifest.resolve_bundles("admin/users")
    assert_includes bundles, "ux_admin"
    refute_includes bundles, "ux_admin_users"
  end

  def test_resolve_bundles_prefers_ux_admin_users_over_ux_admin_when_both_exist
    admin_users_path = File.join(@config.abs_output_dir, "ux_admin_users.js")
    admin_path       = File.join(@config.abs_output_dir, "ux_admin.js")
    File.write(admin_users_path, "// AUTO-GENERATED\n//= require ux_shared\n")
    File.write(admin_path,       "// AUTO-GENERATED\n//= require ux_shared\n")

    bundles = ReactManifest.resolve_bundles("admin/users")
    assert_includes bundles, "ux_admin_users"
  end

  def test_resolve_bundles_tries_leaf_segment_for_deeply_nested_controllers
    reports_path = File.join(@config.abs_output_dir, "ux_reports.js")
    File.write(reports_path, "// AUTO-GENERATED\n//= require ux_shared\n")

    bundles = ReactManifest.resolve_bundles("admin/dashboard/reports")
    assert_includes bundles, "ux_reports"
  end

  def test_resolve_bundles_returns_only_shared_for_empty_string_controller
    bundles = ReactManifest.resolve_bundles("")
    assert_equal %w[ux_manifests/ux_shared], bundles
  end

  def test_resolve_bundles_does_not_include_nonexistent_bundle
    bundles = ReactManifest.resolve_bundles("ghost_controller")
    refute_includes bundles, "ux_ghost_controller"
  end

  # --- resolve_bundle_for_component ---

  def test_resolve_bundle_for_component_maps_known_controller_component_to_bundle
    assert_equal "ux_manifests/ux_users", ReactManifest.resolve_bundle_for_component("UsersIndex")
  end

  def test_resolve_bundle_for_component_returns_nil_for_unknown_symbol
    assert_nil ReactManifest.resolve_bundle_for_component("UserSignInForm")
  end

  def test_resolve_bundle_for_component_returns_nil_for_blank_name
    assert_nil ReactManifest.resolve_bundle_for_component("")
  end

  def test_resolve_bundle_for_component_maps_symbol_from_non_controller_aligned_dir
    dir = Rails.root.join("app/assets/javascripts/ux/app/user_session")
    FileUtils.mkdir_p(dir)
    File.write(dir.join("user_sign_in_form.js.jsx"), "const UserSignInForm = () => <div />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal "ux_manifests/ux_user_session",
                 ReactManifest.resolve_bundle_for_component("UserSignInForm")
  end

  # --- resolve_bundles_for_component ---

  def test_resolve_bundles_for_component_includes_dependent_controller_bundles
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/user_session")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/account")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("user_sign_in_form.js.jsx"), "const UserSignInForm = () => <div />;\n")
    File.write(app_dir.join("account_show.js.jsx"), "const AccountShow = () => <UserSignInForm />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_user_session ux_manifests/ux_account],
                 ReactManifest.resolve_bundles_for_component("AccountShow")
  end

  def test_resolve_bundles_for_component_resolves_cross_controller_dependencies
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"), "const MainIndex = () => <DesignVariableShow />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_design_variables ux_manifests/ux_main],
                 ReactManifest.resolve_bundles_for_component("MainIndex")
  end

  def test_resolve_bundles_for_component_does_not_include_unrelated_bundle_on_name_collision
    # "builder" sorts before "users" and defines its own generic "Show" component —
    # this mirrors an app-builder/rvb style tool defining common CRUD-ish names.
    builder_dir = Rails.root.join("app/assets/javascripts/ux/app/builder")
    FileUtils.mkdir_p(builder_dir)
    File.write(builder_dir.join("builder_show.js.jsx"), "const Show = () => <div className=\"builder\" />;\n")

    # users/ defines its OWN "Show" component in a sibling file and renders it
    # from a second file in the same bundle — an ordinary same-bundle reference.
    users_dir = Rails.root.join("app/assets/javascripts/ux/app/users")
    File.write(users_dir.join("users_show.js.jsx"), "const Show = () => <div className=\"users\" />;\n")
    File.write(users_dir.join("users_detail.js.jsx"), "const UsersDetail = () => <Show />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_users],
                 ReactManifest.resolve_bundles_for_component("UsersDetail")
  end

  def test_isolated_app_dirs_prevents_plain_text_false_positive_from_leaking_via_component_resolution
    ReactManifest.configure { |c| c.isolated_app_dirs = ["rvb"] }

    rvb_dir = Rails.root.join("app/assets/javascripts/ux/app/rvb")
    FileUtils.mkdir_p(rvb_dir)
    File.write(rvb_dir.join("rvb_show.js.jsx"), "const Show = () => <div>Builder preview</div>;\n")

    users_dir = Rails.root.join("app/assets/javascripts/ux/app/users")
    File.write(users_dir.join("users_index.js.jsx"), "const UsersIndex = () => <button>Show More</button>;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_users],
                 ReactManifest.resolve_bundles_for_component("UsersIndex")
  end

  def test_resolve_bundles_for_component_resolves_component_passed_as_jsx_prop
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost contentComponent={DesignVariableShow} />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_design_variables ux_manifests/ux_main],
                 ReactManifest.resolve_bundles_for_component("MainIndex")
  end

  def test_resolve_bundles_for_component_resolves_component_passed_as_object_value
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost options={{ component: DesignVariableShow }} />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_design_variables ux_manifests/ux_main],
                 ReactManifest.resolve_bundles_for_component("MainIndex")
  end

  def test_resolve_bundles_for_component_resolves_components_in_arrays
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost components={[DesignVariableShow]} />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_design_variables ux_manifests/ux_main],
                 ReactManifest.resolve_bundles_for_component("MainIndex")
  end

  def test_resolve_bundles_for_component_resolves_array_components_on_separate_lines
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"), <<~JS)
      const MainIndex = () => <WidgetHost components={[
        DesignVariableShow,
      ]} />;
    JS

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_design_variables ux_manifests/ux_main],
                 ReactManifest.resolve_bundles_for_component("MainIndex")
  end

  # --- resolve_bundles_for_component_direct ---

  def test_resolve_bundles_for_component_direct_returns_shared_and_direct_bundle
    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_shared ux_manifests/ux_users],
                 ReactManifest.resolve_bundles_for_component_direct("UsersIndex")
  end

  def test_resolve_bundles_for_component_direct_includes_always_include_bundles
    # always_include bundles are delivered on every page as their own <script>
    # tag; the react_component path (which does not go through resolve_bundles)
    # must emit them too, so always_include symbols are available without being
    # inlined into controller manifests.
    File.write(File.join(@config.abs_manifest_dir, "ux_main.js"),
               "// AUTO-GENERATED\n//= require ux_shared\n")
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }

    assert_equal %w[ux_manifests/ux_shared ux_manifests/ux_main ux_manifests/ux_users],
                 ReactManifest.resolve_bundles_for_component_direct("UsersIndex")
  end

  def test_resolve_bundles_for_component_direct_does_not_include_transitive_deps
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/user_session")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/account")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("user_sign_in_form.js.jsx"), "const UserSignInForm = () => <div />;\n")
    File.write(app_dir.join("account_show.js.jsx"), "const AccountShow = () => <UserSignInForm />;\n")

    ReactManifest::Generator.new(@config).run!

    assert_equal %w[ux_manifests/ux_shared ux_manifests/ux_account],
                 ReactManifest.resolve_bundles_for_component_direct("AccountShow")
  end
end
# rubocop:enable Metrics/ClassLength

# Tests for the ReactManifest::ViewHelpers module mixed into a view-like object.
class ViewHelpersTest < ReactManifestTest
  include ViewHelperClassBuilder

  def setup
    super
    @config = ReactManifest.configuration
    ReactManifest::Generator.new(@config).run!
  end

  def test_prepends_resolved_ux_bundle_when_rendering_react_component
    html = host_class.new.react_component("UsersIndex")
    assert_includes html, "ux_users.js"
    assert_includes html, "data-react-component='UsersIndex'"
  end

  def test_does_not_duplicate_component_bundle_for_repeated_calls
    view = host_class.new
    first  = view.react_component("UsersIndex")
    second = view.react_component("UsersIndex")

    assert_includes first, "ux_users.js"
    refute_includes second, "ux_users.js"
  end

  def test_injects_only_direct_bundle_for_cross_controller_component_usage
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/user_session")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/account")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("user_sign_in_form.js.jsx"), "const UserSignInForm = () => <div />;\n")
    File.write(app_dir.join("account_show.js.jsx"), "const AccountShow = () => <UserSignInForm />;\n")

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("AccountShow")
    assert_includes html, "ux_account.js"
    refute_includes html, "ux_user_session.js"
  end

  def test_injects_only_direct_bundle_when_main_uses_design_variable_show
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"), "const MainIndex = () => <DesignVariableShow />;\n")

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("MainIndex")
    assert_includes html, "ux_main.js"
    refute_includes html, "ux_design_variables.js"
  end

  def test_injects_only_direct_bundle_when_component_passed_as_jsx_prop
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost contentComponent={DesignVariableShow} />;\n")

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("MainIndex")
    assert_includes html, "ux_main.js"
    refute_includes html, "ux_design_variables.js"
  end

  def test_injects_only_direct_bundle_when_component_passed_as_object_value
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost options={{ component: DesignVariableShow }} />;\n")

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("MainIndex")
    assert_includes html, "ux_main.js"
    refute_includes html, "ux_design_variables.js"
  end

  def test_injects_only_direct_bundle_when_components_passed_in_arrays
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"),
               "const MainIndex = () => <WidgetHost components={[DesignVariableShow]} />;\n")

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("MainIndex")
    assert_includes html, "ux_main.js"
    refute_includes html, "ux_design_variables.js"
  end

  def test_injects_only_direct_bundle_when_array_components_on_separate_lines
    dep_dir = Rails.root.join("app/assets/javascripts/ux/app/design_variables")
    app_dir = Rails.root.join("app/assets/javascripts/ux/app/main")
    FileUtils.mkdir_p(dep_dir)
    FileUtils.mkdir_p(app_dir)

    File.write(dep_dir.join("design_variable_show.js.jsx"), "const DesignVariableShow = () => <div />;\n")
    File.write(app_dir.join("main_index.js.jsx"), <<~JS)
      const MainIndex = () => <WidgetHost components={[
        DesignVariableShow,
      ]} />;
    JS

    ReactManifest::Generator.new(@config).run!

    html = host_class.new.react_component("MainIndex")
    assert_includes html, "ux_main.js"
    refute_includes html, "ux_design_variables.js"
  end

  def test_react_bundle_tag_and_react_component_do_not_re_emit_shared_bundles
    view = host_with_bundle_tag_class.new("users")

    bundle_html = view.react_bundle_tag
    assert_includes bundle_html, "ux_users.js"

    component_html = view.react_component("UsersIndex")
    refute_includes component_html, "ux_users.js"
    assert_includes component_html, "data-react-component='UsersIndex'"
  end

  def test_react_bundle_tag_injects_hot_swap_client_only_in_development_and_once
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("development"))
    view = host_with_bundle_tag_class.new("users")

    tag = view.react_bundle_tag

    assert_operator tag.index("__react_manifest/client.js"), :<, tag.index("ux_users.js"), "before the bundles"
    refute_includes view.react_bundle_tag, "__react_manifest"
  end

  def test_react_bundle_tag_gives_the_client_the_cable_url_only_when_there_is_one
    Rails.stubs(:env).returns(FakeRails::FakeEnv.new("development"))
    ReactManifest::HotSwap.stubs(:cable_url).returns("/cable")

    assert_includes host_with_bundle_tag_class.new("users").react_bundle_tag, "data-cable=\"/cable\""

    ReactManifest::HotSwap.stubs(:cable_url).returns(nil)

    refute_includes host_with_bundle_tag_class.new("users").react_bundle_tag, "data-cable"
  end

  def test_react_bundle_tag_has_no_hot_swap_client_outside_development
    view = host_with_bundle_tag_class.new("users")

    refute_includes view.react_bundle_tag, "__react_manifest"
  end

  def test_react_component_emits_always_include_bundle_tag
    # Without a react_bundle_tag in the layout, react_component must still deliver
    # always_include bundles so their symbols are on the page (the reason the
    # 0.2.24 inline existed — now served by a tag instead).
    File.write(File.join(@config.abs_manifest_dir, "ux_main.js"),
               "// AUTO-GENERATED\n//= require ux_shared\n")
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }

    html = host_class.new.react_component("UsersIndex")
    assert_includes html, "ux_main.js"
    assert_includes html, "ux_users.js"
    assert_includes html, "data-react-component='UsersIndex'"
  end

  def test_react_component_still_injects_bundle_for_unrelated_component_after_bundle_tag_renders
    # A host page (e.g. a haml view with no ux/app/host dir of its own) renders
    # react_bundle_tag in the layout, then calls react_component for a totally
    # unrelated component living in its own app dir ("network"). The network
    # bundle was never part of react_bundle_tag's resolution (it's neither the
    # shared bundle nor named after the current controller), so it must still
    # be injected by react_component itself.
    network_dir = Rails.root.join("app/assets/javascripts/ux/app/network")
    FileUtils.mkdir_p(network_dir)
    File.write(network_dir.join("network_widget.js.jsx"), "const Network = () => <div />;\n")
    ReactManifest::Generator.new(@config).run!

    view = host_with_request_class.new("host")

    bundle_html = view.react_bundle_tag
    refute_includes bundle_html, "ux_network.js"

    component_html = view.react_component("Network")
    assert_includes component_html, "ux_network.js"
  end
  # --- hoisting inline bundle tags into react_bundle_tag (the head) ---

  def render_template_then_layout(view, ctrl_components)
    body = ctrl_components.map { |c| view.react_component(c) }.join
    view.view_flow.set(:layout, body)
    head = view.react_bundle_tag
    [head, view.view_flow.get(:layout)]
  end

  def scripts(html)
    html.scan(/src='([^']+)'/).flatten.map { |src| File.basename(src, ".js.js") }
  end

  def test_react_bundle_tag_hoists_inline_bundle_tags_out_of_the_template
    File.write(File.join(@config.abs_manifest_dir, "ux_main.js"),
               "// AUTO-GENERATED\n//= require ux_shared\n")
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }
    view = host_with_view_flow_class.new("users")

    head, body = render_template_then_layout(view, %w[UsersIndex UsersIndex])

    assert_equal %w[ux_shared ux_main ux_users], scripts(head)
    refute_includes body, "<script"
    assert_includes body, "data-react-component='UsersIndex'"
    assert_predicate body, :html_safe?
  end

  def test_hoisted_head_tags_carry_no_marker_and_match_across_pages
    view = host_with_view_flow_class.new("users")
    head, = render_template_then_layout(view, %w[UsersIndex])
    refute_includes head, "data-react-manifest"

    other = host_with_view_flow_class.new("users")
    other_head, = render_template_then_layout(other, [])
    assert_equal head, other_head
  end

  def test_react_bundle_tag_hoists_from_content_for_buffers_too
    view = host_with_view_flow_class.new("users")
    view.view_flow.set(:sidebar, view.react_component("UsersIndex"))

    head = view.react_bundle_tag

    assert_includes scripts(head), "ux_users"
    refute_includes view.view_flow.get(:sidebar), "<script"
  end

  def test_hoisted_order_is_controller_bundle_before_other_component_bundles
    network_dir = Rails.root.join("app/assets/javascripts/ux/app/network")
    FileUtils.mkdir_p(network_dir)
    File.write(network_dir.join("network_widget.js.jsx"), "const Network = () => <div />;\n")
    ReactManifest::Generator.new(@config).run!
    view = host_with_view_flow_class.new("users")

    head, body = render_template_then_layout(view, %w[Network UsersIndex])

    assert_equal %w[ux_shared ux_users ux_network], scripts(head)
    refute_includes body, "<script"
  end

  def test_without_react_bundle_tag_inline_tags_stay_in_the_template
    view = host_with_view_flow_class.new("users")
    body = view.react_component("UsersIndex")
    view.view_flow.set(:layout, body)

    assert_includes view.view_flow.get(:layout), "ux_users.js"
  end
end

# Turbolinks 5 only tracks data-turbolinks-track="reload"; only the shared bundle gets it.
class ViewHelpersTrackingTest < ReactManifestTest
  include ViewHelperClassBuilder

  TRACK = 'data-turbolinks-track="reload"'.freeze

  def setup
    super
    ReactManifest::Generator.new(ReactManifest.configuration).run!
  end

  def tag_for(html, bundle)
    html.scan(%r{<script[^>]*src='[^']*#{bundle}\.js\.js'[^>]*></script>}).first.to_s
  end

  def page_head(components)
    view = host_with_view_flow_class.new("users")
    view.view_flow.set(:layout, components.map { |c| view.react_component(c) }.join)
    view.react_bundle_tag
  end

  def test_react_bundle_tag_tracks_only_the_shared_bundle
    File.write(File.join(ReactManifest.configuration.abs_manifest_dir, "ux_main.js"),
               "// AUTO-GENERATED\n//= require ux_shared\n")
    ReactManifest.configure { |c| c.always_include = ["ux_main"] }

    head = host_with_bundle_tag_class.new("users").react_bundle_tag

    assert_includes tag_for(head, "ux_shared"), TRACK
    assert_includes head, "ux_main.js"
    refute_includes tag_for(head, "ux_main"), "turbolinks"
    refute_includes tag_for(head, "ux_users"), "turbolinks"
  end

  def test_component_inline_tags_are_not_tracked
    refute_includes host_class.new.react_component("UsersIndex"), "turbolinks"
  end

  def test_hoisted_shared_bundle_is_tracked_in_head
    head = page_head(%w[UsersIndex])

    assert_includes tag_for(head, "ux_shared"), TRACK
    refute_includes tag_for(head, "ux_users"), "turbolinks"
  end

  def test_tracked_shared_tag_is_identical_across_pages
    assert_equal tag_for(page_head(%w[UsersIndex]), "ux_shared"), tag_for(page_head([]), "ux_shared")
  end
end

# A component rendered after react_bundle_tag is in the layout body (page chrome).
class ViewHelpersPersistTest < ReactManifestTest
  include ViewHelperClassBuilder

  def setup
    super
    ReactManifest::Generator.new(ReactManifest.configuration).run!
  end

  def test_component_rendered_before_react_bundle_tag_is_not_marked_persistent
    view = host_with_request_class.new("users")
    html = view.react_component("UsersIndex")
    view.react_bundle_tag

    refute_includes html, "data-react-persist"
  end

  def test_component_rendered_after_react_bundle_tag_is_marked_persistent
    view = host_with_request_class.new("users")
    view.react_bundle_tag

    assert_includes view.react_component("UsersIndex"), 'data-react-persist="true"'
  end

  def test_persist_marker_keeps_caller_data_with_positional_options
    view = host_with_request_class.new("users")
    view.react_bundle_tag

    html = view.react_component("UsersIndex", { a: 1 }, { data: { foo: "bar" } })
    assert_includes html, 'data-react-persist="true"'
    assert_includes html, 'data-foo="bar"'
  end

  def test_persist_marker_keeps_caller_data_with_keyword_options
    view = host_with_request_class.new("users")
    view.react_bundle_tag

    html = view.react_component("UsersIndex", { a: 1 }, data: { foo: "bar" })
    assert_includes html, 'data-react-persist="true"'
    assert_includes html, 'data-foo="bar"'
  end

  def test_persist_marker_with_keywords_only_treats_them_as_props
    view = host_with_request_class.new("users")
    view.react_bundle_tag

    html = view.react_component("UsersIndex", a: 1)
    assert_includes html, 'data-react-persist="true"'
  end

  def test_persist_marker_does_not_mutate_caller_options
    view = host_with_request_class.new("users")
    view.react_bundle_tag
    options = { data: { foo: "bar" } }

    view.react_component("UsersIndex", {}, options)
    assert_equal({ data: { foo: "bar" } }, options)
  end

  def test_persist_marker_leaves_bundle_tag_emission_unchanged
    view = host_with_request_class.new("users")
    view.react_bundle_tag
    html = view.react_component("UsersIndex")

    refute_includes html, "<script"
  end
end
