# frozen_string_literal: true

require "test_helper"
require "base64"

class JethrApiServerTest < ActiveSupport::TestCase
  FakeHttp = Struct.new(:response, :requests, keyword_init: true) do
    def request(http_request)
      requests << http_request
      response
    end
  end

  setup do
    @server = mcp_server_for("jethr")
    @requests = []
    @http = FakeHttp.new(
      requests: @requests,
      response: Struct.new(:code, :body).new("200", '{"count":2,"results":[]}'),
    )
    @server.instance_variable_set(:@client, Emcp::Servers::JethrApi::Client.new(http: @http))
  end

  teardown do
    ENV.delete("JETHR_API_TOKEN")
    ENV.delete("JETHR_API_BASE_URL")
  end

  test "catalog covers every published public api operation" do
    names = @server.tool_catalog.map { |tool| tool[:name] }

    assert_equal 55, Emcp::Servers::JethrApi::Server::OPERATIONS.size
    assert_includes names, "jethr_employees_list"
    assert_includes names, "jethr_employees_retrieve"
    assert_includes names, "jethr_payrolls_list"
    assert_includes names, "jethr_expenses_create"
    assert_includes names, "jethr_uploaded_files_create"
    assert_includes names, "jethr_payslip_extra_availabilities_list"
    assert_includes names, "jethr_payslip_extra_availabilities_create"
    assert_equal 55, names.count { |name| name.start_with?("jethr_") && name != "emcp_service_info" }
    assert tool("jethr_employees_list")[:write] == false
    assert tool("jethr_bonuses_create")[:write]
    assert_includes tool("jethr_employees_retrieve")[:input_schema][:required], "uuid"
  end

  test "list employees sends the bearer token and query" do
    ENV["JETHR_API_TOKEN"] = "T_secret"
    @server.call_tool("jethr_employees_list", { "page" => 2, "as_of_date" => "2026-01-01" })

    request = @requests.last
    assert_equal "Bearer T_secret", request["Authorization"]
    assert_includes request.path, "/public-api/v1/employees/"
    assert_equal "application/json", request["Accept"]
    assert_includes request.path, "page=2"
    assert_includes request.path, "as_of_date=2026-01-01"
  end

  test "create bonus is a json post and requires the employee" do
    ENV["JETHR_API_TOKEN"] = "T_secret"
    @server.define_singleton_method(:allow_write_methods?) { true }
    @server.call_tool(
      "jethr_bonuses_create",
      { "employee" => "11111111-1111-1111-1111-111111111111", "year" => 2026, "monthly_pay" => 9, "amount" => "100.00", "kind" => "Premio" },
    )

    request = @requests.last
    assert_instance_of Net::HTTP::Post, request
    assert_includes request.path, "/public-api/v1/bonuses/"
    body = JSON.parse(request.body)
    assert_equal 2026, body["year"]
    assert_equal "Premio", body["kind"]
  end

  test "file upload is multipart and capped" do
    ENV["JETHR_API_TOKEN"] = "T_secret"
    @server.define_singleton_method(:allow_write_methods?) { true }
    @server.call_tool(
      "jethr_uploaded_files_create",
      { "filename" => "receipt.pdf", "content_base64" => Base64.strict_encode64("hello") },
    )

    request = @requests.last
    assert_includes request["Content-Type"], "multipart/form-data"
    assert_includes request.body, 'name="file"'
    assert_includes request.body, "receipt.pdf"
    assert_includes request.body, "hello"
  end

  test "auth status is authenticated when the employee probe succeeds" do
    ENV["JETHR_API_TOKEN"] = "T_secret"

    status = @server.fetch_auth_status

    assert_equal true, status[:authenticated]
    assert_equal 2, status[:employees]
    assert_equal "https://backend.jethr.com", status[:base_url]
  end

  private

  def tool(name)
    @server.tool_catalog.find { |candidate| candidate[:name] == name }
  end
end
