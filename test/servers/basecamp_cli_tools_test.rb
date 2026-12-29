# frozen_string_literal: true

require "test_helper"

class BasecampCliToolsTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("basecamp")
    @server.update!(allow_write: true)
    @calls = []
    client = @server.instance_variable_get(:@client)
    calls = @calls
    client.define_singleton_method(:run) do |args, **_|
      calls << args
      { "ok" => true, "data" => { "id" => 1 } }.to_json
    end
  end

  test "catalog covers the Basecamp CLI 0.36.0 edits" do
    names = @server.tool_catalog.map { |tool| tool[:name] }

    %w[
      basecamp_message_update basecamp_file_show basecamp_file_update
      basecamp_chat_update basecamp_chat_delete basecamp_timeline
    ].each { |name| assert_includes names, name }

    assert_equal "0.4.0", @server.class.version
    assert_includes File.read(Rails.root.join("servers/basecamp/skills/basecamp/SKILL.md")), "v0.36.0"
    timeline = @server.tool_catalog.find { |tool| tool[:name] == "basecamp_timeline" }
    assert timeline[:input_schema][:properties].key?(:since)
    assert timeline[:input_schema][:properties].key?(:until)
  end

  test "message update sends the content version from the edited read" do
    @server.call_tool("basecamp_message_update", {
      "id" => "789",
      "body" => "new body",
      "content_version" => "1069479400",
      "project" => "42",
    })

    assert_equal [
      "messages", "update", "789", "--json",
      "--body", "new body",
      "--content-version", "1069479400",
      "--in", "42",
    ], @calls.sole
  end

  test "message update refuses a text change without a version or overwrite" do
    result = @server.call_tool("basecamp_message_update", { "id" => "789", "body" => "new body" })

    assert_match(/content_version or overwrite/, result.structured_content.fetch("text"))
    assert_empty @calls
  end

  test "chat delete forces the permanent delete and accepts a line id alone" do
    @server.call_tool("basecamp_chat_delete", { "id" => "111" })

    assert_equal [ "chat", "delete", "111", "--json", "--force" ], @calls.sole
  end

  test "timeline passes an inclusive account-wide range" do
    @server.call_tool("basecamp_timeline", {
      "since" => "2026-12-01",
      "until" => "2026-12-07",
      "fetch_all" => true,
    })

    assert_equal [
      "timeline", "--json",
      "--since", "2026-12-01",
      "--until", "2026-12-07",
      "--all",
    ], @calls.sole
  end

  test "document update sends the content version" do
    @server.call_tool("basecamp_file_update", {
      "id" => "789",
      "content" => "new content",
      "content_version" => "1069479400",
      "project" => "42",
    })

    assert_equal [
      "files", "update", "789", "--json",
      "--content", "new content",
      "--content-version", "1069479400",
      "--in", "42",
    ], @calls.sole
  end
end
