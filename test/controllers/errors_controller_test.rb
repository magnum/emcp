# frozen_string_literal: true

require "test_helper"

class ErrorsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @show_exceptions = Rails.application.env_config["action_dispatch.show_exceptions"]
    @show_detailed = Rails.application.env_config["action_dispatch.show_detailed_exceptions"]
    Rails.application.env_config["action_dispatch.show_exceptions"] = :all
    Rails.application.env_config["action_dispatch.show_detailed_exceptions"] = false
  end

  teardown do
    Rails.application.env_config["action_dispatch.show_exceptions"] = @show_exceptions
    Rails.application.env_config["action_dispatch.show_detailed_exceptions"] = @show_detailed
    restore_home_index
  end

  test "signed-in html request shows the cause, service output, and stacktrace" do
    post sign_in_path, params: { email: users(:one).email, password: "password123" }
    raise_from_home("Fatture in Cloud API 503: <!DOCTYPE html><html><title>Servizio temporaneamente non disponibile</title></html>")

    get root_path

    assert_response :internal_server_error
    assert_select "h1", text: "The request could not be completed"
    assert_match "Fatture in Cloud API 503", response.body
    assert_match "Servizio temporaneamente non disponibile", response.body
    assert_select "pre", text: /Servizio temporaneamente non disponibile/
    assert_select "pre", text: /errors_controller_test|home_controller|in `index'|raise_from_home/
    assert_no_match(/We're sorry, but something went wrong/, response.body)
  end

  test "anonymous html request keeps the generic error page" do
    raise_from_home("Fatture in Cloud API 503: <!DOCTYPE html><html>down</html>")

    get root_path

    assert_response :internal_server_error
    assert_match(/We're sorry, but something went wrong/, response.body)
    assert_no_match(/Servizio temporaneamente non disponibile|Fatture in Cloud API 503/, response.body)
    assert_no_match(/Stacktrace/, response.body)
  end

  test "auth page renders a binary service error instead of failing" do
    post sign_in_path, params: { email: users(:one).email, password: "password123" }
    server = mcp_server_for("whatsapp")
    binary = "<!DOCTYPE html><html><title>Servizio temporaneamente non disponibile</title></html>".dup.force_encoding(Encoding::ASCII_8BIT)
    server_class = server.class
    original = server_class.instance_method(:fetch_auth_status)
    server_class.define_method(:fetch_auth_status) do |**_|
      { authenticated: false, error: binary }
    end

    get auth_mcp_server_path(server)

    assert_response :success
    assert_select "pre", text: /Servizio temporaneamente non disponibile/
  ensure
    server_class.define_method(:fetch_auth_status, original) if server_class && original
  end

  private

  def raise_from_home(message)
    HomeController.class_eval do
      alias_method :index_without_error_page_test, :index unless method_defined?(:index_without_error_page_test)
      define_method(:index) { raise RuntimeError, message }
    end
  end

  def restore_home_index
    return unless HomeController.method_defined?(:index_without_error_page_test)

    HomeController.class_eval do
      alias_method :index, :index_without_error_page_test
      remove_method :index_without_error_page_test
    end
  end
end
