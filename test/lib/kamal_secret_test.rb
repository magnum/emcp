# frozen_string_literal: true

require "test_helper"
require "kamal"
require "open3"
require "tmpdir"

class KamalSecretTest < ActiveSupport::TestCase
  SECRET_NAMES = %w[RAILS_MASTER_KEY GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET OP_RAILS_MASTER_KEY_REF OP_ACCOUNT OP_BIN].freeze

  setup do
    @saved_env = SECRET_NAMES.to_h { |name| [ name, ENV[name] ] }
    SECRET_NAMES.each { |name| ENV.delete(name) }
    @root = Rails.root
  end

  teardown do
    SECRET_NAMES.each do |name|
      if @saved_env[name].nil?
        ENV.delete(name)
      else
        ENV[name] = @saved_env[name]
      end
    end
  end

  test "environment variable wins over the file and 1Password" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      key = File.join(dir, "production.key")
      File.write(key, "from-file\n")
      ENV["RAILS_MASTER_KEY"] = "from-env"
      ENV["OP_BIN"] = fake_op(dir, log)

      assert_equal "from-env", resolve("RAILS_MASTER_KEY", file: key, ref: "op://vault/item/field")
      refute File.exist?(log)
    end
  end

  test "file is used when the environment variable is empty" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      key = File.join(dir, "production.key")
      File.write(key, "from-file\n")
      ENV["OP_BIN"] = fake_op(dir, log)

      assert_equal "from-file", resolve("RAILS_MASTER_KEY", file: key, ref: "op://vault/item/field")
      refute File.exist?(log)
    end
  end

  test "1Password is used when the environment variable and file are missing" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      ENV["OP_BIN"] = fake_op(dir, log)
      ENV["OP_ACCOUNT"] = "example.1password.com"

      assert_equal "from-op", resolve("GOOGLE_CLIENT_ID", ref: "op://Private/emcp/google oauth - web1/Client ID")

      log_body = File.read(log)
      assert_includes log_body, "read"
      assert_includes log_body, "--account"
      assert_includes log_body, "example.1password.com"
      assert_includes log_body, "op://Private/emcp/google oauth - web1/Client ID"
    end
  end

  test "OP_RAILS_MASTER_KEY_REF replaces the default 1Password reference" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      ENV["OP_BIN"] = fake_op(dir, log)
      ENV["OP_RAILS_MASTER_KEY_REF"] = "op://Private/emcp/custom/credential"

      resolve(
        "RAILS_MASTER_KEY",
        file: File.join(dir, "missing.key"),
        ref: "op://Private/emcp/rails/RAILS_MASTER_KEY",
        op_env: "OP_RAILS_MASTER_KEY_REF",
      )

      assert_includes File.read(log), "op://Private/emcp/custom/credential"
      refute_includes File.read(log), "op://Private/emcp/rails/RAILS_MASTER_KEY"
    end
  end

  test "missing sources fail before calling 1Password" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      ENV["OP_BIN"] = fake_op(dir, log)
      output, status = run_script("GOOGLE_CLIENT_SECRET")

      assert_equal 1, status
      assert_includes output, "no 1Password reference"
      refute File.exist?(log)
    end
  end

  test "kamal dotenv uses the environment value" do
    Dir.mktmpdir do |dir|
      log = File.join(dir, "op.log")
      secrets = File.join(dir, "secrets")
      File.write(secrets, <<~DOTENV)
        GOOGLE_CLIENT_ID=$(#{@root.join("bin/kamal-secret")} GOOGLE_CLIENT_ID --op "op://Private/emcp/google oauth - web1/Client ID")
      DOTENV
      ENV["GOOGLE_CLIENT_ID"] = "from-env"
      ENV["OP_BIN"] = fake_op(dir, log)

      parsed = nil
      Dir.chdir(@root) do
        parsed = Kamal::Secrets.new(secrets_path: secrets)["GOOGLE_CLIENT_ID"]
      end

      assert_equal "from-env", parsed
      refute File.exist?(log)
    end
  end

  test "deploy secrets declare environment then 1Password" do
    contents = File.read(@root.join(".kamal/secrets"))

    assert_includes contents, 'bin/kamal-secret RAILS_MASTER_KEY --file config/credentials/production.key --op-env OP_RAILS_MASTER_KEY_REF --op "op://Private/emcp/rails/RAILS_MASTER_KEY"'
    assert_includes contents, 'bin/kamal-secret GOOGLE_CLIENT_ID --op "op://Private/emcp/google oauth - web1/Client ID"'
    assert_includes contents, 'bin/kamal-secret GOOGLE_CLIENT_SECRET --op "op://Private/emcp/google oauth - web1/Client Secret"'
  end

  private
    def resolve(name, file: nil, ref: nil, op_env: nil)
      output, status = run_script(name, file:, ref:, op_env:)
      assert_equal 0, status, output
      output
    end

    def run_script(name, file: nil, ref: nil, op_env: nil)
      args = [ @root.join("bin/kamal-secret").to_s, name ]
      args += [ "--file", file ] if file
      args += [ "--op", ref ] if ref
      args += [ "--op-env", op_env ] if op_env
      output, status = Open3.capture2e(*args)
      [ output, status.exitstatus ]
    end

    def fake_op(dir, log)
      path = File.join(dir, "op")
      File.write(path, <<~RUBY)
        #!/usr/bin/env ruby
        File.open(#{log.inspect}, "a") { |file| file.puts ARGV.join(" ") }
        abort("unexpected op args") unless ARGV[0] == "read"
        print "from-op"
      RUBY
      File.chmod(0o755, path)
      path
    end
end
