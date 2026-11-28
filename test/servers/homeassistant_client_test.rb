# frozen_string_literal: true

require "test_helper"

class HomeassistantClientTest < ActiveSupport::TestCase
  setup do
    @client = Emcp::Servers::HomeAssistant::Client.new
  end

  test "raw post sends the JSON body with --json before the API path" do
    body = '{"alias":"Night"}'
    path = "/api/config/automation/config/night"

    assert_equal [
      "--output=json",
      "raw",
      "post",
      "--json",
      body,
      path
    ], @client.raw("post", path, data: body)
  end

  test "raw get does not add a body flag" do
    assert_equal [ "--output=json", "raw", "get", "/api/states" ], @client.raw("get", "/api/states")
  end
end
