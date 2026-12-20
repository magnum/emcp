# frozen_string_literal: true

require "json"
require_relative "client"

module Emcp
  module Servers
    module JethrApi
      class Server < ::McpServer
        server_id "jethr"
        display_name "Jethr"
        description "Official Jet HR public API: employees, payroll, expenses, absences, hiring, devices, and documents."
        version "0.1.0"

        OPERATIONS = JSON.parse(Rails.root.join("servers/jethrapi/catalog.json").read).freeze

        def instructions
          "Jethr tools call the official public API at https://backend.jethr.com/public-api/v1 " \
            "with the bearer token saved as JETHR_API_TOKEN. " \
            "Set JETHR_API_BASE_URL to https://api.demo.jethr.com/backend for the demo environment. " \
            "Read tools are available immediately. Create, update, and delete tools stay disabled " \
            "until write methods are enabled for this instance. " \
            "Identifiers are UUIDs returned by the list tools. " \
            "Documentation: https://api-doc.jethr.com/reference/"
        end

        def auth_help_content
          {
            title: "Connect the Jet HR API",
            description: "Create the emcp application in Jet HR company settings, copy the token when it is shown, then paste it below.",
            steps: [
              "In Jet HR open Impostazioni azienda → API and create the emcp application.",
              "Copy the token when it is shown. Jet HR does not show it again.",
              "Paste the token below. Leave the field blank on a later save to keep the current token.",
              "Leave the API base URL blank for production. Use the demo URL only when the token belongs to the demo environment.",
              "Save credentials.",
            ],
            commands: [],
            note: "Production is https://backend.jethr.com. Demo is https://api.demo.jethr.com/backend. " \
                  "The token stays encrypted on this instance.",
          }
        end

        def auth_fields
          [
            {
              name: "jethr_api_token",
              label: "API token",
              type: "password",
              required: true,
              help: "Paste only the token from the emcp application in Jet HR. Do not include Authorization: or Bearer. Leave blank to keep the saved token.",
              env: "JETHR_API_TOKEN",
            },
            {
              name: "jethr_api_base_url",
              label: "API base URL",
              type: "text",
              required: false,
              help: "Leave blank for production (https://backend.jethr.com). Demo: https://api.demo.jethr.com/backend.",
              env: "JETHR_API_BASE_URL",
            },
          ]
        end

        def auth_status_cache_ttl = 120

        def emcp_service_info
          load_credentials!
          replace_client! unless @client
          body = @client.probe
          {
            base_url: base_url,
            employees: body.is_a?(Hash) ? body["count"] : nil,
          }
        end

        def fetch_auth_status
          load_credentials!
          replace_client! unless @client
          body = @client.probe
          {
            authenticated: true,
            base_url: base_url,
            employees: body.is_a?(Hash) ? body["count"] : nil,
          }
        rescue StandardError => e
          {
            authenticated: false,
            base_url: base_url,
            error: e.message,
          }
        end

        def apply_credentials(params)
          load_credentials!
          token = params["jethr_api_token"].to_s.strip
          base = params["jethr_api_base_url"].to_s.strip
          raise "API token is required" if token.empty? && Emcp.sanitize_env_value(ENV["JETHR_API_TOKEN"]).empty?

          updates = {}
          updates["JETHR_API_TOKEN"] = token if token.present?
          updates["JETHR_API_BASE_URL"] = base.presence
          persist_credentials!(updates)
          replace_client!
          confirm_login!
        ensure
          token = nil
        end

        def clear_credentials!
          persist_credentials!(
            "JETHR_API_TOKEN" => nil,
            "JETHR_API_BASE_URL" => nil,
          )
          replace_client!
        end

        def credential_env_keys
          %w[JETHR_API_TOKEN JETHR_API_BASE_URL]
        end

        def configure_tools
          OPERATIONS.each { |operation| define_operation(operation) }
        end

        def replace_client!
          @client = Client.new
        end

        private

        def confirm_login!
          status = auth_status(force: true)
          return true if status[:authenticated]

          detail = status[:error].to_s.strip
          raise(detail.empty? ? "Jethr rejected the token" : "Jethr rejected the token: #{detail}")
        end

        def base_url
          Emcp.sanitize_env_value(ENV["JETHR_API_BASE_URL"]).presence || Client::PRODUCTION_ORIGIN
        end

        def define_operation(operation)
          properties = {}
          required = []
          operation["fields"].each do |field|
            properties[field["name"].to_sym] = property_for(field)
            required << field["name"] if field["required"]
          end
          write = !operation["method"].casecmp("get").zero?
          scope = operation["scope"].to_s
          description = "#{operation["summary"]}. #{operation["method"]} #{operation["path"]}"
          description = "#{description} Scope: #{scope}." if scope.present?

          define_tool(
            name: "jethr_#{operation["id"]}",
            description: description,
            properties: properties,
            required: required,
            write: write,
          ) do |**arguments|
            api_response(@client.call(operation, arguments))
          end
        end

        def property_for(field)
          description = field["description"].to_s
          property = case field["type"]
          when "integer" then integer_prop(description)
          when "boolean" then boolean_prop(description)
          when "array" then array_prop(description)
          when "object" then object_prop(description)
          else string_prop(description)
          end
          property[:enum] = field["enum"] if field["enum"].present?
          property
        end
      end
    end
  end
end

Emcp.register_integration(Emcp::Servers::JethrApi::Server)
