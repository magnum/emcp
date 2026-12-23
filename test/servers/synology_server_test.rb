# frozen_string_literal: true

require "test_helper"
require_relative "synology_client_test"

class SynologyServerTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("synology")
    @server.update!(allow_write: false)
    wipe_instance_settings!
  end

  teardown do
    wipe_instance_settings!
    %w[SYNOLOGY_URL SYNOLOGY_USERNAME SYNOLOGY_PASSWORD SYNOLOGY_OTP_CODE SYNOLOGY_DEVICE_ID SYNOLOGY_VERIFY_SSL].each do |key|
      ENV.delete(key)
    end
  end

  test "catalog covers nas reads and keeps mutations behind allow write" do
    catalog = @server.tool_catalog
    names = catalog.map { |tool| tool[:name] }

    assert_includes names, "synology_system_info"
    assert_includes names, "synology_list_shares"
    assert_includes names, "synology_search_files"
    assert_includes names, "synology_download_tasks"
    assert_includes names, "synology_list_users"
    assert_includes names, "synology_containers"
    assert_includes names, "synology_luns"
    assert_includes names, "synology_call"
    assert_equal false, tool("synology_list_shares")[:write]
    assert_equal true, tool("synology_delete")[:write]
    assert_equal true, tool("synology_download_create")[:write]
    assert_equal true, tool("synology_create_user")[:write]
    assert_equal false, tool("synology_call")[:write]
    assert_equal false, tool("synology_delete")[:enabled]
  end

  test "list shares returns the client payload" do
    @server.instance_variable_set(:@client, ClientDouble.new(list_shares: [ { "name" => "documents", "path" => "/documents" } ]))

    data = tool_data("synology_list_shares")

    assert_equal "/documents", data.first["path"]
  end

  test "write tools and mutating api calls stay disabled" do
    assert_raises(SecurityError) { @server.call_tool("synology_delete", { "path" => "/documents/a.txt" }) }

    error = assert_raises(SecurityError) do
      @server.call_tool("synology_call", { "api" => "SYNO.FileStation.Delete", "method" => "start" })
    end
    assert_match(/write method disabled/, error.message)
  end

  test "synology call forwards a read to the dsm api" do
    client = ClientDouble.new
    @server.instance_variable_set(:@client, client)

    data = tool_data("synology_call", { "api" => "SYNO.Docker.Container", "method" => "list", "post" => false, "params" => { "type" => "all" } })

    assert_equal true, data["ok"]
    assert_equal [ "SYNO.Docker.Container", "list" ], client.invocations.first.first(2)
    assert_equal({ "type" => "all" }, client.invocations.first.last[:params])
    assert_equal false, client.invocations.first.last[:post]
  end

  test "a 2fa login stores the device token and drops the one-time code" do
    @server.persist_credentials!(
      "SYNOLOGY_URL" => "https://nas.local:5001",
      "SYNOLOGY_USERNAME" => "admin",
      "SYNOLOGY_PASSWORD" => "s3cret",
      "SYNOLOGY_OTP_CODE" => "123456",
    )
    script = SynologyClientTest::Script.new
    script.once(
      path: "/auth.cgi",
      method: "login",
      version: "6",
      body: { "success" => true, "data" => { "sid" => "SID", "synotoken" => "TOK", "did" => "DID-1" } },
    )
    script.once(
      path: "/entry.cgi",
      api: "SYNO.Core.System",
      method: "info",
      body: { "success" => true, "data" => { "model" => "DS920+", "firmware_ver" => "DSM 7.2-64570" } },
    )
    @server.instance_variable_set(:@client, Emcp::Servers::Synology::Client.new(transport: script, sleeper: ->(_seconds) {}))

    status = @server.fetch_auth_status

    assert_equal true, status[:authenticated]
    assert_equal "DS920+", status[:model]
    assert_equal "DSM 7.2-64570", status[:version]
    assert_equal true, status[:device_token]
    assert_equal "DID-1", ENV["SYNOLOGY_DEVICE_ID"]
    assert_nil ENV["SYNOLOGY_OTP_CODE"]
    assert_equal "https://nas.local:5001", status[:url]
  end

  class ClientDouble
    attr_reader :invocations

    def initialize(list_shares: [])
      @list_shares = list_shares
      @invocations = []
    end

    def list_shares
      @list_shares
    end

    def invoke(api, method, version: nil, params: {}, post: false)
      @invocations << [ api, method, { version: version, params: params, post: post } ]
      { "ok" => true }
    end
  end

  private

  def wipe_instance_settings!
    path = @server&.instance_settings_path
    File.delete(path) if path && File.file?(path)
  end

  def tool(name)
    @server.tool_catalog.find { |entry| entry[:name] == name }
  end

  def tool_data(name, arguments = {})
    @server.call_tool(name, arguments).structured_content["data"]
  end
end
