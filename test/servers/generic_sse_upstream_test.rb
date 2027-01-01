# frozen_string_literal: true

require "test_helper"
require "json"
require "socket"

class GenericSseUpstreamTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("generic")
    @requests = []
    clear_generic_env!
  end

  teardown do
    clear_generic_env!
    @server&.clear_credentials! if @server&.persisted?
  end

  test "status connects to a stateless SSE-only upstream without a session id" do
    with_sse_upstream do |url|
      client = Emcp::Servers::Generic::Client.new(
        url: url,
        token: "secret-token",
        auth_type: "token",
        token_in: "header",
      )

      status = client.status

      assert_equal 1, status["tools"]
      assert_equal "GBrain", status["server"]
      assert_includes @requests.map { |row| row[:method] }, "initialize"
      assert_includes @requests.map { |row| row[:method] }, "notifications/initialized"
      assert_includes @requests.map { |row| row[:method] }, "tools/list"
      assert @requests.all? { |row| row[:session_id].blank? }
      assert @requests.all? { |row| row[:user_agent].to_s.start_with?("eMCP") }
      assert_equal "Bearer secret-token", @requests.first[:authorization]
    end
  end

  test "tools lists remote tools from SSE payloads with an empty resources capability" do
    with_sse_upstream do |url|
      client = Emcp::Servers::Generic::Client.new(
        url: url,
        token: "secret-token",
        auth_type: "token",
        token_in: "header",
      )

      tools = client.tools

      assert_equal [ "ping" ], tools.map { |tool| tool["name"] }
      assert_equal({ "type" => "object", "properties" => {} }, tools.first["inputSchema"])
    end
  end

  test "configure and service probes succeed against an SSE-only upstream" do
    with_sse_upstream do |url|
      @server.with_instance_credentials do
        @server.apply_credentials(
          "generic_url" => url,
          "generic_auth_type" => "token",
          "generic_token_in" => "header",
          "generic_token" => "secret-token",
          "generic_allow_write" => "true",
        )
      end

      assert_equal true, @server.auth_status(force: true)[:authenticated]

      info = @server.persist_service_probe!
      assert_equal "connected", info["service_state"]
      assert_equal true, info["authenticated"]
      assert_equal "connected", @server.reload.service_state
      assert_equal 1, info.dig("detail", "tools")
      assert_equal "GBrain", info.dig("detail", "server")

      catalog = @server.tool_catalog
      assert_equal "ping", catalog.find { |tool| tool[:name] == "ping" }[:name]
      assert_equal true, catalog.find { |tool| tool[:name] == "ping" }[:enabled]
    end
  end

  test "get_server stays readable when the remote tool catalog raises" do
    @server.update!(
      service_info: {
        "service_state" => "disconnected",
        "authenticated" => false,
        "detail" => { "tools" => 3, "error" => "previous failure" },
      },
    )
    original = Emcp::Servers::Generic::Server.instance_method(:tool_catalog)
    Emcp::Servers::Generic::Server.define_method(:tool_catalog) do
      raise LoadError, "cannot load such file -- event_stream_parser"
    end

    host = Emcp::HostMcp.new(users(:one))
    details = host.send(:server_details, @server.id.to_s)

    assert_equal @server.id, details[:id]
    assert_equal 3, details[:tool_count]
    assert_equal "previous failure", details[:service_info].dig("detail", "error")
  ensure
    Emcp::Servers::Generic::Server.define_method(:tool_catalog, original) if original
  end

  test "notification SSE without a JSON-RPC result still completes initialize" do
    with_sse_upstream(notification_body: ":\n\n") do |url|
      client = Emcp::Servers::Generic::Client.new(
        url: url,
        token: "secret-token",
        auth_type: "token",
        token_in: "header",
      )

      assert_equal 1, client.status["tools"]
    end
  end

  private

  def with_sse_upstream(notification_body: nil)
    tcp = TCPServer.new("127.0.0.1", 0)
    port = tcp.addr[1]
    requests = @requests
    thread = Thread.new do
      loop do
        socket = tcp.accept
        Thread.new(socket) do |client|
          serve_sse_mcp(client, requests, notification_body: notification_body)
        end
      end
    rescue IOError, Errno::EBADF
      nil
    end

    yield "http://127.0.0.1:#{port}/mcp"
  ensure
    tcp&.close
    thread&.kill
    thread&.join(1)
  end

  def serve_sse_mcp(socket, requests, notification_body:)
    headers = {}
    socket.gets.to_s
    while (line = socket.gets)
      break if line == "\r\n" || line.nil?

      name, value = line.split(":", 2)
      headers[name.to_s.downcase] = value.to_s.strip
    end
    length = headers["content-length"].to_i
    body = length.positive? ? socket.read(length).to_s : ""
    payload = JSON.parse(body)
    requests << {
      method: payload["method"],
      session_id: headers["mcp-session-id"],
      authorization: headers["authorization"],
      user_agent: headers["user-agent"],
      accept: headers["accept"],
    }

    method = payload["method"].to_s
    id = payload["id"]
    response_body =
      case method
      when "initialize"
        sse_message(
          jsonrpc: "2.0",
          id: id,
          result: {
            protocolVersion: "2025-03-26",
            capabilities: { tools: { listChanged: true }, resources: {} },
            serverInfo: { name: "GBrain", version: "1.0.0" },
          },
        )
      when "notifications/initialized"
        notification_body || sse_message(jsonrpc: "2.0", method: "notifications/message", params: {})
      when "tools/list"
        sse_message(
          jsonrpc: "2.0",
          id: id,
          result: {
            tools: [
              {
                name: "ping",
                description: "Ping the remote brain",
                inputSchema: { type: "object", properties: {} },
              },
            ],
          },
        )
      else
        sse_message(jsonrpc: "2.0", id: id, error: { code: -32601, message: "Method not found" })
      end

    socket.write(
      "HTTP/1.1 200 OK\r\n" \
      "Content-Type: text/event-stream\r\n" \
      "Content-Length: #{response_body.bytesize}\r\n" \
      "Connection: close\r\n" \
      "\r\n" \
      "#{response_body}",
    )
  ensure
    socket.close
  end

  def sse_message(payload)
    "event: message\ndata: #{JSON.generate(payload)}\n\n"
  end

  def clear_generic_env!
    %w[
      GENERIC_URL
      GENERIC_AUTH_TYPE
      GENERIC_TOKEN_IN
      GENERIC_TOKEN_KEY
      GENERIC_TOKEN
      GENERIC_REFRESH_TOKEN
      GENERIC_OAUTH_CLIENT_ID
      GENERIC_OAUTH_CLIENT_SECRET
      GENERIC_OAUTH_TOKEN_URL
      GENERIC_OAUTH_AUTHORIZATION_URL
      GENERIC_OAUTH_RESOURCE
      GENERIC_OAUTH_SCOPES
      GENERIC_OAUTH_TOKEN_AUTH_METHOD
    ].each { |key| ENV.delete(key) }
  end
end
