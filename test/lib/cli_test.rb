# frozen_string_literal: true

require "test_helper"

class CliTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
    @hey = mcp_server_for("hey", user: @user)
    @context = create_context!(user: @user, name: "House", servers: [ @hey ])
  end

  test "lists contexts" do
    out = cli("context", "list")

    assert_includes out, "House"
    assert_includes out, @context.activity_log_code
    assert_includes out, "ACTIVE"
  end

  test "shows a context and its servers" do
    out = cli("context", "info", @context.activity_log_code)

    assert_includes out, "name          House"
    assert_includes out, @hey.activity_log_code
    assert_includes out, "MEMBERSHIP"
    assert_includes out, "active"
  end

  test "lists servers without contexts" do
    out = cli("server", "list")

    assert_includes out, @hey.activity_log_code
    assert_not_includes out, @context.activity_log_code
  end

  test "shows a server and its tool parameters" do
    @hey.update!(name: "Inbox")
    out = cli("server", "info", "Inbox")

    assert_includes out, "instance      #{@hey.activity_log_code}"
    assert_includes out, "hey_account_use"
    assert_includes out, "account (string, required)"
    assert_includes out, "hey_doctor"
  end

  test "calls a server tool with positional and named parameters" do
    calls = with_stubbed_call do
      out = cli("server", "call", @hey.activity_log_code, "hey_boxes", "work", "limit=5", "fetch_all=true")

      assert_equal "pong hey_boxes", out.strip
    end

    assert_equal [ @hey.activity_log_code, "hey_boxes", { "account" => "work", "limit" => 5, "fetch_all" => true } ], calls.last
  end

  test "rejects a tool call that omits a required parameter" do
    err = StringIO.new
    status = Cli.call([ "server", "call", @hey.activity_log_code, "hey_account_use" ], out: StringIO.new, err: err)

    assert_equal 1, status
    assert_includes err.string, "Missing account for hey_account_use"
  end

  test "prints a raised tool error without a backtrace" do
    with_stubbed_call(error: "Telegram bridge binary not found") do
      err = StringIO.new
      status = Cli.call([ "server", "call", @hey.activity_log_code, "hey_doctor" ], out: StringIO.new, err: err)

      assert_equal 1, status
      assert_equal "Telegram bridge binary not found\n", err.string
    end
  end

  test "returns the tool error text with a failing status" do
    with_stubbed_call(text: "ERROR: nope") do
      out = StringIO.new
      status = Cli.call([ "server", "call", @hey.activity_log_code, "hey_doctor" ], out: out, err: StringIO.new)

      assert_equal 1, status
      assert_equal "ERROR: nope\n", out.string
    end
  end

  test "rejects an unknown server" do
    err = StringIO.new
    status = Cli.call(%w[server info missing], out: StringIO.new, err: err)

    assert_equal 1, status
    assert_includes err.string, "No server named missing"
  end

  private

  def with_stubbed_call(text: nil, error: nil)
    calls = []
    McpServer.class_eval do
      alias_method :call_tool_without_cli_stub, :call_tool
      define_method(:call_tool) do |name, arguments|
        calls << [ activity_log_code, name, arguments ]
        raise error if error

        body = text || "pong #{name}"
        MCP::Tool::Response.new([ { type: "text", text: body } ])
      end
    end
    yield
    calls
  ensure
    McpServer.class_eval do
      alias_method :call_tool, :call_tool_without_cli_stub
      remove_method :call_tool_without_cli_stub
    end
  end

  def cli(*argv)
    out = StringIO.new
    status = Cli.call(argv, out: out, err: StringIO.new)
    assert_equal 0, status, out.string
    out.string
  end
end
