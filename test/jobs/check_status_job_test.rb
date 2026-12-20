# frozen_string_literal: true

require "test_helper"

class CheckStatusJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include ActionMailer::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  setup do
    @user = users(:one)
    @hey = mcp_server_for("hey")
    @home = mcp_server_for("homeassistant")
    @context = create_context!(name: "House status", servers: [ @hey, @home ])
    clear_enqueued_jobs
    @originals = {
      Emcp::Servers::Hey::Server => {
        auth: Emcp::Servers::Hey::Server.instance_method(:fetch_auth_status),
        info: Emcp::Servers::Hey::Server.instance_method(:emcp_service_info),
      },
      Emcp::Servers::HomeAssistant::Server => {
        auth: Emcp::Servers::HomeAssistant::Server.instance_method(:fetch_auth_status),
        info: Emcp::Servers::HomeAssistant::Server.instance_method(:emcp_service_info),
      },
    }
  end

  teardown do
    @originals.each do |server_class, methods|
      server_class.define_method(:fetch_auth_status, methods[:auth])
      server_class.define_method(:emcp_service_info, methods[:info])
    end
  end

  test "emails the context owner when a member fails the live check" do
    stub_hey(authenticated: false, error: "session rejected")
    stub_home(authenticated: true)

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end

    mail = ActionMailer::Base.deliveries.last
    assert_equal [ @user.email ], mail.to
    assert_match(/House status/, mail.subject)
    assert_match(@hey.name, mail.body.encoded)
    assert_match(@hey.activity_log_code, mail.body.encoded)
    assert_match(/session rejected/, mail.body.encoded)
    assert_match(/Disconnected/, mail.body.encoded)
    assert_match(/Connected/, mail.body.encoded)
    assert_match(@home.name, mail.body.encoded)
    @hey.reload
    assert @hey.disconnected?
    assert_equal "disconnected", @hey.service_info["service_state"]
    assert_equal false, @hey.service_info["authenticated"]
    assert_equal "session rejected", @hey.service_info.dig("detail", "error")
    assert_nil @hey.service_info["connected"]
  end

  test "does not email when every member is connected" do
    stub_hey(authenticated: true)
    stub_home(authenticated: true)

    assert_no_emails do
      CheckStatusJob.perform_now(@context.id)
    end
    assert @hey.reload.connected?
    assert_equal "connected", @hey.service_info["service_state"]
    assert_equal true, @hey.service_info["authenticated"]
  end

  test "does not repeat the email for the same server before the threshold" do
    stub_hey(authenticated: false, error: "session rejected")
    stub_home(authenticated: true)

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end
    detected_at = membership_for(@hey).not_auth_detected_at
    assert detected_at

    travel 1.hour do
      assert_no_emails do
        CheckStatusJob.perform_now(@context.id)
      end
    end
    assert_equal detected_at.to_i, membership_for(@hey).not_auth_detected_at.to_i

    travel Emcp.check_status_threshold + 1.second do
      assert_emails 1 do
        CheckStatusJob.perform_now(@context.id)
      end
    end
  end

  test "a newly disconnected server sends at once and the mail lists every current failure" do
    extra = mcp_server_for("toggltrack")
    @context.context_memberships.create!(mcp_server: extra)
    extra_original = {
      auth: Emcp::Servers::TogglTrack::Server.instance_method(:fetch_auth_status),
      info: Emcp::Servers::TogglTrack::Server.instance_method(:emcp_service_info),
    }
    stub_hey(authenticated: false, error: "session rejected")
    stub_home(authenticated: true)
    stub_service(Emcp::Servers::TogglTrack::Server, authenticated: true)

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end

    stub_service(Emcp::Servers::TogglTrack::Server, authenticated: false, error: "token rejected")

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end

    disconnected, connected = mail_sections(ActionMailer::Base.deliveries.last)
    assert_includes disconnected, @hey.name
    assert_includes disconnected, extra.name
    assert_not_includes disconnected, @home.name
    assert_includes connected, @home.name
  ensure
    if extra_original
      Emcp::Servers::TogglTrack::Server.define_method(:fetch_auth_status, extra_original[:auth])
      Emcp::Servers::TogglTrack::Server.define_method(:emcp_service_info, extra_original[:info])
    end
  end

  test "after the threshold a still disconnected server is notified and a recovered one is connected" do
    extra = mcp_server_for("toggltrack")
    @context.context_memberships.create!(mcp_server: extra)
    extra_original = {
      auth: Emcp::Servers::TogglTrack::Server.instance_method(:fetch_auth_status),
      info: Emcp::Servers::TogglTrack::Server.instance_method(:emcp_service_info),
    }
    stub_hey(authenticated: false, error: "session rejected")
    stub_home(authenticated: true)
    stub_service(Emcp::Servers::TogglTrack::Server, authenticated: false, error: "token rejected")

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end

    stub_hey(authenticated: true)
    assert_no_emails do
      CheckStatusJob.perform_now(@context.id)
    end
    assert_nil membership_for(@hey).not_auth_detected_at

    travel Emcp.check_status_threshold + 1.second do
      assert_emails 1 do
        CheckStatusJob.perform_now(@context.id)
      end
    end

    disconnected, connected = mail_sections(ActionMailer::Base.deliveries.last)
    assert_includes disconnected, extra.name
    assert_not_includes disconnected, @hey.name
    assert_includes connected, @hey.name
    assert_includes connected, @home.name
    assert_not_includes connected, extra.name
  ensure
    if extra_original
      Emcp::Servers::TogglTrack::Server.define_method(:fetch_auth_status, extra_original[:auth])
      Emcp::Servers::TogglTrack::Server.define_method(:emcp_service_info, extra_original[:info])
    end
  end

  test "a server that recovers and fails again is notified immediately" do
    stub_hey(authenticated: false, error: "session rejected")
    stub_home(authenticated: true)

    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end

    stub_hey(authenticated: true)
    assert_no_emails do
      CheckStatusJob.perform_now(@context.id)
    end

    stub_hey(authenticated: false, error: "session rejected")
    assert_emails 1 do
      CheckStatusJob.perform_now(@context.id)
    end
  end

  test "schedules the next check after the interval" do
    stub_hey(authenticated: true)
    stub_home(authenticated: true)
    clear_enqueued_jobs

    CheckStatusJob.perform_now(@context.id)

    enqueued = enqueued_jobs.select { |job| job[:job] == CheckStatusJob }
    assert_equal 1, enqueued.size
    assert_equal [ @context.id ], enqueued.first[:args]
    assert enqueued.first[:at], "expected a delayed follow-up"
  end

  test "ensure_running enqueues one job per context" do
    clear_enqueued_jobs
    CheckStatusJob.ensure_running!(@context)
    CheckStatusJob.ensure_running!(@context)

    matches = enqueued_jobs.select { |job| job[:job] == CheckStatusJob && job[:args] == [ @context.id ] }
    assert_equal 1, matches.size
  end

  test "check status settings come from config/settings.yml" do
    assert_equal 1800, Settings.emcp.check_status.interval
    assert_equal 86_400, Settings.emcp.check_status.threshold_per_server
    assert_equal 1800, Emcp.status_interval
    assert_equal 86_400, Emcp.check_status_threshold
    assert_equal 1800, with_check_status_setting("nope") { Emcp.status_interval }
    assert_equal 86_400, with_check_status_setting("nope") { Emcp.check_status_threshold }
    assert_equal 1800, with_check_status_setting(0) { Emcp.status_interval }
  end

  test "an unauthenticated server is disconnected without a service info probe" do
    probed = false
    Emcp::Servers::Hey::Server.define_method(:fetch_auth_status) { { authenticated: false, error: "signed out" } }
    Emcp::Servers::Hey::Server.define_method(:emcp_service_info) do
      probed = true
      {}
    end
    stub_home(authenticated: true)

    CheckStatusJob.perform_now(@context.id)

    refute probed
    assert @hey.reload.disconnected?
    assert_equal false, @hey.service_info["authenticated"]
    assert_equal "disconnected", @hey.service_info["service_state"]
  end

  private

  def stub_hey(authenticated:, error: nil)
    stub_service(Emcp::Servers::Hey::Server, authenticated:, error:)
  end

  def stub_home(authenticated:, error: nil)
    stub_service(Emcp::Servers::HomeAssistant::Server, authenticated:, error:)
  end

  def stub_service(server_class, authenticated:, error: nil)
    server_class.define_method(:fetch_auth_status) do
      status = { authenticated: authenticated }
      status[:error] = error if error
      status
    end
    server_class.define_method(:emcp_service_info) { {} }
  end

  def with_check_status_setting(value)
    original = Emcp.method(:check_status_setting)
    Emcp.define_singleton_method(:check_status_setting) { |_key| value }
    yield
  ensure
    Emcp.define_singleton_method(:check_status_setting, original) if original
  end

  def membership_for(server)
    @context.context_memberships.find_by!(mcp_server: server).reload
  end

  def mail_sections(mail)
    text = mail.text_part ? mail.text_part.body.decoded : mail.body.decoded
    text.split("Connected:", 2)
  end
end
