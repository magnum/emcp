# frozen_string_literal: true

require "test_helper"
require "net/http"

class GrokbotServerTest < ActiveSupport::TestCase
  CREDENTIALS = {
    "GROKBOT_WEBHOOK_URL" => "https://hooks.example.test/grokbot",
    "GROKBOT_WEBHOOK_AUTH" => "Bearer webhook-secret",
    "GROKBOT_CALLBACK_TOKEN" => "c" * 32,
    "GROKBOT_WRITE_ALLOWLIST" => "notes",
    "GROKBOT_READ_DENYLIST" => "integrations"
  }.freeze

  setup do
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server = mcp_server_for("grokbot")
    @server.update!(allow_write: false)
    @server.persist_credentials!(CREDENTIALS)
    @http = { bodies: [], response: ok_response, complete: nil, server_id: @server.id }
    stub_grokbot_http
  end

  teardown do
    restore_grokbot_http
    CREDENTIALS.each_key { |key| ENV.delete(key) }
    Rails.cache = @previous_cache
  end

  test "the routine prompt uses this callback url and the write allowlist" do
    text = @server.routine_prompt

    assert_includes text, "Richieste emcp grokbot"
    assert_includes text, @server.callback_url
    assert_includes text, @server.allow_rule
    assert_includes text, "Consentito solo ai bot in questa lista: notes"
    refute_includes text, "webhook-secret"
    refute_includes text, "c" * 32

    @server.persist_credentials!("GROKBOT_WRITE_ALLOWLIST" => "")
    assert_includes @server.routine_prompt, "Consentito a nessun bot."

    @server.persist_credentials!("GROKBOT_WRITE_ALLOWLIST" => "*")
    assert @server.writable_bot?("other")
    assert_includes @server.routine_prompt, "Consentito a tutti i bot, perché la lista contiene *."
  end

  test "the webhook authorization is Bearer plus the token only" do
    @server.persist_credentials!("GROKBOT_WEBHOOK_AUTH" => "secret-value")
    assert_equal "Bearer secret-value", @server.webhook_authorization

    @server.persist_credentials!("GROKBOT_WEBHOOK_AUTH" => "Bearer secret-value")
    assert_equal "Bearer secret-value", @server.webhook_authorization

    @server.persist_credentials!("GROKBOT_WEBHOOK_AUTH" => "Authorization: Bearer secret-value")
    assert_equal "Bearer secret-value", @server.webhook_authorization
  end

  test "a read works while writes are off" do
    @http[:complete] = { "ok" => true, "result" => { "bots" => [ { "id" => "notes" } ] } }

    result = @server.call_tool("grokbot_list_bots", {})

    assert_includes result.structured_content.fetch("text"), "notes"
    assert_equal 1, @http[:bodies].size
  end

  test "a write fails before the webhook when writes are off" do
    error = assert_raises(SecurityError) do
      @server.call_tool("grokbot_send_message", { "bot" => "notes", "text" => "hello" })
    end

    assert_equal "write method disabled", error.message
    assert_empty @http[:bodies]
  end

  test "a star on the write allowlist allows every bot" do
    @server.update!(allow_write: true)
    @server.persist_credentials!("GROKBOT_WRITE_ALLOWLIST" => "*")
    @http[:complete] = { "ok" => true, "result" => { "delivered" => true } }

    result = @server.call_tool("grokbot_send_message", { "bot" => "other", "text" => "hello" })

    assert_equal 1, @http[:bodies].size
    assert_includes result.structured_content.fetch("text"), "delivered"
  end

  test "a bot outside the write allowlist fails before the webhook" do
    @server.update!(allow_write: true)

    result = @server.call_tool("grokbot_send_message", { "bot" => "other", "text" => "hello" })

    assert_includes result.structured_content.fetch("text"), "non è nella lista dei bot scrivibili"
    assert_empty @http[:bodies]
  end

  test "a bot on the read denylist fails before the webhook" do
    result = @server.call_tool("grokbot_read_chat", { "bot" => "integrations" })

    assert_includes result.structured_content.fetch("text"), "escluso dalla lettura"
    assert_empty @http[:bodies]
  end

  test "search without a bot excludes the read denylist" do
    client = Emcp::Servers::Grokbot::Client.new(@server)

    client.submit("search_chats", { "query" => "invoice" })

    assert_equal [ "integrations" ], JSON.parse(@http[:bodies].last).dig("args", "exclude_bots")
  end

  test "accept_callback rejects an unknown id and a second delivery" do
    request_id = SecureRandom.uuid
    raw = { "requestId" => request_id, "tool" => "list_bots", "ok" => true, "result" => { "bots" => [] } }.to_json

    refute @server.accept_callback!(raw)

    Emcp::Servers::Grokbot::RequestStore.create(@server.id, request_id, tool: "list_bots")
    assert @server.accept_callback!(raw)
    refute @server.accept_callback!(raw)
  end

  test "await returns pending and then the stored result" do
    client = Emcp::Servers::Grokbot::Client.new(@server)
    request_id = client.submit("list_bots", {})

    pending = client.await(request_id, 1)
    assert_equal "pending", pending["status"]
    assert_equal request_id, pending["request_id"]

    assert Emcp::Servers::Grokbot::RequestStore.complete(
      @server.id,
      request_id,
      { "tool" => "list_bots", "ok" => true, "result" => { "bots" => [] } },
    )

    assert_equal({ "bots" => [] }, client.await(request_id, 1))
  end

  test "a webhook 500 is a clean error and does not include the body" do
    response = Net::HTTPInternalServerError.new("1.1", "500", "Error")
    response.instance_variable_set(:@body, "SECRET-BODY")
    response.instance_variable_set(:@read, true)
    @http[:response] = response

    error = assert_raises(Emcp::Servers::Grokbot::Client::Error) do
      Emcp::Servers::Grokbot::Client.new(@server).submit("list_bots", {})
    end

    assert_equal "Il webhook di Grok Bot ha risposto 500", error.message
    refute_includes error.message, "SECRET-BODY"
  end

  private

  def ok_response
    Net::HTTPSuccess.new("1.1", "200", "OK")
  end

  def stub_grokbot_http
    box = @http
    Net::HTTP.singleton_class.class_eval do
      alias_method :grokbot_original_new, :new
      define_method(:new) do |*_args, **_kwargs, &_block|
        http = Object.new
        http.define_singleton_method(:use_ssl=) { |_| nil }
        http.define_singleton_method(:open_timeout=) { |_| nil }
        http.define_singleton_method(:read_timeout=) { |_| nil }
        http.define_singleton_method(:request) do |req|
          box[:bodies] << req.body
          if (payload = box[:complete])
            parsed = JSON.parse(req.body)
            Emcp::Servers::Grokbot::RequestStore.complete(
              box[:server_id],
              parsed["requestId"],
              payload.merge("tool" => parsed["tool"]),
            )
          end
          box[:response]
        end
        http
      end
    end
  end

  def restore_grokbot_http
    return unless Net::HTTP.singleton_class.private_method_defined?(:grokbot_original_new) ||
      Net::HTTP.singleton_class.method_defined?(:grokbot_original_new)

    Net::HTTP.singleton_class.class_eval do
      alias_method :new, :grokbot_original_new
      remove_method :grokbot_original_new
    end
  end
end
