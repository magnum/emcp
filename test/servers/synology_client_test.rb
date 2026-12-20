# frozen_string_literal: true

require "test_helper"
require "json"
require "openssl"
require "socket"
require "uri"

class SynologyClientTest < ActiveSupport::TestCase
  setup do
    @script = Script.new
    @client = Emcp::Servers::Synology::Client.new(transport: @script, sleeper: ->(_seconds) {})
    ENV["SYNOLOGY_URL"] = "https://nas.local:5001"
    ENV["SYNOLOGY_USERNAME"] = "admin"
    ENV["SYNOLOGY_PASSWORD"] = "s3cret"
  end

  teardown do
    %w[SYNOLOGY_URL SYNOLOGY_USERNAME SYNOLOGY_PASSWORD SYNOLOGY_OTP_CODE SYNOLOGY_DEVICE_ID SYNOLOGY_VERIFY_SSL].each do |key|
      ENV.delete(key)
    end
  end

  test "normalize url picks the scheme and drops userinfo" do
    assert_equal "http://nas.local:5000", Emcp::Servers::Synology::Client.normalize_url("nas.local:5000")
    assert_equal "https://nas.local:5001", Emcp::Servers::Synology::Client.normalize_url("nas.local:5001")
    assert_equal "https://nas.local:5001", Emcp::Servers::Synology::Client.normalize_url("https://admin:pw@nas.local:5001/web")
  end

  test "a local https address logs in when certificate verification is off" do
    with_mismatched_tls_nas do |port|
      ENV["SYNOLOGY_URL"] = "https://127.0.0.1:#{port}"
      ENV["SYNOLOGY_VERIFY_SSL"] = "false"
      client = Emcp::Servers::Synology::Client.new(sleeper: ->(_seconds) {})

      assert_equal "DS920+", client.system_info["model"]
    end
  end

  test "certificate verification rejects a NAS certificate for another host" do
    with_mismatched_tls_nas do |port|
      ENV["SYNOLOGY_URL"] = "https://127.0.0.1:#{port}"
      ENV["SYNOLOGY_VERIFY_SSL"] = "true"
      client = Emcp::Servers::Synology::Client.new(sleeper: ->(_seconds) {})

      error = assert_raises(Emcp::Servers::Synology::Error) { client.system_info }
      assert_match(/certificate|hostname/i, error.message)
    end
  end

  test "login posts the password and keeps it out of the url" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: system_body)

    info = @client.system_info

    assert_equal "DS920+", info["model"]
    login = @script.calls.find { |call| call[:uri].path.end_with?("auth.cgi") }
    assert_nil login[:uri].query
    assert_includes login[:body], "passwd=s3cret"
    assert_includes login[:body], "version=7"
    assert_includes login[:body], "enable_syno_token=yes"
    assert_equal :post, login[:method]
  end

  test "a redirect is refused and is not retried" do
    @script.once(path: "/auth.cgi", method: "login", status: 302, body: "")

    error = assert_raises(Emcp::Servers::Synology::Error) { @client.system_info }

    assert_match(/redirect/i, error.message)
    assert_equal 1, @script.calls.size
  end

  test "an account error does not try older auth versions" do
    @script.once(path: "/auth.cgi", method: "login", body: { "success" => false, "error" => { "code" => 400 } })

    error = assert_raises(Emcp::Servers::Synology::Error) { @client.system_info }

    assert_match(/incorrect password/, error.message)
    assert_equal 1, @script.calls.size
  end

  test "auth falls through to the next version when the first is missing" do
    @script.once(path: "/auth.cgi", method: "login", version: "7", body: { "success" => false, "error" => { "code" => 102 } })
    @script.once(path: "/auth.cgi", method: "login", version: "6", body: session_body)
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: system_body)

    assert_equal "DS920+", @client.system_info["model"]
    versions = @script.calls.select { |call| call[:uri].path.end_with?("auth.cgi") }.map { |call| form(call)["version"] }
    assert_equal %w[7 6], versions
  end

  test "the first otp login tries auth version 6 and stores the device token" do
    ENV["SYNOLOGY_OTP_CODE"] = "123456"
    @script.once(path: "/auth.cgi", method: "login", version: "6", body: session_body(did: "DID-1"))
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: system_body)

    @client.system_info

    login = form(@script.calls.first)
    assert_equal "6", login["version"]
    assert_equal "123456", login["otp_code"]
    assert_equal "yes", login["enable_device_token"]
    assert_equal "DID-1", @client.issued_device_id
  end

  test "a stored device token is sent instead of the otp" do
    ENV["SYNOLOGY_DEVICE_ID"] = "DID-9"
    ENV["SYNOLOGY_OTP_CODE"] = "123456"
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: system_body)

    @client.system_info

    login = form(@script.calls.first)
    assert_equal "7", login["version"]
    assert_equal "DID-9", login["device_id"]
    refute login.key?("otp_code")
  end

  test "an expired session logs in again and retries once" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body("SID-1"))
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: { "success" => false, "error" => { "code" => 119 } })
    @script.once(path: "/auth.cgi", method: "login", body: session_body("SID-2"))
    @script.once(path: "/entry.cgi", api: "SYNO.Core.System", method: "info", body: system_body)

    assert_equal "DS920+", @client.system_info["model"]
    sids = @script.calls.filter_map { |call| form(call)["_sid"] }
    assert_equal [ "SID-1", "SID-2" ], sids
  end

  test "network errors do not keep the password or session id" do
    @script.explode("connection failed passwd=hunter2&_sid=LIVESESSION")

    error = assert_raises(Emcp::Servers::Synology::Error) { @client.system_info }

    refute_includes error.message, "hunter2"
    refute_includes error.message, "LIVESESSION"
    assert_includes error.message, "passwd=***"
  end

  test "list shares asks for timestamps as a json array" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.FileStation.List",
      method: "list_share",
      body: {
        "success" => true,
        "data" => { "shares" => [ { "name" => "documents", "path" => "/documents", "desc" => "Docs", "iswritable" => true } ] },
      },
    )

    shares = @client.list_shares

    assert_equal "documents", shares.first["name"]
    assert_equal '["time"]', form(@script.calls.last)["additional"]
  end

  test "delete refuses a system path before calling the nas" do
    error = assert_raises(Emcp::Servers::Synology::Error) { @client.delete_path("/volume1/photos") }

    assert_match(/system path/, error.message)
    assert_empty @script.calls
  end

  test "delete refuses a share root" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.FileStation.List",
      method: "getinfo",
      body: {
        "success" => true,
        "data" => { "files" => [ { "name" => "documents", "path" => "/documents", "isdir" => true } ] },
      },
    )

    error = assert_raises(Emcp::Servers::Synology::Error) { @client.delete_path("/documents") }

    assert_match(/share root/, error.message)
    refute @script.calls.any? { |call| form(call)["api"] == "SYNO.FileStation.Delete" }
  end

  test "file info treats a per-entry error as not found" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.FileStation.List",
      method: "getinfo",
      body: { "success" => true, "data" => { "files" => [ { "code" => 408, "path" => "/missing" } ] } },
    )

    assert_raises(Emcp::Servers::Synology::NotFound) { @client.file_info("/missing") }
  end

  test "search retries when dsm discards the task" do
    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "start", body: { "success" => true, "data" => { "taskid" => "gone" } })
    2.times do
      @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "list", body: { "success" => true, "data" => { "finished" => true } })
    end
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "stop", body: { "success" => true, "data" => {} })
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "clean", body: { "success" => true, "data" => {} })
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "start", body: { "success" => true, "data" => { "taskid" => "ok" } })
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.FileStation.Search",
      method: "list",
      body: {
        "success" => true,
        "data" => { "finished" => true, "total" => 1, "files" => [ { "name" => "a.pdf", "path" => "/documents/a.pdf", "isdir" => false } ] },
      },
    )
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "stop", body: { "success" => true, "data" => {} })
    @script.once(path: "/entry.cgi", api: "SYNO.FileStation.Search", method: "clean", body: { "success" => true, "data" => {} })

    found = @client.search_files("/documents", "pdf")

    assert_equal [ "a.pdf" ], found.map { |file| file["name"] }
  end

  test "download create rejects a non-url and sends a json url list" do
    error = assert_raises(Emcp::Servers::Synology::Error) { @client.create_download("file:///etc/passwd") }
    assert_match(/magnet/, error.message)

    @script.once(path: "/auth.cgi", method: "login", body: session_body)
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.FileStation.List",
      method: "getinfo",
      body: { "success" => true, "data" => { "files" => [ { "name" => "downloads", "path" => "/downloads", "isdir" => true } ] } },
    )
    @script.once(
      path: "/entry.cgi",
      api: "SYNO.DownloadStation2.Task",
      method: "create",
      body: { "success" => true, "data" => { "task_id" => [ "task-1" ] } },
    )

    result = @client.create_download("magnet:?xt=urn:btih:abc", destination: "downloads")

    assert_equal [ "task-1" ], result["task_id"]
    created = form(@script.calls.last)
    assert_equal "downloads", created["destination"]
    assert_equal '["magnet:?xt=urn:btih:abc"]', created["url"]
    assert_equal "false", created["create_list"]
    assert_equal :post, @script.calls.last[:method]
  end

  test "describe api does not log in" do
    @script.once(
      path: "/query.cgi",
      api: "SYNO.API.Info",
      method: "query",
      body: { "success" => true, "data" => { "SYNO.Docker.Container" => { "path" => "entry.cgi", "minVersion" => 1, "maxVersion" => 1 } } },
    )

    info = @client.describe_api("SYNO.Docker.Container")

    assert_equal "entry.cgi", info["path"]
    assert @script.calls.all? { |call| call[:uri].path.end_with?("query.cgi") }
  end

  class Script
    attr_reader :calls

    def initialize
      @calls = []
      @rules = []
      @boom = nil
    end

    def once(path:, body:, status: 200, api: nil, method: nil, version: nil)
      @rules << { path: path, api: api, method: method, version: version, status: status, body: body, remaining: 1 }
    end

    def explode(message)
      @boom = message
    end

    def call(env)
      @calls << env
      raise @boom if @boom

      if env[:uri].path.end_with?("query.cgi") && form_values(env)["api"] != "SYNO.API.Info"
        return json_response({ "success" => false, "error" => { "code" => 102 } })
      end

      rule = @rules.find { |candidate| candidate[:remaining] > 0 && matches?(candidate, env) }
      raise "no Synology rule for #{env[:uri].path} #{form_values(env).slice("api", "method", "version").inspect}" unless rule

      rule[:remaining] -= 1
      json_response(rule[:body], rule[:status])
    end

    private

    def matches?(rule, env)
      return false unless env[:uri].path.end_with?(rule[:path])

      values = form_values(env)
      return false if rule[:api] && values["api"] != rule[:api]
      return false if rule[:method] && values["method"] != rule[:method]
      return false if rule[:version] && values["version"] != rule[:version]

      true
    end

    def form_values(env)
      query = URI.decode_www_form(env[:uri].query.to_s).to_h
      body = env[:body].is_a?(String) ? URI.decode_www_form(env[:body]).to_h : {}
      query.merge(body)
    rescue ArgumentError
      {}
    end

    def json_response(body, status = 200)
      payload = body.is_a?(String) ? body : JSON.generate(body)
      { status: status, body: payload, headers: { "content-type" => "application/json" } }
    end
  end

  private

  def with_mismatched_tls_nas
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse("/CN=synology-nas")
    cert.issuer = cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new("SHA256"))

    tcp = TCPServer.new("127.0.0.1", 0)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    ssl = OpenSSL::SSL::SSLServer.new(tcp, context)
    thread = Thread.new do
      loop do
        socket = ssl.accept
        serve_synology_tls_request(socket)
      rescue OpenSSL::SSL::SSLError, IOError, Errno::EPIPE, Errno::ECONNRESET
        nil
      end
    rescue IOError, Errno::EBADF
      nil
    end

    yield tcp.addr[1]
  ensure
    tcp&.close
    thread&.kill
    thread&.join(1)
  end

  def serve_synology_tls_request(socket)
    request = socket.gets.to_s
    headers = {}
    while (line = socket.gets)
      break if line == "\r\n"

      name, value = line.split(":", 2)
      headers[name.to_s.downcase] = value.to_s.strip
    end
    length = headers["content-length"].to_i
    body = length.positive? ? socket.read(length).to_s : ""
    payload = synology_tls_payload(request, body)
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
  ensure
    socket&.close
  end

  def synology_tls_payload(request, body)
    target = request.split[1].to_s
    values = URI.decode_www_form(URI.parse(target).query.to_s).to_h.merge(URI.decode_www_form(body).to_h)
    if target.include?("auth.cgi") && values["method"] == "login"
      JSON.generate(session_body)
    elsif values["api"] == "SYNO.API.Info"
      JSON.generate("success" => false, "error" => { "code" => 102 })
    else
      JSON.generate(system_body)
    end
  rescue URI::InvalidURIError, ArgumentError
    JSON.generate("success" => false, "error" => { "code" => 100 })
  end

  def session_body(sid = "SID-1", did: nil)
    data = { "sid" => sid, "synotoken" => "TOK" }
    data["did"] = did if did
    { "success" => true, "data" => data }
  end

  def system_body
    { "success" => true, "data" => { "model" => "DS920+", "firmware_ver" => "DSM 7.2-64570" } }
  end

  def form(call)
    URI.decode_www_form(call[:body].to_s).to_h.merge(URI.decode_www_form(call[:uri].query.to_s).to_h)
  end
end
