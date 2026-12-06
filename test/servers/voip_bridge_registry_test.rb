# frozen_string_literal: true

require "test_helper"
require "socket"
require "websocket/driver"

class VoipBridgeRegistryTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("voip")
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Emcp::Servers::Voip::BridgeRegistry.reset!
    @server.persist_credentials!("VOIP_BRIDGE_TOKEN" => "b" * 32, "VOIP_INBOUND_PIN" => "1234")
  end

  teardown do
    Rails.cache = @original_cache
    Emcp::Servers::Voip::BridgeRegistry.reset!
    %w[VOIP_BRIDGE_TOKEN VOIP_INBOUND_PIN].each { |key| ENV.delete(key) }
    @client_threads&.each { |thread| thread.kill }
    @sockets&.each { |socket| socket.close rescue nil }
  end

  test "a second socket replaces the first and a hello fills the cache" do
    first = connect
    second = connect
    second.driver.text(JSON.generate({
      "type" => "hello",
      "version" => "0.1.0",
      "activeCalls" => [ { "call_id" => "c-#{'a' * 32}", "state" => "up", "from" => "+390000000000", "to" => "777" } ]
    }))

    wait_until { Emcp::Servers::Voip::BridgeRegistry.snapshot(@server.id).calls.any? }
    wait_until { first.closed.any? }
    snapshot = Emcp::Servers::Voip::BridgeRegistry.snapshot(@server.id)

    assert snapshot.connected
    assert_equal "c-#{'a' * 32}", snapshot.calls.first["call_id"]
    policy = JSON.parse(pop_message(second))
    assert_equal "policy_sync", policy["type"]
    assert_equal true, policy["pinRequired"]
    refute policy.key?("pin")
    refute_includes policy.values.map(&:to_s), "1234"
  end

  test "ping gets a pong and a repeated event id is rejected" do
    client = connect
    pop_message(client)
    client.driver.text(JSON.generate({ "type" => "ping", "ts" => 42 }))
    pong = JSON.parse(pop_message(client))
    assert_equal "pong", pong["type"]
    assert_equal 42, pong["ts"]

    event = { "type" => "event", "eventId" => "evt-1", "name" => "call.ended", "callId" => "c-#{'a' * 32}" }
    client.driver.text(JSON.generate(event))
    first = JSON.parse(pop_message(client))
    client.driver.text(JSON.generate(event))
    second = JSON.parse(pop_message(client))

    assert_equal true, first["ok"]
    assert_equal false, second["ok"]
    assert_equal "replay", second["error"]
    assert_equal "ended", Emcp::Servers::Voip::BridgeRegistry.status(@server.id, "c-#{'a' * 32}")["state"]
  end

  test "a command waits for the ack on the socket" do
    client = connect
    pop_message(client)
    result = nil
    worker = Thread.new do
      result = Emcp::Servers::Voip::BridgeRegistry.command!(@server.id, "status", { "call_id" => "c-#{'a' * 32}" }, timeout: 2)
    end
    command = JSON.parse(pop_message(client))
    assert_equal "command", command["type"]
    assert_equal "status", command["op"]
    client.driver.text(JSON.generate({ "type" => "ack", "commandId" => command["commandId"], "ok" => true, "result" => { "state" => "up" } }))
    worker.join(2)

    assert_equal({ "state" => "up" }, result)
  end

  private

  def connect
    tcp = TCPServer.new("127.0.0.1", 0)
    accepted = nil
    acceptor = Thread.new { accepted = tcp.accept }
    client_io = TCPSocket.new("127.0.0.1", tcp.addr[1])
    client_io.binmode
    acceptor.join(2)
    tcp.close
    accepted.binmode
    messages = Queue.new
    closed = []
    driver = WebSocket::Driver.client(ClientSocket.new(client_io, "ws://127.0.0.1/servers/voip/#{@server.id}/bridge_ws"))
    driver.on(:message) { |event| messages << event.data }
    driver.on(:close) { closed << true }
    reader = Thread.new do
      Thread.current.report_on_exception = false
      loop { driver.parse(client_io.readpartial(4096)) }
    rescue EOFError, IOError, SystemCallError
      closed << true
    end
    driver.start
    head, = read_headers(accepted)
    Emcp::Servers::Voip::BridgeConnection.open(io: accepted, env: env_from(head), server: @server)
    @client_threads ||= []
    @sockets ||= []
    @client_threads << reader
    @sockets << client_io << accepted
    ClientHandle.new(driver, messages, closed)
  end

  def read_headers(io)
    data = +""
    data << io.readpartial(4096) until data.include?("\r\n\r\n")
    data.split("\r\n\r\n", 2)
  end

  def env_from(head)
    env = {
      "REQUEST_METHOD" => "GET",
      "REQUEST_URI" => "/servers/voip/#{@server.id}/bridge_ws",
      "PATH_INFO" => "/servers/voip/#{@server.id}/bridge_ws",
      "QUERY_STRING" => "",
      "rack.url_scheme" => "http"
    }
    head.split("\r\n").drop(1).each do |line|
      name, value = line.split(": ", 2)
      env["HTTP_#{name.upcase.tr("-", "_")}"] = value
    end
    env
  end

  def pop_message(client)
    message = client.messages.pop(timeout: 2)
    flunk "no websocket message" if message.nil?

    message
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until yield
      raise "timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  ClientHandle = Struct.new(:driver, :messages, :closed)
  class ClientSocket
    attr_reader :url

    def initialize(io, url)
      @io = io
      @url = url
    end

    def write(data)
      @io.write(data)
    end
  end
end
