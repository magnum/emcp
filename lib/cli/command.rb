# frozen_string_literal: true

module Cli
  class Command
    def initialize(command, args, out:)
      @command = command.to_s
      @args = args
      @out = out
    end

    private

    def find!(scope, token, label:)
      query = token.to_s.strip
      raise Error, "#{label} is required" if query.empty?

      if query.match?(/\A\d+\z/)
        record = scope.find_by(id: query)
        return record if record

        raise Error, "No #{label} with id #{query}"
      end

      if (id = instance_id(query, scope))
        record = scope.find_by(id: id)
        return record if record&.activity_log_code == query

        raise Error, "No #{label} #{query}"
      end

      matches = scope.where("lower(mcp_servers.name) = ?", query.downcase).to_a
      case matches.size
      when 1 then matches.first
      when 0 then raise Error, "No #{label} named #{query}"
      else
        raise Error, "#{query} matches #{matches.map(&:activity_log_code).join(", ")}. Pass an id."
      end
    end

    def instance_id(query, scope)
      codes = scope.joins(:mcp_server_type).distinct.pluck("mcp_server_types.code")
      code = codes.select { |candidate| query.start_with?("#{candidate}-") }.max_by(&:length)
      return unless code

      suffix = query.delete_prefix("#{code}-")
      suffix if suffix.match?(/\A\d+\z/)
    end

    def table(headers, rows)
      widths = headers.each_index.map do |index|
        ([ headers[index] ] + rows.map { |row| row[index].to_s }).map(&:length).max
      end
      ([ headers ] + rows).map do |row|
        row.each_with_index.map { |cell, index| cell.to_s.ljust(widths[index]) }.join("  ").rstrip
      end.join("\n")
    end

    def yes_no(value)
      value ? "yes" : "no"
    end
  end
end
