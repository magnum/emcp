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
    %w[VOIP_BRIDGE_TOKEN VOIP_INBOUND_PIN VOIP_GROKBOT_WEBHOOK_URL VOIP_GROKBOT_WEBHOOK_AUTH VOIP_DEST_ALLOWLIST VOIP_MAX_CALLS_PER_DAY VOIP_MAX_CONCURRENT].each { |key| ENV.delete(key) }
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

  test "an event is forwarded once and a dialing call stays visible" do
    @server.persist_credentials!(
      "VOIP_GROKBOT_WEBHOOK_URL" => "https://example.test/hook",
      "VOIP_GROKBOT_WEBHOOK_AUTH" => "d" * 32,
    )
    client = connect
    pop_message(client)
    call_id = "c-#{'a' * 32}"
    client.driver.text(JSON.generate({ "type" => "event", "eventId" => "evt-start", "name" => "call.started", "callId" => call_id }))
    assert_equal true, JSON.parse(pop_message(client))["ok"]
    assert_equal 0, Webhook.where(webhookable: @server).count
    assert_equal "dialing", Emcp::Servers::Voip::BridgeRegistry.list(@server.id, active_only: true, limit: 10)["calls"].first["state"]

    ended = { "type" => "event", "eventId" => "evt-end", "name" => "call.ended", "callId" => call_id, "to" => "+390000000000", "summary" => "avviso" }
    client.driver.text(JSON.generate(ended))
    assert_equal true, JSON.parse(pop_message(client))["ok"]
    client.driver.text(JSON.generate(ended))
    assert_equal "replay", JSON.parse(pop_message(client))["error"]

    rows = Webhook.where(webhookable: @server)
    assert_equal 1, rows.count
    assert_includes rows.first.body, "call.ended"
    refute_includes rows.first.body, "1234"
    assert_equal "ended", Emcp::Servers::Voip::BridgeRegistry.status(@server.id, call_id)["state"]
  end

  test "voip_call_start checks the allowlist before the socket and keeps the daily slot" do
    @server.update!(allow_write: true)
    @server.persist_credentials!(
      "VOIP_DEST_ALLOWLIST" => "+390000000000",
      "VOIP_MAX_CALLS_PER_DAY" => "1",
      "VOIP_MAX_CONCURRENT" => "1",
    )
    client = connect
    pop_message(client)
    Emcp::Servers::Voip::BridgeRegistry.hello(@server.id, [ { "call_id" => "c-#{'d' * 32}", "state" => "dialing", "direction" => "outbound" } ])
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    assert_equal "C'è già una chiamata in corso", error.message
    assert_nil client.messages.pop(timeout: 0.05)
    Emcp::Servers::Voip::BridgeRegistry.hello(@server.id, [])
    @server.persist_credentials!("VOIP_MAX_CONCURRENT" => "2")
    client = connect
    pop_message(client)

    assert_raises(SecurityError) do
      @server.update!(allow_write: false)
      @server.call_tool("voip_call_start", { "to" => "+390000000000", "purpose" => "avviso", "mode" => "announce", "announce_text" => "ciao" })
    end
    @server.update!(allow_write: true)
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "transfer", announce_text: "ciao")
    end
    assert_equal "mode deve essere conversation o announce", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      @server.start_outbound(to: "+390000000001", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    assert_equal "Destinazione fuori allowlist", error.message
    assert_nil client.messages.pop(timeout: 0.05)

    result = nil
    worker = Thread.new do
      result = @server.start_outbound(to: "00390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    command = JSON.parse(pop_message(client))
    assert_equal "start", command["op"]
    assert_equal "+390000000000", command["args"]["to"]
    assert_equal "announce", command["args"]["mode"]
    client.driver.text(JSON.generate({
      "type" => "ack", "commandId" => command["commandId"], "ok" => true,
      "result" => { "call_id" => "c-#{'b' * 32}", "status" => "dialing" }
    }))
    worker.join(2)
    assert_equal "dialing", result["status"]
    assert_equal [ "c-#{'b' * 32}" ], Emcp::Servers::Voip::BridgeRegistry.list(@server.id, active_only: true, limit: 10)["calls"].map { |call| call["call_id"] }

    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    assert_match(/massimo di 1/, error.message)
    assert_nil client.messages.pop(timeout: 0.05)
  end

  test "a rejected ack gives the daily slot back" do
    @server.persist_credentials!("VOIP_DEST_ALLOWLIST" => "+390000000000", "VOIP_MAX_CALLS_PER_DAY" => "1")
    client = connect
    pop_message(client)
    error = nil
    worker = Thread.new do
      @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    rescue Emcp::Servers::Voip::Client::Error => raised
      error = raised
    end
    command = JSON.parse(pop_message(client))
    client.driver.text(JSON.generate({ "type" => "ack", "commandId" => command["commandId"], "ok" => false, "error" => "tts_unavailable" }))
    worker.join(2)
    assert_equal "tts_unavailable", error.message

    result = nil
    again = Thread.new do
      result = @server.start_outbound(to: "+390000000000", purpose: "avviso", mode: "announce", announce_text: "ciao")
    end
    second = JSON.parse(pop_message(client))
    assert_equal "start", second["op"]
    client.driver.text(JSON.generate({
      "type" => "ack", "commandId" => second["commandId"], "ok" => true,
      "result" => { "call_id" => "c-#{'c' * 32}", "status" => "dialing" }
    }))
    again.join(2)
    assert_equal "dialing", result["status"]
  end

  test "conversation mode starts without announce text and status keeps the outcome" do
    @server.update!(allow_write: true)
    @server.persist_credentials!(
      "VOIP_DEST_ALLOWLIST" => "+390000000000",
      "VOIP_GROKBOT_WEBHOOK_URL" => "https://example.test/hook",
      "VOIP_GROKBOT_WEBHOOK_AUTH" => "d" * 32,
    )
    client = connect
    pop_message(client)
    call_id = "c-#{'e' * 32}"

    result = nil
    worker = Thread.new do
      result = @server.start_outbound(to: "+390000000000", purpose: "fissare un appuntamento", context: "domani pomeriggio", persona: "segreteria", mode: "conversation")
    end
    command = JSON.parse(pop_message(client))
    assert_equal "conversation", command["args"]["mode"]
    assert_equal "", command["args"]["announce_text"]
    assert_equal "segreteria", command["args"]["persona"]
    assert_equal "domani pomeriggio", command["args"]["context"]
    client.driver.text(JSON.generate({
      "type" => "ack", "commandId" => command["commandId"], "ok" => true,
      "result" => { "call_id" => call_id, "status" => "dialing" }
    }))
    worker.join(2)
    assert_equal "dialing", result["status"]

    ended = {
      "type" => "event", "eventId" => "evt-outcome", "name" => "call.ended", "callId" => call_id,
      "summary" => "appuntamento martedì alle 10", "outcome" => "agreed", "details" => "martedì alle 10",
      "turns" => [ { "role" => "agent", "text" => "Sono l'assistente automatico di Antonio Molinari." } ]
    }
    client.driver.text(JSON.generate(ended))
    assert_equal true, JSON.parse(pop_message(client))["ok"]
    status = Emcp::Servers::Voip::BridgeRegistry.status(@server.id, call_id)
    assert_equal "agreed", status["outcome"]
    assert_equal "martedì alle 10", status["details"]
    assert_equal "agent", status["turns"].first["role"]
    body = Webhook.where(webhookable: @server).order(:id).last.body
    assert_includes body, "agreed"
    assert_includes body, "martedì alle 10"

    injected = nil
    injector = Thread.new do
      injected = @server.inject_context(call_id:, text: "Mario conferma martedì")
    end
    inject = JSON.parse(pop_message(client))
    assert_equal "inject", inject["op"]
    assert_equal "Mario conferma martedì", inject["args"]["text"]
    client.driver.text(JSON.generate({ "type" => "ack", "commandId" => inject["commandId"], "ok" => true, "result" => { "ok" => true } }))
    injector.join(2)
    assert_equal true, injected["ok"]
  end

  test "voip_call_status keeps a pending request and the ended transcript" do
    @server.update!(allow_write: true)
    @server.persist_credentials!(
      "VOIP_DEST_ALLOWLIST" => "+390000000000",
      "VOIP_GROKBOT_WEBHOOK_URL" => "https://example.test/hook",
      "VOIP_GROKBOT_WEBHOOK_AUTH" => "d" * 32,
    )
    client = connect
    pop_message(client)
    call_id = "c-#{'f' * 32}"
    client.driver.text(JSON.generate({
      "type" => "event", "eventId" => "evt-request", "name" => "call.request", "callId" => call_id,
      "requestId" => "req-1", "request" => "solo alle 21 con caparra", "deliverVia" => "whatsapp",
      "direction" => "outbound", "to" => "+390000000000", "callStillLive" => true
    }))
    assert_equal true, JSON.parse(pop_message(client))["ok"]

    live = Emcp::Servers::Voip::Client.new(@server).call_status(call_id)
    assert_equal [ {
      "request_id" => "req-1",
      "request" => "solo alle 21 con caparra",
      "deliver_via" => "whatsapp"
    } ], live["pending_requests"]

    client.driver.text(JSON.generate({
      "type" => "event", "eventId" => "evt-ended", "name" => "call.ended", "callId" => call_id,
      "outcome" => "pending",
      "details" => "data domani, ora 20:30, persone 2, nome Antonio Molinari. Proposta: solo alle 21 con caparra",
      "turns" => [
        { "role" => "caller", "at" => "2026-12-07T18:00:00Z", "text" => "solo alle 21 con caparra" },
        { "role" => "agent", "at" => "2026-12-07T18:00:04Z", "text" => "Devo chiedere, verifico" }
      ],
      "pending_requests" => [ {
        "request_id" => "req-1",
        "request" => "solo alle 21 con caparra",
        "deliver_via" => "whatsapp"
      } ]
    }))
    assert_equal true, JSON.parse(pop_message(client))["ok"]

    status = Emcp::Servers::Voip::Client.new(@server).call_status(call_id)
    assert_equal "pending", status["outcome"]
    assert_includes status["details"], "ora 20:30"
    assert_includes status["details"], "persone 2"
    assert_includes status["details"], "Antonio Molinari"
    assert_includes status["details"], "solo alle 21 con caparra"
    assert_equal "caller", status["turns"].first["role"]
    assert_equal "2026-12-07T18:00:00Z", status["turns"].first["at"]
    assert_equal "agent", status["turns"].last["role"]
    assert_equal "2026-12-07T18:00:04Z", status["turns"].last["at"]
    assert_equal "solo alle 21 con caparra", status["pending_requests"].first["request"]

    bodies = Webhook.where(webhookable: @server).order(:id).pluck(:body)
    assert bodies.any? { |body| body.include?("call.request") && body.include?("solo alle 21 con caparra") }
    assert bodies.any? { |body| body.include?("call.ended") && body.include?("pending") }
  end

  test "voip_call_status shows outcome details and the transcript" do
    client = connect
    pop_message(client)
    call_id = "c-#{'a' * 32}"
    client.driver.text(JSON.generate({
      "type" => "event", "eventId" => "evt-transcript", "name" => "call.ended", "callId" => call_id,
      "outcome" => "pending",
      "details" => { "text" => "proposta alle 21, 2 persone", "inferred" => true },
      "turns" => [
        { "role" => "caller", "at" => "2026-12-07T01:21:00Z", "text" => "solo alle 21" },
        { "role" => "agent", "at" => "2026-12-07T01:21:04Z", "text" => "verifico" }
      ]
    }))
    assert_equal true, JSON.parse(pop_message(client))["ok"]

    status = Emcp::Servers::Voip::Client.new(@server).call_status(call_id)
    assert_equal "pending", status["outcome"]
    assert_equal true, status["details"]["inferred"]
    assert_equal "proposta alle 21, 2 persone", status["details"]["text"]
    assert_equal "caller", status["turns"].first["role"]
    assert_equal "2026-12-07T01:21:00Z", status["turns"].first["at"]
    assert_equal "solo alle 21", status["turns"].first["text"]
    assert_equal "agent", status["turns"].last["role"]

    missed = "c-#{'b' * 32}"
    client.driver.text(JSON.generate({
      "type" => "event", "eventId" => "evt-missed", "name" => "call.ended", "callId" => missed,
      "outcome" => "failed", "details" => { "text" => "", "inferred" => false }, "turns" => []
    }))
    assert_equal true, JSON.parse(pop_message(client))["ok"]
    missed_status = Emcp::Servers::Voip::Client.new(@server).call_status(missed)
    assert_equal "failed", missed_status["outcome"]
    assert_equal false, missed_status["details"]["inferred"]
    assert_equal [], missed_status["turns"]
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
