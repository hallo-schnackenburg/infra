# frozen_string_literal: true

# The infrastructure of Schnackenburg: names of environments, apps and resources (infra.yaml), and what is derived from them.
module Infra
  ROOT = File.expand_path("..", __dir__)
end

require_relative "infra/toml"
require_relative "infra/config"
require_relative "infra/requirements"
require_relative "infra/check"
require_relative "infra/generate"
require_relative "infra/runner"
require_relative "infra/cloudflare"
require_relative "infra/github"
require_relative "infra/github_app"
require_relative "infra/dnsimple"
require_relative "infra/s3"
require_relative "infra/brevo"
require_relative "infra/env_file"
require_relative "infra/plan"
require_relative "infra/local"
require_relative "infra/local_proxy"
require_relative "infra/local_pull"
require_relative "infra/deploy_app"
require_relative "infra/editor_app"
require_relative "infra/steps"
require_relative "infra/release"
require_relative "infra/backup"
require_relative "infra/usage"
require_relative "infra/dashboard"
