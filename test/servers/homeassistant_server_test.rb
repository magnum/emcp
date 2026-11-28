# frozen_string_literal: true

require "test_helper"

class HomeassistantServerTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("homeassistant")
    @calls = []
    calls = @calls
    client = @server.instance_variable_get(:@client)
    client.define_singleton_method(:run) do |args, truncate: true|
      calls << args
      "{}"
    end
  end

  test "hass_raw post passes the JSON body with --json when writes are enabled" do
    @server.update!(allow_write: true)
    body = '{"alias":"Night"}'
    path = "/api/config/automation/config/night"

    @server.call_tool("hass_raw", { "method" => "POST", "path" => path, "data" => body })

    assert_equal [ "--output=json", "raw", "post", "--json", body, path ], @calls.last
    refute_includes @calls.last, "--data"
  end

  test "hass_raw post stays disabled until allow_write is on" do
    @server.update!(allow_write: false)

    assert_raises(SecurityError) do
      @server.call_tool("hass_raw", {
        "method" => "post",
        "path" => "/api/config/automation/config/night",
        "data" => "{}"
      })
    end
    assert_empty @calls
  end
end
