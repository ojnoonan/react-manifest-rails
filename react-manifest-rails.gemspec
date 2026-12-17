require_relative "lib/react_manifest/version"

Gem::Specification.new do |spec|
  spec.name        = "react-manifest-rails"
  spec.version     = ReactManifest::VERSION
  spec.authors     = ["Oliver Noonan"]
  spec.email       = [""]
  spec.summary     = "Serves each Rails page only the React code it uses, without Node"
  spec.description = <<~DESC
    react-manifest-rails compiles JSX and serves each page of a Rails app only the React
    components, hooks and vendor code it uses, with no Node.js, no imports and no generated
    files. It can also generate per-controller Sprockets manifests for apps that stay on
    Sprockets. In development it updates components as you save and shows errors at the
    source line.
  DESC
  spec.homepage      = "https://github.com/ojnoonan/react-manifest-rails"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.0.0"

  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"]   = "#{spec.homepage}/blob/master/CHANGELOG.md"
  spec.metadata["bug_tracker_uri"] = "#{spec.homepage}/issues"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir[
    "lib/**/*",
    "tasks/**/*",
    "LICENSE",
    "README.md",
    "CHANGELOG.md"
  ].reject { |f| f.include?("/vendor/build/") } # sources of vendor/ast_extractor.js, for maintainers

  spec.require_paths = ["lib"]

  # Runtime dependencies
  # 0.6.4 is the oldest the tests run on. The three excluded segfault, 0.12.0 in forked Puma workers on Linux.
  spec.add_dependency "mini_racer", ">= 0.6.4", "!= 0.12.0", "!= 0.13.0", "!= 0.15.0"
  spec.add_dependency "railties", ">= 7.0", "< 9"

  # Development dependencies
  spec.add_development_dependency "minitest", "~> 5.0"
  spec.add_development_dependency "mocha", "~> 2.0"
  spec.add_development_dependency "rails", ">= 7.0", "< 9"
  spec.add_development_dependency "rake"
  spec.add_development_dependency "sprockets-rails"
  # listen is a soft runtime dependency (file watching in development).
  # The gem gracefully degrades without it; add to your app's Gemfile:
  #   gem "listen", "~> 3.0", group: :development
  spec.add_development_dependency "listen", "~> 3.0"
end
