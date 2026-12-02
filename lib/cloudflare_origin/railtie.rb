require "rails/railtie"

module CloudflareOrigin
  class Railtie < Rails::Railtie
    initializer "cloudflare_origin.middleware", after: :load_config_initializers do |app|
      next if Rails.env.local?

      current = Railtie.secret app, :cloudflare_origin_secret
      previous = Railtie.secret app, :cloudflare_origin_secret_previous
      if current.blank?
        # A rotation slip, never a build: the current value was dropped instead of the previous one.
        if previous.present?
          raise ArgumentError, "rails-cloudflare-origin: a previous origin secret is configured without a current one"
        end
        # An app booted without its secret would answer requests that skipped Cloudflare, so only a
        # boot that has no credentials on purpose, such as an asset build, may go on without one.
        unless ENV["SECRET_KEY_BASE_DUMMY"].present?
          raise ArgumentError, "rails-cloudflare-origin: no origin secret is configured; " \
            "set CLOUDFLARE_ORIGIN_SECRET or the cloudflare_origin_secret credential, or, for a step that " \
            "serves no requests such as an asset build, set SECRET_KEY_BASE_DUMMY"
        end

        Rails.logger.warn "rails-cloudflare-origin: middleware not installed because SECRET_KEY_BASE_DUMMY is set"
        next
      end

      app.config.middleware.insert_before 0, Middleware, current:, previous:
    end

    # The environment variable wins when set, so a host can supply the secret without editing
    # credentials. A stale variable left on the host therefore overrides a rotated credential.
    def self.secret(app, name)
      ENV[name.to_s.upcase].presence || app.credentials[name]
    end
  end
end
