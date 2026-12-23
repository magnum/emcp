# frozen_string_literal: true

require "test_helper"

class SlackServerTest < ActiveSupport::TestCase
  FakeClient = Struct.new(:calls, keyword_init: true) do
    def initialize(calls: [])
      super
    end

    def call(method, arguments = {})
      calls << [method, arguments]
      { status: 200, body: { "ok" => true, "method" => method } }
    end
  end

  setup do
    @server = mcp_server_for("slack")
    @server.update!(allow_write: true)
    @fake = FakeClient.new
    @server.instance_variable_set(:@client, @fake)
  end

  test "catalog includes typed tools and the generic api tools" do
    names = @server.tool_catalog.map { |tool| tool[:name] }
    %w[
      slack_auth_test slack_conversations_list slack_conversations_history
      slack_users_lookup_by_email slack_search_messages slack_chat_post_message
      slack_api_read slack_api_call
    ].each do |name|
      assert_includes names, name
    end
    assert @server.tool_catalog.find { |tool| tool[:name] == "slack_chat_post_message" }[:write]
    assert @server.tool_catalog.find { |tool| tool[:name] == "slack_api_call" }[:write]
    refute @server.tool_catalog.find { |tool| tool[:name] == "slack_api_read" }[:write]
  end

  test "history calls conversations.history" do
    @server.call_tool("slack_conversations_history", { "channel" => "C1", "limit" => 20 })

    assert_equal ["conversations.history", { channel: "C1", limit: 20 }], @fake.calls.last
  end

  test "read api rejects write methods" do
    error = assert_raises(RuntimeError) do
      @server.call_tool("slack_api_read", { "method" => "chat.postMessage", "arguments" => { "channel" => "C1", "text" => "hi" } })
    end
    assert_match(/read-only/, error.message)
    assert_empty @fake.calls
  end

  test "generic api call reaches an arbitrary method" do
    @server.call_tool("slack_api_call", { "method" => "pins.list", "arguments" => { "channel" => "C1" } })

    assert_equal ["pins.list", { "channel" => "C1" }], @fake.calls.last
  end

  test "write tools stay disabled when allow_write is false" do
    @server.update!(allow_write: false)

    assert_raises(SecurityError) do
      @server.call_tool("slack_chat_post_message", { "channel" => "C1", "text" => "hello" })
    end
  end

  test "a second slack server can be created for another workspace" do
    type = McpServerType.fetch!("slack")
    other = @server.user.mcp_servers.create!(
      mcp_server_type: type,
      name: "Slack other workspace",
      description: "second workspace",
    )

    assert_equal "slack", other.code
    refute_equal @server.id, other.id
    assert_equal 2, @server.user.mcp_servers.where(mcp_server_type: type).count
  end

  test "oauth authorize url asks for user scopes" do
    @server.persist_credentials!(
      "SLACK_CLIENT_ID" => "123.456",
      "SLACK_CLIENT_SECRET" => "secret",
    )
    with_env("SLACK_OAUTH_SCOPES" => nil) do
      @server.update!(allow_write: true)
      url = @server.oauth_call(callback_url: "https://emcp.example/callback", state: "state-1")[:authorization_url]
      assert_includes url, "user_scope="
      assert_includes url, "chat%3Awrite"
      assert_includes url, "search%3Aread"
      refute_includes url, "scope=chat"
    end
  end

  private

  def with_env(values)
    previous = values.keys.to_h { |key| [key, ENV[key]] }
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
