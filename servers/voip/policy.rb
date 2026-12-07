# frozen_string_literal: true

module Emcp
  module Servers
    module Voip
      # Who may be called, and how often. An empty allowlist is nobody and a
      # lone "*" entry means any destination. Numbers still have to be valid
      # E.164 and the premium block below always applies.
      # Premium and short Italian service codes are refused even if listed.
      # The same rules live in the bridge so a cached policy still holds when
      # the NAS is down. Keep the two copies aligned.
      class Policy
        ZONE = "Europe/Rome"
        DAY_INDEX = { "sun" => 0, "mon" => 1, "tue" => 2, "wed" => 3, "thu" => 4, "fri" => 5, "sat" => 6 }.freeze
        Window = Data.define(:wday, :start_min, :finish_min)

        def initialize(server)
          @server = server
        end

        def self.normalize(value)
          raw = value.to_s.strip.gsub(/[\s().-]/, "")
          return nil if raw.empty? || raw == "*"

          raw = "+#{raw.delete_prefix("00")}" if raw.start_with?("00")
          raw = "+39#{raw.delete_prefix("0")}" if raw.start_with?("0")
          return nil unless raw.match?(/\A\+[1-9]\d{7,14}\z/)

          raw
        end

        def self.premium?(e164)
          national = e164.start_with?("+39") ? e164.delete_prefix("+39") : e164.delete_prefix("+")
          national.match?(/\A(?:89|144|166|4\d{2}\z)/)
        end

        def check_outbound!(number, active_calls:)
          e164 = self.class.normalize(number)
          raise Client::Error, "Il numero deve essere in formato E.164" if e164.nil?
          raise Client::Error, "Numero a sovrapprezzo non chiamabile" if self.class.premium?(e164)
          raise Client::Error, "Destinazione fuori allowlist" unless destination_allowed?(e164)
          raise Client::Error, "C'è già una chiamata in corso" if active_calls >= @server.max_concurrent

          e164
        end

        def reserve_daily!
          key = daily_key
          Rails.cache.write(key, 0, expires_in: 36.hours, unless_exist: true)
          value = Rails.cache.increment(key, 1, expires_in: 36.hours)
          if value.nil?
            Rails.cache.write(key, 1, expires_in: 36.hours)
            value = 1
          end
          return value if value <= @server.max_calls_per_day

          release_daily!
          raise Client::Error, "Raggiunto il massimo di #{@server.max_calls_per_day} chiamate oggi"
        end

        def release_daily!
          key = daily_key
          value = Rails.cache.decrement(key, 1, expires_in: 36.hours)
          Rails.cache.write(key, 0, expires_in: 36.hours) if value.is_a?(Integer) && value.negative?
        end

        def open_at?(time)
          return true if @server.hours.blank?

          local = time.in_time_zone(ZONE)
          parsed = windows
          return false if parsed.empty?

          minute = (local.hour * 60) + local.min
          parsed.any? { |window| window.wday == local.wday && minute >= window.start_min && minute < window.finish_min }
        end

        def pin_ok?(presented)
          stored = @server.inbound_pin
          return false if stored.blank? || presented.blank?

          Emcp.secure_equals(presented.to_s.gsub(/\D/, ""), stored)
        end

        private

        def destination_allowed?(e164)
          any_destination? || destinations.include?(e164)
        end

        def any_destination?
          @server.dest_allowlist.any? { |item| item.strip == "*" }
        end

        def destinations
          @server.dest_allowlist.filter_map { |item| self.class.normalize(item) }
        end

        def daily_key
          day = Time.find_zone!(ZONE).today
          "voip/daily/#{@server.id}/#{day}"
        end

        def windows
          @server.hours.split(";").flat_map { |part| parse_window(part.strip) }
        end

        def parse_window(part)
          days, clock = part.split(/\s+/, 2)
          return [] unless clock&.match?(/\A\d{2}:\d{2}-\d{2}:\d{2}\z/)

          start_min, finish_min = clock.split("-").map { |item| hours, mins = item.split(":").map(&:to_i); (hours * 60) + mins }
          expand_days(days).map { |wday| Window.new(wday, start_min, finish_min) }
        end

        def expand_days(text)
          names = text.split(",").flat_map do |piece|
            left, right = piece.split("-", 2)
            start_day = DAY_INDEX[left]
            next [] if start_day.nil?
            next [ start_day ] if right.nil?

            finish_day = DAY_INDEX[right]
            next [] if finish_day.nil?

            if start_day <= finish_day
              (start_day..finish_day).to_a
            else
              (start_day..6).to_a + (0..finish_day).to_a
            end
          end
          names.compact
        end
      end
    end
  end
end
