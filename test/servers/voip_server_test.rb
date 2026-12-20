# frozen_string_literal: true

require "test_helper"

class VoipServerTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("voip")
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Emcp::Servers::Voip::BridgeRegistry.reset!
    @server.persist_credentials!(
      "VOIP_BRIDGE_TOKEN" => "b" * 32,
      "VOIP_CALLBACK_TOKEN" => "c" * 32,
      "VOIP_GROKBOT_WEBHOOK_URL" => "https://example.test/hook",
      "VOIP_GROKBOT_WEBHOOK_AUTH" => "d" * 32,
    )
  end

  teardown do
    Rails.cache = @original_cache
    Emcp::Servers::Voip::BridgeRegistry.reset!
    %w[VOIP_BRIDGE_TOKEN VOIP_CALLBACK_TOKEN VOIP_GROKBOT_WEBHOOK_URL VOIP_GROKBOT_WEBHOOK_AUTH VOIP_DEST_ALLOWLIST].each { |key| ENV.delete(key) }
  end

  test "the routine prompt names the callback and does not contain secrets" do
    prompt = @server.routine_prompt

    assert_includes prompt, @server.callback_url
    assert_includes prompt, "Chiamate emcp voip"
    assert_equal %(Allow the "Chiamate emcp voip" routine to send POST requests only to #{@server.callback_url}, using the saved VOIP_CALLBACK_TOKEN as the Bearer token.), @server.allow_rule
    refute_includes prompt, "b" * 32
    refute_includes prompt, "c" * 32
    refute_includes prompt, "d" * 32
    assert_equal "Bearer #{'d' * 32}", @server.webhook_authorization
    @server.apply_credentials("voip_grokbot_webhook_auth" => "Authorization: Bearer secret")
    assert_equal "Bearer secret", @server.webhook_authorization
  end

  test "an empty allowlist means nobody and a missing socket is visible" do
    status = @server.fetch_auth_status

    assert_empty status[:caller_allowlist]
    assert_empty status[:dest_allowlist]
    assert status[:authenticated]
    assert_equal false, status[:bridge_connected]
    assert_nil status[:last_heartbeat_at]
    assert_match %r{\Awss?://}, status[:bridge_ws_url]
    assert_includes status[:bridge_ws_url], "/servers/voip/#{@server.id}/bridge_ws"
    assert_nil status[:error]

    info = @server.emcp_service_info
    assert_equal false, info[:bridge_connected]
    assert_equal "bridge non collegato", info[:error]
    assert_nil info[:authenticated]
  end

  test "worker reads the web bridge snapshot instead of the empty local registry" do
    @server.record_bridge_observation!
    path = File.join(@server.data_dir, "bridge.status.json")
    File.write(path, JSON.generate(
      "connected" => true,
      "last_heartbeat_at" => Time.current.iso8601,
      "checked_at" => Time.current.iso8601,
    ))
    previous = ENV["SOLID_QUEUE_WORKER"]
    ENV["SOLID_QUEUE_WORKER"] = "1"

    status = @server.fetch_auth_status
    info = @server.emcp_service_info

    assert status[:bridge_connected]
    assert info[:bridge_connected]
    assert_nil info[:error]
  ensure
    previous ? ENV["SOLID_QUEUE_WORKER"] = previous : ENV.delete("SOLID_QUEUE_WORKER")
  end

  test "list calls answers from the cache when the socket is down" do
    Emcp::Servers::Voip::BridgeRegistry.hello(@server.id, [
      { "call_id" => "c-#{'a' * 32}", "state" => "up", "from" => "+390000000000", "to" => "777", "direction" => "inbound" },
      { "call_id" => "c-#{'b' * 32}", "state" => "ended", "from" => "+390000000001", "to" => "777", "direction" => "inbound" }
    ])

    listed = Emcp::Servers::Voip::Client.new(@server).list_calls(active_only: true, limit: 10)

    assert_equal false, listed["bridge_connected"]
    assert_equal [ "c-#{'a' * 32}" ], listed["calls"].map { |call| call["call_id"] }
    status = Emcp::Servers::Voip::Client.new(@server).call_status("c-#{'b' * 32}")
    tool = @server.call_tool("voip_list_calls", { "active_only" => true, "limit" => 10 })
    assert_equal false, tool.structured_content["data"]["bridge_connected"]
    assert_equal "ended", status["state"]
    assert_equal false, status["bridge_connected"]
  end

  test "a bad call id does not need the socket" do
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      Emcp::Servers::Voip::Client.new(@server).call_status("../etc/passwd")
    end
    assert_equal "call_id non valido", error.message
  end

  test "a command fails immediately when the bridge is disconnected" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      Emcp::Servers::Voip::BridgeRegistry.command!(@server.id, "hangup", { "call_id" => "c-#{'a' * 32}" })
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal "bridge_disconnected", error.message
    assert_operator elapsed, :<, 0.5
  end

  test "starting an allowed call fails immediately when the bridge is disconnected" do
    @server.persist_credentials!("VOIP_DEST_ALLOWLIST" => "+390000000000")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal "bridge_disconnected", error.message
    assert_operator elapsed, :<, 0.5
  end

  test "a short token and an http webhook are rejected" do
    error = assert_raises(RuntimeError) { @server.apply_credentials("voip_bridge_token" => "short") }
    assert_match(/almeno 32 caratteri/, error.message)
    error = assert_raises(RuntimeError) { @server.apply_credentials("voip_grokbot_webhook_url" => "http://hook.example.test") }
    assert_equal "Il webhook deve essere un URL https", error.message
  end
end

class VoipAuthPageTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    post sign_in_path, params: { email: @user.email, password: "password123" }
    @server = mcp_server_for("voip")
    @server.persist_credentials!(
      "VOIP_BRIDGE_TOKEN" => "b" * 32,
      "VOIP_CALLBACK_TOKEN" => "c" * 32,
    )
  end

  teardown do
    %w[VOIP_BRIDGE_TOKEN VOIP_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
  end

  test "the auth page shows the routine prompt, the socket url, and hides the tokens" do
    get auth_mcp_server_path(@server)

    assert_response :success
    assert_match(/Chiamate emcp voip/, response.body)
    assert_includes response.body, @server.callback_url
    assert_includes response.body, "non collegato"
    assert_includes response.body, @server.bridge_ws_url
    assert_select "code", text: @server.allow_rule
    refute_includes response.body, "/servers/:id/"
    refute_includes response.body, "b" * 32
    refute_includes response.body, "c" * 32
    assert_select "pre.max-h-48", text: /Chiamate emcp voip/
    assert_select "[data-controller='clipboard'] input[name='voip_bridge_token']", count: 0
    assert_select "[data-controller='clipboard'] input[name='voip_callback_token']", count: 0
  end
end
