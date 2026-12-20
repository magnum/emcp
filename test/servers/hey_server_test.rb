# frozen_string_literal: true

require "test_helper"

class HeyServerTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("hey")
    @server.update!(allow_write: true)
  end

  test "fetch_auth_status uses the local HEY auth status" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) do |args, **_|
      if Array(args).include?("status")
        '{"authenticated":true,"source":"keyring"}'
      else
        '[{"id":1}]'
      end
    end

    status = @server.fetch_auth_status

    assert_equal true, status[:authenticated]
    assert_equal "keyring", status[:source]
  end

  test "fetch_auth_status is unauthenticated when the stored token is expired" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) do |args, **_|
      if Array(args).include?("status")
        '{"authenticated":true,"auth_type":"token"}'
      else
        raise Emcp::CliError, 'hey exited 3: {"ok":false,"error":"The access token expired.","code":"auth"}'
      end
    end

    status = @server.fetch_auth_status

    assert_equal false, status[:authenticated]
    assert_match(/access token expired/, status[:error])
  end

  test "emcp_service_info reports a live account list" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) { |*_, **_| '[{"id":1},{"id":2}]' }

    info = @server.emcp_service_info

    assert_nil info[:connected]
    assert_nil info[:authenticated]
    assert_equal 2, info[:accounts]
  end

  test "emcp_service_info reports the error when the account list fails" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) { |*_, **_| raise "not authenticated" }

    info = @server.emcp_service_info

    assert_nil info[:connected]
    assert_includes info[:error], "not authenticated"
  end

  test "emcp_service_info tool stores a failed live check" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) { |*_, **_| raise "not authenticated" }
    @server.define_singleton_method(:fetch_auth_status) { { authenticated: true, source: "keyring" } }

    result = @server.call_tool("emcp_service_info", {})
    payload = JSON.parse(result.content.first[:text])

    assert_equal "disconnected", payload["service_state"]
    assert_equal @server.service_state, payload["service_state"]
    assert_equal true, payload["authenticated"]
    assert_equal @server.auth_status[:authenticated] == true, payload["authenticated"]
    assert_equal "keyring", payload.dig("auth_info", "source")
    assert_nil payload["connected"]
    assert_nil payload.dig("detail", "authenticated")
    assert_nil payload.dig("detail", "connected")
    assert_nil payload.dig("detail", "service_state")
    assert_includes payload.dig("detail", "error"), "not authenticated"
    assert @server.reload.disconnected?
  end

  test "an auth failure from a tool marks the server disconnected" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) do |*|
      raise Emcp::CliError, 'hey exited 3: {"code":"auth","error":"not authenticated"}'
    end

    result = @server.call_tool("hey_accounts", {})

    assert_includes result.content.first[:text], "not authenticated"
    @server.reload
    assert @server.disconnected?
    assert_equal "disconnected", @server.service_info["service_state"]
    assert_equal "not authenticated", @server.service_info.dig("detail", "error")
  end

  test "hey auth status with authenticated false marks the server disconnected" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) { |*| '{"authenticated":false,"error":"signed out"}' }

    @server.call_tool("hey_auth_status", {})

    @server.reload
    assert @server.disconnected?
    assert_equal "signed out", @server.service_info.dig("detail", "error")
  end

  test "auth help tells the operator to import both tokens from a local browser login" do
    help = @server.auth_help_content
    text = [ help[:description], *help[:steps], help[:note], *help[:commands].map { |command| command[:label] } ].join(" ")

    assert_match(/browser/i, text)
    assert_match(/refresh token/i, text)
    assert_match(/two weeks/i, text)
    refute help[:commands].any? { |command| command[:value].include?("hey auth token") }
    assert_match(/refresh token/i, @server.auth_fields.find { |field| field[:name] == "hey_credentials_json" }[:label])
  end

  test "importing credentials.json writes a refreshable HEY session" do
    Dir.mktmpdir do |home|
      previous_home = ENV["HOME"]
      ENV["HOME"] = home
      client = @server.instance_variable_get(:@client)
      client.define_singleton_method(:run) do |args, **_|
        if Array(args).include?("status")
          '{"authenticated":true,"auth_type":"oauth","refresh_available":true,"storage":"file"}'
        else
          '[{"id":1}]'
        end
      end

      payload = {
        "https://app.hey.com" => {
          "access_token" => "access",
          "refresh_token" => "refresh",
          "expires_at" => 1_800_000_000,
          "oauth_type" => "oauth",
        },
      }
      assert @server.apply_credentials(
        "hey_credentials_json" => JSON.generate(payload),
        "hey_install_id" => "install-1",
      )

      stored = JSON.parse(File.read(File.join(home, ".config", "hey-cli", "credentials.json")))
      assert_equal "refresh", stored.dig("https://app.hey.com", "refresh_token")
      assert_equal "install-1", File.read(File.join(home, ".config", "hey-cli", "install_id")).strip
      assert_equal 10_080, @server.reload.service_token_refresh_in_minutes
    ensure
      ENV["HOME"] = previous_home
    end
  end

  test "credentials.json without a refresh token is rejected" do
    error = assert_raises(RuntimeError) do
      @server.apply_credentials(
        "hey_credentials_json" => JSON.generate(
          "https://app.hey.com" => { "access_token" => "access", "refresh_token" => "", "oauth_type" => "token" },
        ),
        "hey_install_id" => "install-1",
      )
    end
    assert_match(/refresh token/, error.message)
  end

  test "a non-auth tool error leaves the service state unchanged" do
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) { |*| raise Emcp::CliError, "hey exited 1: unknown box" }

    @server.call_tool("hey_accounts", {})

    assert @server.reload.created?
  end

  test "catalog covers hey-cli v1.15.0 families" do
    names = @server.tool_catalog.map { |tool| tool[:name] }

    %w[
      hey_boxes hey_box hey_search hey_search_filters hey_threads hey_thread_list hey_attachments
      hey_labels hey_label hey_collections hey_collection
      hey_contacts hey_contact hey_contact_groups hey_screener hey_screener_approve
      hey_drafts hey_draft hey_compose hey_reply hey_forward
      hey_move hey_bubble_up hey_calendars hey_events hey_event_day
      hey_habits hey_habit_create hey_timetrack_categories
      hey_account_senders hey_account_settings hey_message_delete hey_bundle
      hey_shares hey_notifications hey_recycling hey_redelivery
    ].each do |name|
      assert_includes names, name
    end

    refute_includes names, "hey_threads_read"
    assert_equal "0.4.0", @server.class.version
    assert tool("hey_message_delete")[:write]
    assert tool("hey_thread_list")[:input_schema][:properties].key?(:view)
  end

  test "search uses official refinements instead of a local box scan" do
    search = tool("hey_search")
    properties = search[:input_schema][:properties]

    assert properties.key?(:query)
    assert properties.key?(:from)
    assert properties.key?(:date)
    assert properties.key?(:inbox)
    assert properties.key?(:attachment)
    refute properties.key?(:after)
    refute properties.key?(:unseen_only)
    refute properties.key?(:deep)
    refute properties.key?(:limit)
  end

  test "tools omit --limit where hey-cli 1.8.1 rejects it" do
    %w[hey_workflow hey_screener hey_screener_history hey_search hey_contacts].each do |name|
      properties = tool(name)[:input_schema][:properties]
      refute properties.key?(:limit), "#{name} must not advertise limit"
    end

    assert tool("hey_screener_history")[:input_schema][:properties].key?(:page)
    assert tool("hey_screener_history")[:input_schema][:properties].key?(:fetch_all)
    refute tool("hey_workflow")[:input_schema][:properties].key?(:fetch_all)
  end

  test "compose and reply accept paragraphs, markdown, html, and drafts" do
    compose = tool("hey_compose")
    reply = tool("hey_reply")

    assert compose[:input_schema][:properties].key?(:paragraphs)
    assert compose[:input_schema][:properties].key?(:message_html)
    assert compose[:input_schema][:properties].key?(:draft)
    assert compose[:input_schema][:properties].key?(:from)
    assert compose[:input_schema][:properties].key?(:no_name_tag)
    refute_includes compose[:input_schema].fetch(:required, []), "subject"
    assert_equal [ "topic_id" ], reply[:input_schema][:required]
    assert tool("hey_draft_edit")[:input_schema][:properties].key?(:from)
    assert tool("hey_event_edit")[:input_schema][:properties].key?(:occurrence)
    assert tool("hey_event_edit")[:input_schema][:properties].key?(:apply_to)
  end

  test "compose sends joined paragraphs as Markdown" do
    payload = @server.send(
      :hey_write_payload,
      paragraphs: [ "Hi Alex,", "Tuesday **works**.", "Sam" ],
    )
    argv = @server.instance_variable_get(:@client).compose(subject: "Lunch", to: "a@b.com", **payload)

    assert_equal({ message: "Hi Alex,\n\nTuesday **works**.\n\nSam" }, payload)
    assert_includes argv, "-m"
    assert_equal "Hi Alex,\n\nTuesday **works**.\n\nSam", argv[argv.index("-m") + 1]
    refute_includes argv, "--message-html"
  end

  test "compose as_html still converts paragraphs to HEY HTML" do
    payload = @server.send(
      :hey_write_payload,
      paragraphs: [ "Hi Alex,", "- One", "- Two" ],
      as_html: true,
    )
    argv = @server.instance_variable_get(:@client).compose(subject: "Lunch", **payload)

    assert_includes argv, "--message-html"
    html = argv[argv.index("--message-html") + 1]
    assert_includes html, "<div>Hi Alex,</div>"
    assert_includes html, "<ul><li>One</li><li>Two</li></ul>"
  end

  test "format_hey_email_body still builds Trix HTML" do
    html = @server.format_hey_email_body(paragraphs: [ "Ciao Luca,", "Seconda idea.", "Antonio" ])
    assert_equal(
      "<div>Ciao Luca,</div><div><br></div><div>Seconda idea.</div><div><br></div><div>Antonio</div>",
      html,
    )
  end

  test "skill documents the official noun-first CLI" do
    text = File.read(Rails.root.join("servers/hey/skills/hey/SKILL.md"))
    assert_includes text, "hey box view"
    assert_includes text, "hey thread read"
    assert_includes text, "hey search"
    assert_includes text, "hey account list"
    assert_includes text, "eMCP MCP tools"
    assert_includes text, "v1.15.0"
    assert_includes text, "hey thread list"
    assert_includes text, "hey message delete"
    refute_includes text, "hey threads <topic_id>"
  end

  private

  def tool(name)
    @server.tool_catalog.find { |candidate| candidate[:name] == name }.tap do |definition|
      assert definition, "missing tool #{name}"
    end
  end
end
