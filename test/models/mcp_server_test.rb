# frozen_string_literal: true

require "test_helper"
require "yaml"

class McpServerTest < ActiveSupport::TestCase
  setup do
    provision_mcp_servers!
  end

  test "discovers registered integrations" do
    codes = McpServerType.order(:code).pluck(:code)
    assert_includes codes, "hey"
    assert_includes codes, "teslamate"
    assert_includes codes, "toggltrack"
    assert_includes codes, "onepassword"
    assert_includes codes, "context"
    assert_includes codes, "slack"
  end

  test "sti fetch returns concrete class" do
    server = mcp_server_for("teslamate")
    assert_instance_of Emcp::Servers::TeslaMate::Server, server
  end

  test "every integration auth help has a title, description, and ordered steps" do
    McpServer.integration_classes.each do |klass|
      server = mcp_server_for(klass.server_id)
      help = server.auth_help_content
      assert help.present?, "#{klass.server_id} is missing auth help"
      assert help[:title].present?, "#{klass.server_id} auth help needs a title"
      assert help[:description].present?, "#{klass.server_id} auth help needs a description"
      assert Array(help[:steps]).any?, "#{klass.server_id} auth help needs steps"
      Array(help[:commands]).each do |command|
        refute_match(/auth token --quiet/, command[:value].to_s, "#{klass.server_id} must not offer a token-only copy command")
      end
    end
  end

  test "token_refresh_in_minutes blank disables scheduled refresh" do
    server = mcp_server_for("hey")
    server.update!(token_refresh_in_minutes: "")
    assert_nil server.reload.token_refresh_in_minutes
    refute server.token_refresh_enabled?

    server.update!(token_refresh_in_minutes: 60)
    assert_equal 60, server.token_refresh_in_minutes
    assert server.token_refresh_enabled?
  end

  test "service_token_refresh_in_minutes blank disables provider refresh schedule" do
    server = mcp_server_for("hey")
    server.update!(service_token_refresh_in_minutes: "")
    assert_nil server.reload.service_token_refresh_in_minutes
    refute server.service_token_refresh_enabled?

    server.update!(service_token_refresh_in_minutes: 90)
    assert_equal 90, server.service_token_refresh_in_minutes
    assert server.service_token_refresh_enabled?
  end

  test "provider defaults for service_token_refresh_in_minutes" do
    assert_equal 90, Emcp::Servers::GoogleWorkspace::Server.default_service_token_refresh_in_minutes
    assert_equal 1_320, Emcp::Servers::FattureInCloud::Server.default_service_token_refresh_in_minutes
    assert_equal 90, Emcp::Servers::Twitter::Server.default_service_token_refresh_in_minutes
    assert_equal 90, Emcp::Servers::Bluesky::Server.default_service_token_refresh_in_minutes
    assert_equal 10_080, Emcp::Servers::Hey::Server.default_service_token_refresh_in_minutes
    assert_equal 10_080, Emcp::Servers::Basecamp::Server.default_service_token_refresh_in_minutes
    assert_equal 50, Emcp::Servers::MicrosoftGraph::Server.default_service_token_refresh_in_minutes
    assert_equal 60, Emcp::Servers::Shopify::Server.default_service_token_refresh_in_minutes
  end

  test "teslamate tool catalog includes reports and run_sql" do
    server = mcp_server_for("teslamate")
    names = server.tool_catalog.map { |tool| tool[:name] }
    assert_includes names, "get_battery_capacity_trend"
    assert_includes names, "teslamate_run_sql"
    assert_includes names, "teslamate_get_database_schema"
    server.tool_catalog.each do |tool|
      assert_equal "object", tool[:output_schema][:type], "#{tool[:name]} missing output schema"
    end
  end

  test "server/discover advertises MCP 2026-07-28 for ChatGPT web" do
    server = mcp_server_for("teslamate")
    payload = JSON.parse(
      server.handle_mcp_json({
        jsonrpc: "2.0",
        id: "teslamate",
        method: "server/discover",
        params: {
          _meta: {
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientInfo" => { name: "openai-mcp", version: "1.0.0" },
          },
        },
      }.to_json),
    )
    result = payload.fetch("result")
    assert_equal "teslamate", payload["id"]
    assert_equal "complete", result["resultType"]
    assert_includes result.fetch("supportedVersions"), "2026-07-28"
    assert result.dig("capabilities", "tools")
    refute result.dig("capabilities", "tools", "listChanged")
    assert_equal "teslamate", result.dig("_meta", "io.modelcontextprotocol/serverInfo", "name")
    assert_equal 0, result["ttlMs"]
    assert_equal "private", result["cacheScope"]
  end

  test "tools/list includes object schemas and ChatGPT-required annotations" do
    server = mcp_server_for("teslamate")
    payload = JSON.parse(
      server.handle_mcp_json({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }.to_json),
    )
    listed = payload.dig("result", "tools")
    assert listed.present?

    listed.each do |tool|
      schema = tool.fetch("inputSchema")
      assert_equal "object", schema["type"], "#{tool["name"]} inputSchema.type must be object"
      assert schema.key?("properties"), "#{tool["name"]} must declare properties"
      output = tool.fetch("outputSchema")
      assert_equal "object", output["type"], "#{tool["name"]} outputSchema.type must be object"
      assert output.dig("properties", "text"), "#{tool["name"]} outputSchema must describe text"
      annotations = tool.fetch("annotations")
      %w[readOnlyHint destructiveHint openWorldHint].each do |key|
        assert_includes [true, false], annotations[key], "#{tool["name"]} missing boolean #{key}"
      end
    end
  end

  test "registered servers implement the runtime contract" do
    McpServer.integration_classes.each do |klass|
      server = mcp_server_for(klass.server_id)
      assert server.instance_variable_get(:@client),
        "#{klass.server_id} must implement replace_client!"
      assert_kind_of Array, server.credential_env_keys
      server.tool_catalog.each do |tool|
        assert_equal "object", tool.dig(:output_schema, :type),
          "#{klass.server_id} #{tool[:name]} must declare an object outputSchema"
      end
    end
  end

  test "service info copies service_state and auth_status as first-level keys" do
    server = mcp_server_for("hey")
    original_auth = Emcp::Servers::Hey::Server.instance_method(:fetch_auth_status)
    original_info = Emcp::Servers::Hey::Server.instance_method(:emcp_service_info)
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status) { { authenticated: true, source: "keyring" } }
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info) do
      { accounts: 2, authenticated: true, connected: true, service_state: "connected" }
    end

    payload = server.persist_service_probe!
    auth = server.auth_status

    assert_equal %w[service_state authenticated auth_info server emcp detail], payload.keys
    assert_equal server.reload.service_state, payload["service_state"]
    assert_equal auth[:authenticated] == true, payload["authenticated"]
    assert_equal "keyring", payload.dig("auth_info", "source")
    assert_nil payload["connected"]
    assert_nil payload.dig("detail", "authenticated")
    assert_nil payload.dig("detail", "connected")
    assert_nil payload.dig("detail", "service_state")
    assert_equal 2, payload.dig("detail", "accounts")
    assert server.connected?
  ensure
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status, original_auth) if original_auth
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info, original_info) if original_info
  end

  test "an unauthenticated server is disconnected without a service info probe" do
    server = mcp_server_for("hey")
    original_auth = Emcp::Servers::Hey::Server.instance_method(:fetch_auth_status)
    original_info = Emcp::Servers::Hey::Server.instance_method(:emcp_service_info)
    probed = false
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status) { { authenticated: false, error: "signed out" } }
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info) do
      probed = true
      { accounts: 1 }
    end

    payload = server.persist_service_probe!

    refute probed
    assert server.reload.disconnected?
    assert_equal "disconnected", payload["service_state"]
    assert_equal false, payload["authenticated"]
    assert_equal "signed out", payload.dig("auth_info", "error")
    assert_equal "signed out", payload.dig("detail", "error")
    assert_nil payload["connected"]
  ensure
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status, original_auth) if original_auth
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info, original_info) if original_info
  end

  test "an authenticated server disconnects when the live service info fails" do
    server = mcp_server_for("hey")
    original_auth = Emcp::Servers::Hey::Server.instance_method(:fetch_auth_status)
    original_info = Emcp::Servers::Hey::Server.instance_method(:emcp_service_info)
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status) { { authenticated: true, source: "keyring" } }
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info) { { error: "accounts unavailable" } }

    payload = server.persist_service_probe!

    assert server.reload.disconnected?
    assert_equal "disconnected", payload["service_state"]
    assert_equal true, payload["authenticated"]
    assert_equal "accounts unavailable", payload.dig("detail", "error")
  ensure
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status, original_auth) if original_auth
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info, original_info) if original_info
  end

  test "unimplemented contract methods raise NotImplementedError" do
    server = Class.new(McpServer).allocate

    assert_raises(NotImplementedError) { server.configure_tools }
    assert_raises(NotImplementedError) { server.apply_credentials({}) }
    assert_raises(NotImplementedError) { server.clear_credentials! }
    assert_raises(NotImplementedError) { server.emcp_service_info }
    assert_raises(NotImplementedError) { server.fetch_auth_status }
    assert_raises(NotImplementedError) { server.replace_client! }
    assert_raises(NotImplementedError) { server.credential_env_keys }
    assert_raises(NotImplementedError) { server.oauth_call(callback_url: "/", state: "s") }
    assert_raises(NotImplementedError) { server.oauth_exchange(callback_url: "/", params: {}) }
  end

  test "base McpServer can initialize without a runtime client" do
    server = McpServer.new(name: "Orphan", type: "McpServer")

    assert_instance_of McpServer, server
    assert_nil server.instance_variable_get(:@client)
  end

  test "mcp_url includes type code and instance id" do
    server = mcp_server_for("hey")
    assert_equal "#{Emcp.public_url}/servers/hey/#{server.id}/mcp", server.mcp_url
    assert_equal McpServer.fetch!("hey", server.id), server
  end

  test "search query parses tag: filters" do
    assert_equal({ text: "work", tags: [] }, McpServer.parse_search_query("work"))
    assert_equal({ text: "server1", tags: %w[tag1] }, McpServer.parse_search_query("server1 tag:tag1"))
    assert_equal({ text: "", tags: %w[tag1 tag2 tag3] }, McpServer.parse_search_query("tag:tag1,tag2,tag3"))
    assert_equal({ text: "server1 notes", tags: %w[work home] }, McpServer.parse_search_query("server1 tag:work,home notes"))
  end

  test "search ANDs free text with listed tags" do
    owner = users(:one)
    other = users(:two)
    named = mcp_server_for("hey", user: owner)
    named.update!(name: "server1", description: "office notes", tag_list: "tag1, extra")
    same_text = mcp_server_for("teslamate", user: owner)
    same_text.update!(name: "server1", description: "office notes", tag_list: "other")
    both_tags = mcp_server_for("basecamp", user: owner)
    both_tags.update!(name: "camp", description: "projects", tag_list: "tag1, tag2")
    theirs = mcp_server_for("hey", user: other)
    theirs.update!(name: "server1", description: "office notes", tag_list: "tag1")

    by_text = McpServer.for_user(owner).search("work")
    refute_includes by_text, named

    named.update!(description: "work fleet")
    by_text = McpServer.for_user(owner).search("work")
    assert_includes by_text, named.reload
    refute_includes by_text, same_text

    by_tag_and_text = McpServer.for_user(owner).search("server1 tag:tag1")
    assert_equal [ named.id ], by_tag_and_text.ids.sort

    by_tags = McpServer.for_user(owner).search("tag:tag1,tag2")
    assert_equal [ both_tags.id ], by_tags.ids.sort
    refute_includes by_tags, named
  end

  test "tags are scoped to the owning user" do
    owner = users(:one)
    other = users(:two)
    mine = mcp_server_for("hey", user: owner)
    theirs = mcp_server_for("hey", user: other)

    mine.update!(tag_list: "work, personal")
    theirs.update!(tag_list: "home")

    assert_equal %w[personal work], mine.reload.tag_list.sort
    assert_includes mine.available_tag_names, "work"
    refute_includes theirs.available_tag_names, "work"
  end

  test "type settings come from config/settings.yml" do
    assert_equal 30, Emcp.server_setting("hey", "timeout")
    assert_equal true, Emcp.server_setting("hey", "allow_write")
    assert_equal false, Emcp.server_setting("teslamate", "allow_write")
    assert_equal 45, Emcp.server_setting("onepassword", "timeout")
    assert_equal 100000, Emcp.server_setting("onepassword", "max_chars")
  end

  test "prepare_runtime applies type settings to ENV" do
    old_timeout = ENV["HEY_TIMEOUT"]
    old_max = ENV["EMCP_MAX_CHARS"]
    ENV.delete("HEY_TIMEOUT")
    ENV.delete("EMCP_MAX_CHARS")

    server = mcp_server_for("hey")
    server.instance_variable_set(:@runtime_prepared, false)
    server.send(:prepare_runtime)

    assert_equal "30", ENV["HEY_TIMEOUT"]
    assert_equal "12000", ENV["EMCP_MAX_CHARS"]
    assert_equal "true", ENV["HEY_ALLOW_WRITE"]
  ensure
    ENV["HEY_TIMEOUT"] = old_timeout
    ENV["EMCP_MAX_CHARS"] = old_max
  end

  test "persist_credentials writes instance server.yml" do
    server = mcp_server_for("basecamp")
    path = server.instance_settings_path
    FileUtils.rm_f(path)
    FileUtils.rm_f(File.join(server.data_dir, "credentials.env"))

    server.persist_credentials!(
      "BASECAMP_TOKEN" => "tok-123",
      "BASECAMP_ACCOUNT_ID" => "99",
    )

    stored = YAML.safe_load(File.read(path))
    assert_equal "tok-123", stored["BASECAMP_TOKEN"]
    assert_equal "99", stored["BASECAMP_ACCOUNT_ID"]
    refute File.file?(File.join(server.data_dir, "credentials.env"))
  ensure
    server&.persist_credentials!("BASECAMP_TOKEN" => nil, "BASECAMP_ACCOUNT_ID" => nil)
  end

  test "load_credentials mirrors encrypted credentials into server.yml" do
    server = mcp_server_for("homeassistant")
    FileUtils.rm_f(server.instance_settings_path)
    server.update_columns(credentials: { "HASS_SERVER" => "http://hass.local", "HASS_TOKEN" => "long-lived" }.to_json)

    server.load_credentials!

    stored = YAML.safe_load(File.read(server.instance_settings_path))
    assert_equal "http://hass.local", stored["HASS_SERVER"]
    assert_equal "long-lived", stored["HASS_TOKEN"]
  ensure
    server&.persist_credentials!("HASS_SERVER" => nil, "HASS_TOKEN" => nil)
  end

  test "load_credentials migrates credentials.env to server.yml" do
    server = mcp_server_for("toggltrack")
    FileUtils.rm_f(server.instance_settings_path)
    File.write(
      File.join(server.data_dir, "credentials.env"),
      "TOGGLTRACK_TOKEN=legacy-token\nTOGGLTRACK_WORKSPACE_ID=7\n",
      perm: 0o600,
    )

    server.load_credentials!

    assert File.file?(server.instance_settings_path)
    refute File.file?(File.join(server.data_dir, "credentials.env"))
    stored = YAML.safe_load(File.read(server.instance_settings_path))
    assert_equal "legacy-token", stored["TOGGLTRACK_TOKEN"]
    assert_equal "7", stored["TOGGLTRACK_WORKSPACE_ID"]
    assert_equal "legacy-token", ENV["TOGGLTRACK_TOKEN"]
  ensure
    server&.persist_credentials!("TOGGLTRACK_TOKEN" => nil, "TOGGLTRACK_WORKSPACE_ID" => nil)
    ENV.delete("TOGGLTRACK_TOKEN")
  end

  test "purge_legacy_storage removes leftover type dirs and keeps instances" do
    root = Rails.root.join("tmp", "mcp_purge_#{Process.pid}_#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(root.join("hey", "home"))
    FileUtils.mkdir_p(root.join("instances", "1"))
    File.write(root.join("hey", "home", "keep-me"), "x")
    File.write(root.join("instances", "1", "server.yml"), "TOKEN: a\n")

    removed = McpServer.purge_legacy_storage!(root: root)

    assert_includes removed, "hey"
    refute File.exist?(root.join("hey"))
    assert File.file?(root.join("instances", "1", "server.yml"))
  ensure
    FileUtils.rm_rf(root) if root
  end
end
