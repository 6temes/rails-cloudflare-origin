require "test_helper"
require "active_support/encrypted_configuration"
require "open3"
require "tmpdir"

# Each test boots the dummy app in its own process, since a Rails application initializes only once
# per process and the tests need different environments and credentials.
class RailtieTest < ActiveSupport::TestCase
  DUMMY = File.expand_path "dummy/config/environment", __dir__
  SECRET = "s" * 32
  PREVIOUS = "p" * 32
  SHORT = "x" * 31
  MISSING = "no origin secret is configured"
  ORPHANED = "a previous origin secret is configured without a current one"

  def boot(rails_env:, credentials: nil, env: {})
    Dir.mktmpdir do |dir|
      # Unset unless a test sets them, so a secret in the developer's shell cannot leak in.
      child_env = {"RAILS_ENV" => rails_env, "SECRET_KEY_BASE" => "k" * 64,
                   "CLOUDFLARE_ORIGIN_SECRET" => nil, "CLOUDFLARE_ORIGIN_SECRET_PREVIOUS" => nil,
                   "SECRET_KEY_BASE_DUMMY" => nil}.merge env

      if credentials
        key_path = File.join dir, "credentials.key"
        File.write key_path, ActiveSupport::EncryptedConfiguration.generate_key
        path = File.join dir, "credentials.yml.enc"
        ActiveSupport::EncryptedConfiguration
          .new(config_path: path, key_path:, env_key: "UNUSED", raise_if_missing_key: true)
          .write(credentials.to_yaml)
        child_env["DUMMY_CREDENTIALS_PATH"] = path
        child_env["RAILS_MASTER_KEY"] = File.read key_path
      end

      script = "require #{DUMMY.dump}; puts Rails.application.middleware.map(&:name)"
      Open3.capture3 child_env, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script
    end
  end

  def stack(...)
    stdout, stderr, status = boot(...)
    raise "dummy app failed to boot:\n#{stderr}" unless status.success?

    stdout.split "\n"
  end

  def assert_boot_fails(*, reason: "shorter than 32 characters", **)
    _stdout, stderr, status = boot(*, **)
    assert_not status.success?, "expected the boot to fail"
    assert_includes stderr, reason
  end

  def assert_installs(...)
    assert_equal "CloudflareOrigin::Middleware", stack(...).first
  end

  test "installs the middleware above the app's own insert_before 0 and the default stack" do
    names = stack rails_env: "production", credentials: {"cloudflare_origin_secret" => SECRET}

    assert_equal "CloudflareOrigin::Middleware", names.first
    %w[InitializerMiddleware EnvironmentMiddleware ActionDispatch::HostAuthorization ActionDispatch::SSL].each do
      assert_includes names, it
    end
  end

  test "without a current secret: fails the boot in production" do
    assert_boot_fails rails_env: "production", credentials: {"unrelated" => "value"}, reason: MISSING
    assert_boot_fails rails_env: "production", reason: MISSING
    assert_boot_fails rails_env: "production", reason: "set SECRET_KEY_BASE_DUMMY"
  end

  test "without a current secret: treats a blank credential as absent" do
    assert_boot_fails rails_env: "production", credentials: {"cloudflare_origin_secret" => ""}, reason: MISSING
  end

  test "without a current secret: fails the boot when only the previous secret is set" do
    assert_boot_fails rails_env: "production", credentials: {"cloudflare_origin_secret_previous" => PREVIOUS},
      reason: ORPHANED
    assert_boot_fails rails_env: "production", reason: ORPHANED,
      env: {"CLOUDFLARE_ORIGIN_SECRET_PREVIOUS" => PREVIOUS, "SECRET_KEY_BASE_DUMMY" => "1"}
  end

  # SECRET_KEY_BASE_DUMMY marks a boot that has no credentials on purpose, such as an asset build.
  test "without a current secret: installs nothing and boots when SECRET_KEY_BASE_DUMMY is set" do
    _stdout, stderr, status = boot rails_env: "production", env: {"SECRET_KEY_BASE_DUMMY" => "1"}

    assert status.success?, stderr
    assert_includes stderr, "middleware not installed"
  end

  ["development", "test"].each do |rails_env|
    test "without a current secret: boots quietly in the #{rails_env} environment" do
      _stdout, stderr, status = boot(rails_env:)

      assert status.success?, stderr
      assert_not_includes stderr, MISSING
    end

    test "installs nothing in the #{rails_env} environment, even with a secret" do
      names = stack rails_env:, credentials: {"cloudflare_origin_secret" => SECRET},
        env: {"CLOUDFLARE_ORIGIN_SECRET" => SECRET}

      assert_equal "InitializerMiddleware", names.first
      assert_not_includes names, "CloudflareOrigin::Middleware"
    end
  end

  test "accepts a previous secret alongside the current one" do
    assert_installs rails_env: "production",
      credentials: {"cloudflare_origin_secret" => SECRET, "cloudflare_origin_secret_previous" => PREVIOUS}
  end

  test "treats a blank previous secret as absent" do
    assert_installs rails_env: "production",
      credentials: {"cloudflare_origin_secret" => SECRET, "cloudflare_origin_secret_previous" => ""}
  end

  test "fails the boot when the current credential is shorter than 32 characters" do
    assert_boot_fails rails_env: "production", credentials: {"cloudflare_origin_secret" => SHORT}
  end

  test "fails the boot when the previous credential is shorter than 32 characters" do
    assert_boot_fails rails_env: "production",
      credentials: {"cloudflare_origin_secret" => SECRET, "cloudflare_origin_secret_previous" => SHORT}
  end

  test "fails the boot when a secret ends in a newline" do
    assert_boot_fails rails_env: "production", env: {"CLOUDFLARE_ORIGIN_SECRET" => "#{SECRET}\n"},
      reason: "leading or trailing whitespace"
  end

  test "environment: installs from the variable alone" do
    assert_installs rails_env: "production", env: {"CLOUDFLARE_ORIGIN_SECRET" => SECRET}
  end

  test "environment: fails the boot when the current variable is shorter than 32 characters" do
    assert_boot_fails rails_env: "production", env: {"CLOUDFLARE_ORIGIN_SECRET" => SHORT}
  end

  test "environment: prefers the current variable over the credential" do
    assert_installs rails_env: "production", credentials: {"cloudflare_origin_secret" => SHORT},
      env: {"CLOUDFLARE_ORIGIN_SECRET" => SECRET}
    assert_boot_fails rails_env: "production", credentials: {"cloudflare_origin_secret" => SECRET},
      env: {"CLOUDFLARE_ORIGIN_SECRET" => SHORT}
  end

  test "environment: prefers the previous variable over the credential" do
    credentials = {"cloudflare_origin_secret" => SECRET}

    assert_installs rails_env: "production", credentials: credentials.merge("cloudflare_origin_secret_previous" => SHORT),
      env: {"CLOUDFLARE_ORIGIN_SECRET_PREVIOUS" => PREVIOUS}
    assert_boot_fails rails_env: "production", credentials: credentials.merge("cloudflare_origin_secret_previous" => PREVIOUS),
      env: {"CLOUDFLARE_ORIGIN_SECRET_PREVIOUS" => SHORT}
  end

  test "environment: falls back to the credentials when the variables are blank" do
    blank = {"CLOUDFLARE_ORIGIN_SECRET" => "", "CLOUDFLARE_ORIGIN_SECRET_PREVIOUS" => ""}

    assert_installs rails_env: "production", credentials: {"cloudflare_origin_secret" => SECRET}, env: blank
    assert_boot_fails rails_env: "production", credentials: {"cloudflare_origin_secret" => SHORT}, env: blank
    assert_boot_fails rails_env: "production",
      credentials: {"cloudflare_origin_secret" => SECRET, "cloudflare_origin_secret_previous" => SHORT},
      env: blank
  end
end
