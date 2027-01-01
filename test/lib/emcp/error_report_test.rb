# frozen_string_literal: true

require "test_helper"

class Emcp::ErrorReportTest < ActiveSupport::TestCase
  test "utf8 converts a binary service body" do
    binary = "Servizio temporaneamente non disponibile".dup.force_encoding(Encoding::ASCII_8BIT)

    text = Emcp::ErrorReport.utf8(binary)

    assert_equal Encoding::UTF_8, text.encoding
    assert_equal "Servizio temporaneamente non disponibile", text
  end

  test "report redacts tokens and keeps the external status" do
    error = RuntimeError.new("Fatture in Cloud API 503: token=super-secret-value <html>down</html>")
    error.set_backtrace([ "app/controllers/home_controller.rb:4:in `index'" ])
    request = ActionDispatch::Request.new(
      "action_dispatch.exception" => error,
      "action_dispatch.original_path" => "/servers/3/auth",
      "action_dispatch.original_request_method" => "GET",
      "PATH_INFO" => "/500",
      "REQUEST_METHOD" => "GET",
      "rack.input" => StringIO.new,
    )

    report = Emcp::ErrorReport.new(request)

    assert_equal 500, report.status
    assert_equal "GET /servers/3/auth", report.request_line
    assert_match "Fatture in Cloud API 503", report.service_output
    assert_no_match "super-secret-value", report.service_output
    assert_match "[redacted]", report.service_output
    assert_match "home_controller.rb", report.stacktrace
  end
end
