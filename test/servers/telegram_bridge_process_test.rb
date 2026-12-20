# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require Rails.root.join("servers/telegram/bridge_process").to_s

class TelegramBridgeProcessTest < ActiveSupport::TestCase
  test "the bundled bridge binary is recognized on this machine" do
    binary = Emcp::Servers::Telegram::BridgeProcess::DEFAULT_BINARY
    skip "bundled telegram bridge is not built" unless File.executable?(binary)

    process = Emcp::Servers::Telegram::BridgeProcess.new(store_dir: Dir.tmpdir, binary: binary)
    assert process.send(:native_executable?, binary)
    assert_equal binary, process.resolved_binary
  end

  test "a pid reused by another process is not treated as the telegram bridge" do
    skip "cmdline check needs /proc" unless File.directory?("/proc")

    Dir.mktmpdir do |dir|
      process = Emcp::Servers::Telegram::BridgeProcess.new(
        store_dir: dir,
        binary: "/usr/local/bin/telegram-bridge",
      )
      File.write(File.join(dir, "bridge.pid"), "#{Process.pid}\n")

      refute process.running?
    end
  end
end
