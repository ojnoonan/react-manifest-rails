require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "sprockets/railtie"
# Without it the hot swap client polls; REACT_MANIFEST_NO_CABLE=1 boots the dummy that way.
require "action_cable/engine" unless ENV["REACT_MANIFEST_NO_CABLE"]

Bundler.require(*Rails.groups)

module Dummy
  class Application < Rails::Application
    config.load_defaults 7.0

    config.assets.enabled = true
    config.assets.version = "1.0"

    # react-manifest-rails handles ux_*.js precompile registration via its Railtie.
  end
end
