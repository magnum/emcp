# frozen_string_literal: true

require "test_helper"
require "net/http"

class VoipServerTest < ActiveSupport::TestCase
  CREDENTIALS = {
    "VOIP_BRIDGE_URL" => "https://bridge.example.test",
    "VOIP_BRIDGE_TOKEN" => "b" * 32,
    "VOIP_GROKBOT_WEBHOOK_URL" => "https://hooks.example.test/voip",
    "VOIP_GROKBOT_WEBHOOK_AUTH" => "secret-value",
    "VOIP_CALLBACK_TOKEN" => "c" * 32,
    "VOIP_CALLER_ALLOWLIST" => "",
    "VOIP_DEST_ALLOWLIST" => ""
  }.freeze

  setup do
    @server = mcp_server_for("voip")
    @server.update!(allow_write: false)
    @server.persist_credentials!(CREDENTIALS)
    @http = { requests: [], response: json_response("calls" => []) }
    stub_voip_http
  end

  teardown do
    restore_voip_http
    CREDENTIALS.each_key { |key| ENV.delete(key) }
  end

  test "the routine prompt uses this callback and does not contain secrets" do
    text = @server.routine_prompt

    assert_includes text, "Chiamate emcp voip"
    assert_includes text, @server.callback_url
    assert_includes text, @server.allow_rule
    refute_includes text, "b" * 32
    refute_includes text, "c" * 32
    refute_includes text, "secret-value"
  end

  test "the webhook authorization is Bearer plus the token only" do
    assert_equal "Bearer secret-value", @server.webhook_authorization

    @server.persist_credentials!("VOIP_GROKBOT_WEBHOOK_AUTH" => "Bearer secret-value")
    assert_equal "Bearer secret-value", @server.webhook_authorization

    @server.persist_credentials!("VOIP_GROKBOT_WEBHOOK_AUTH" => "Authorization: Bearer secret-value")
    assert_equal "Bearer secret-value", @server.webhook_authorization
  end

  test "an empty allowlist means nobody and the bridge fields mark the instance ready" do
    status = @server.fetch_auth_status

    assert status[:authenticated]
    assert_equal [], status[:caller_allowlist]
    assert_equal [], status[:dest_allowlist]
    assert_equal "bridge.example.test", status[:bridge_host]
    refute_includes status.values.map(&:to_s).join, "b" * 16
  end

  test "voip_list_calls reads the bridge and does not wait" do
    call_id = "c-#{'a' * 32}"
    @http[:response] = json_response("calls" => [ { "call_id" => call_id, "state" => "up" } ])

    result = @server.call_tool("voip_list_calls", {})

    assert_includes result.structured_content.fetch("text"), call_id
    assert_equal "GET", @http[:requests].first[:method]
    assert_includes @http[:requests].first[:path], "active=1"
    assert_equal "b" * 32, @http[:requests].first[:token]
  end

  test "voip_call_status rejects a bad id before calling the bridge" do
    result = @server.call_tool("voip_call_status", { "call_id" => "../etc/passwd" })

    assert_includes result.structured_content.fetch("text"), "call_id non valido"
    assert_empty @http[:requests]
  end

  test "a bridge 500 is a clean error and does not include the body" do
    response = Net::HTTPInternalServerError.new("1.1", "500", "Error")
    response.instance_variable_set(:@body, "SECRET-BODY")
    response.instance_variable_set(:@read, true)
    @http[:response] = response

    result = @server.call_tool("voip_call_status", { "call_id" => "c-#{'a' * 32}" })

    text = result.structured_content.fetch("text")
    assert_includes text, "Il bridge VoIP ha risposto 500"
    refute_includes text, "SECRET-BODY"
  end

  test "credentials reject a short token and a non-https bridge url" do
    error = assert_raises(RuntimeError) do
      @server.apply_credentials("voip_bridge_token" => "short")
    end
    assert_equal "Il token del bridge deve avere almeno 32 caratteri", error.message

    error = assert_raises(RuntimeError) do
      @server.apply_credentials("voip_bridge_url" => "http://bridge.example.test")
    end
    assert_equal "Il bridge deve essere un URL https", error.message
  end

  private

  def json_response(payload)
    response = Net::HTTPSuccess.new("1.1", "200", "OK")
    response.instance_variable_set(:@body, JSON.generate(payload))
    response.instance_variable_set(:@read, true)
    response
  end

  def stub_voip_http
    box = @http
    Net::HTTP.singleton_class.class_eval do
      alias_method :voip_original_new, :new
      define_method(:new) do |*_args, **_kwargs, &_block|
        http = Object.new
        http.define_singleton_method(:use_ssl=) { |_| nil }
        http.define_singleton_method(:open_timeout=) { |_| nil }
        http.define_singleton_method(:read_timeout=) { |_| nil }
        http.define_singleton_method(:request) do |req|
          box[:requests] << { method: req.method, path: req.path, token: req["X-Bridge-Token"] }
          box[:response]
        end
        http
      end
    end
  end

  def restore_voip_http
    return unless Net::HTTP.singleton_class.method_defined?(:voip_original_new)

    Net::HTTP.singleton_class.class_eval do
      alias_method :new, :voip_original_new
      remove_method :voip_original_new
    end
  end
end

class VoipAuthPageTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    post sign_in_path, params: { email: @user.email, password: "password123" }
    @server = mcp_server_for("voip")
    @server.persist_credentials!(
      "VOIP_BRIDGE_URL" => "https://bridge.example.test",
      "VOIP_BRIDGE_TOKEN" => "b" * 32,
      "VOIP_CALLBACK_TOKEN" => "c" * 32,
    )
  end

  teardown do
    %w[VOIP_BRIDGE_URL VOIP_BRIDGE_TOKEN VOIP_CALLBACK_TOKEN].each { |key| ENV.delete(key) }
  end

  test "the auth page shows the routine prompt and hides the tokens" do
    get auth_mcp_server_path(@server)

    assert_response :success
    assert_match(/Chiamate emcp voip/, response.body)
    assert_includes response.body, @server.callback_url
    assert_select "code", text: @server.allow_rule
    refute_includes response.body, "/servers/:id/"
    refute_includes response.body, "b" * 32
    refute_includes response.body, "c" * 32
    assert_select "pre.max-h-48", text: /Chiamate emcp voip/
    assert_select "[data-controller='clipboard'] input[name='voip_bridge_token']", count: 0
    assert_select "[data-controller='clipboard'] input[name='voip_callback_token']", count: 0
  end
end
