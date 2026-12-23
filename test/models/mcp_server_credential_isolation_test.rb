# frozen_string_literal: true

require "test_helper"

class McpServerCredentialIsolationTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
    McpServerType.discover!
  end

  test "configuring a second slack server keeps the first server credentials" do
    first, second = two_servers("slack")

    first.persist_credentials!(
      "SLACK_CLIENT_ID" => "client-a",
      "SLACK_CLIENT_SECRET" => "secret-a",
      "SLACK_TEAM_ID" => "TAAAA",
      "SLACK_TOKEN" => "token-a",
    )
    second.persist_credentials!(
      "SLACK_CLIENT_ID" => "client-b",
      "SLACK_CLIENT_SECRET" => "secret-b",
      "SLACK_TEAM_ID" => "TBBBB",
      "SLACK_TOKEN" => "token-b",
    )

    first_loaded = McpServer.find(first.id)
    second_loaded = McpServer.find(second.id)

    assert_equal "token-a", first_loaded.credential_value("SLACK_TOKEN")
    assert_equal "TAAAA", first_loaded.credential_value("SLACK_TEAM_ID")
    assert_equal "token-b", second_loaded.credential_value("SLACK_TOKEN")
    assert_equal "token-a", first_loaded.instance_variable_get(:@client).send(:access_token)
    assert_equal "token-b", second_loaded.instance_variable_get(:@client).send(:access_token)

    first_loaded.with_instance_credentials do
      assert_equal "token-a", first_loaded.instance_variable_get(:@client).send(:access_token)
    end
    second_loaded.with_instance_credentials do
      assert_equal "token-b", second_loaded.credential_value("SLACK_TOKEN")
    end

    reloaded = McpServer.find(first.id)
    assert_equal "token-a", reloaded.credential_value("SLACK_TOKEN")
    assert_equal "secret-a", reloaded.credential_value("SLACK_CLIENT_SECRET")
    refute_equal reloaded.credential_value("SLACK_TOKEN"), McpServer.find(second.id).credential_value("SLACK_TOKEN")
  end

  test "a new slack setup form does not inherit another instance secrets" do
    first, = two_servers("slack")
    first.persist_credentials!(
      "SLACK_CLIENT_ID" => "client-a",
      "SLACK_CLIENT_SECRET" => "secret-a",
      "SLACK_TEAM_ID" => "TAAAA",
      "SLACK_TOKEN" => "token-a",
    )
    blank = @user.mcp_servers.create!(
      mcp_server_type: McpServerType.fetch!("slack"),
      name: "Slack new",
      description: "",
    )
    McpServer.find(first.id)
    fresh = McpServer.find(blank.id)

    fresh.auth_fields.each do |field|
      assert_predicate fresh.auth_field_value(field), :blank?
    end
  end

  test "configured slack secrets are not copied from process env" do
    first, second = two_servers("slack")
    first.persist_credentials!("SLACK_TOKEN" => "token-a", "SLACK_CLIENT_ID" => "client-a")
    second.persist_credentials!("SLACK_TOKEN" => "token-b", "SLACK_CLIENT_ID" => "client-b")

    ENV["SLACK_TOKEN"] = "token-from-env"
    field = McpServer.find(first.id).auth_fields.find { |item| item[:env] == "SLACK_TOKEN" }
    assert_equal "token-a", McpServer.find(first.id).auth_field_value(field)
  end

  test "generic servers keep separate tokens after the other instance is loaded" do
    first, second = two_servers("generic")
    first.persist_credentials!("GENERIC_URL" => "https://a.example", "GENERIC_TOKEN" => "generic-a")
    second.persist_credentials!("GENERIC_URL" => "https://b.example", "GENERIC_TOKEN" => "generic-b")

    McpServer.find(second.id)
    loaded = McpServer.find(first.id)
    loaded.with_instance_credentials do
      assert_equal "generic-a", loaded.credential_value("GENERIC_TOKEN")
      assert_equal "https://a.example", loaded.credential_value("GENERIC_URL")
    end
    assert_equal "generic-b", McpServer.find(second.id).credential_value("GENERIC_TOKEN")
  end

  private

  def two_servers(code)
    type = McpServerType.fetch!(code)
    first = @user.mcp_servers.create!(mcp_server_type: type, name: "#{code} one", description: "")
    second = @user.mcp_servers.create!(mcp_server_type: type, name: "#{code} two", description: "")
    [ McpServer.find(first.id), McpServer.find(second.id) ]
  end
end
