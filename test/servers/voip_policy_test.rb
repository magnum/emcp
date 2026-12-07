# frozen_string_literal: true

require "test_helper"

class VoipPolicyTest < ActiveSupport::TestCase
  setup do
    @server = mcp_server_for("voip")
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server.persist_credentials!(
      "VOIP_DEST_ALLOWLIST" => "+390000000000, +398921234567",
      "VOIP_HOURS" => "mon-fri 08:00-20:00; sat 09:00-13:00",
      "VOIP_INBOUND_PIN" => "1234",
      "VOIP_MAX_CALLS_PER_DAY" => "2",
      "VOIP_MAX_CONCURRENT" => "1",
    )
    @policy = Emcp::Servers::Voip::Policy.new(@server)
  end

  teardown do
    Rails.cache = @original_cache
    %w[VOIP_DEST_ALLOWLIST VOIP_HOURS VOIP_INBOUND_PIN VOIP_MAX_CALLS_PER_DAY VOIP_MAX_CONCURRENT].each { |key| ENV.delete(key) }
  end

  test "numbers are normalized and premium stays blocked" do
    assert_equal "+390000000000", Emcp::Servers::Voip::Policy.normalize("0039 000.000.0000")
    assert_equal "+39612345678", Emcp::Servers::Voip::Policy.normalize("06 1234 5678")
    assert_nil Emcp::Servers::Voip::Policy.normalize("*")
    assert_nil Emcp::Servers::Voip::Policy.normalize("390000000000")
    assert_equal "+390000000000", @policy.check_outbound!("+39 000 000 0000", active_calls: 0)

    error = assert_raises(Emcp::Servers::Voip::Client::Error) { @policy.check_outbound!("+398921234567", active_calls: 0) }
    assert_equal "Numero a sovrapprezzo non chiamabile", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { @policy.check_outbound!("+390000000001", active_calls: 0) }
    assert_equal "Destinazione fuori allowlist", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { @policy.check_outbound!("*", active_calls: 0) }
    assert_equal "Il numero deve essere in formato E.164", error.message
  end

  test "a star in the allowlist lets any valid number through but not premium or garbage" do
    @server.persist_credentials!("VOIP_DEST_ALLOWLIST" => " * ")
    star = Emcp::Servers::Voip::Policy.new(@server)

    assert_equal "+390000000001", star.check_outbound!("+39 000 000 0001", active_calls: 0)
    assert_equal "+14155550123", star.check_outbound!("+1 415 555 0123", active_calls: 0)

    error = assert_raises(Emcp::Servers::Voip::Client::Error) { star.check_outbound!("+398921234567", active_calls: 0) }
    assert_equal "Numero a sovrapprezzo non chiamabile", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { star.check_outbound!("*", active_calls: 0) }
    assert_equal "Il numero deve essere in formato E.164", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { star.check_outbound!("3355495324", active_calls: 0) }
    assert_equal "Il numero deve essere in formato E.164", error.message
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { star.check_outbound!("+390000000001", active_calls: 1) }
    assert_equal "C'è già una chiamata in corso", error.message
  end

  test "an empty allowlist and a live call stop the dial" do
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { @policy.check_outbound!("+390000000000", active_calls: 1) }
    assert_equal "C'è già una chiamata in corso", error.message

    @server.persist_credentials!("VOIP_DEST_ALLOWLIST" => "")
    error = assert_raises(Emcp::Servers::Voip::Client::Error) do
      Emcp::Servers::Voip::Policy.new(@server).check_outbound!("+390000000000", active_calls: 0)
    end
    assert_equal "Destinazione fuori allowlist", error.message
  end

  test "the daily slot is returned when the dial does not start" do
    assert_equal 1, @policy.reserve_daily!
    assert_equal 2, @policy.reserve_daily!
    error = assert_raises(Emcp::Servers::Voip::Client::Error) { @policy.reserve_daily! }
    assert_match(/massimo di 2/, error.message)
    @policy.release_daily!
    assert_equal 2, @policy.reserve_daily!
  end

  test "hours follow Rome including daylight saving and a pin is never the stored secret" do
    assert_equal false, @policy.open_at?(Time.utc(2026, 1, 15, 6, 30))
    assert_equal true, @policy.open_at?(Time.utc(2026, 7, 15, 6, 30))
    assert_equal true, @policy.open_at?(Time.utc(2026, 1, 17, 8, 0))
    assert_equal false, @policy.open_at?(Time.utc(2026, 1, 17, 12, 0))
    assert_equal false, @policy.open_at?(Time.utc(2026, 1, 18, 10, 0))

    @server.persist_credentials!("VOIP_HOURS" => "")
    assert_equal true, Emcp::Servers::Voip::Policy.new(@server).open_at?(Time.utc(2026, 1, 15, 6, 30))
    @server.persist_credentials!("VOIP_HOURS" => "sempre")
    assert_equal false, Emcp::Servers::Voip::Policy.new(@server).open_at?(Time.utc(2026, 1, 15, 10, 0))

    assert @policy.pin_ok?("12-34")
    assert_equal false, @policy.pin_ok?("0000")
    @server.persist_credentials!("VOIP_INBOUND_PIN" => "")
    open_policy = Emcp::Servers::Voip::Policy.new(@server)
    assert_equal false, @server.pin_required?
    assert_equal false, open_policy.pin_ok?("1234")
  end
end
