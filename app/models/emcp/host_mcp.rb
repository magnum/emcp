# frozen_string_literal: true

require "mcp"

# Account-level MCP endpoint at /mcp. Lists and manages the signed-in user's
# contexts and servers. Not an McpServer row: one URL serves every account,
# and the bearer token selects the user.
module Emcp
  class HostMcp
    include McpServer::Tools

    SERVER_REF = "Server id, instance id (hey-12), or type code when it is unique"

    def initialize(user)
      @user = user
      @configured = false
      @tools = []
      @resources = []
    end

    def code = "emcp"
    def version = Emcp.release_tag.presence || Emcp::VERSION
    def display_name = Settings.app.name
    def allow_write? = true
    def allow_write_methods? = true
    def activity_log_code = @user ? "emcp-#{@user.id}" : "emcp"
    def user = @user

    def issuer_url
      "#{Emcp.public_url}/mcp"
    end

    def mcp_url
      issuer_url
    end

    def oauth_protected_resource_metadata_url
      "#{Emcp.public_url}/.well-known/oauth-protected-resource/mcp"
    end

    def token_refresh_in_minutes = nil

    def mcp_oauth_clients
      McpOauthClient.where(mcp_server_id: nil)
    end

    def mcp_oauth_access_tokens
      McpOauthAccessToken.where(mcp_server_id: nil)
    end

    def mcp_oauth_refresh_tokens
      McpOauthRefreshToken.where(mcp_server_id: nil)
    end

    def mcp_oauth_auth_codes
      McpOauthAuthCode.where(mcp_server_id: nil)
    end

    def mcp_oauth_login_states
      McpOauthLoginState.where(mcp_server_id: nil)
    end

    def instructions
      "This is the eMCP account MCP. It manages your contexts and servers; it does not " \
        "call HEY, Home Assistant, or the other integrations. " \
        "Workflow: emcp_list_server_types → emcp_create_server → emcp_configure_server → " \
        "emcp_service_info. Contexts: emcp_list_contexts, emcp_create_context, " \
        "emcp_update_context, emcp_add_context_server. " \
        "Identify a server by id, instance id (hey-12), or type code when it is unique. " \
        "Credential values are accepted and never returned. Browser logins, QR pairing, " \
        "and provider OAuth still finish on the server auth page."
    end

    def configure_tools
      define_tool(
        name: "emcp_list_server_types",
        description: "List server types that can be added (code, name, description). Context is created with emcp_create_context.",
      ) { api_response { list_server_types } }

      define_tool(
        name: "emcp_list_servers",
        description: "List this account's servers: id, instance, type, service_state, authenticated, mcp_url.",
      ) { api_response { list_servers } }

      define_tool(
        name: "emcp_get_server",
        description: "Details for one server or context, including auth field names and the stored service_info JSON. Secret values are omitted.",
        properties: { server: string_prop(SERVER_REF) },
        required: %w[server],
      ) { |server:| api_response { server_details(server) } }

      define_tool(
        name: "emcp_list_contexts",
        description: "List this account's contexts and the servers attached to each.",
      ) { api_response { list_contexts } }

      define_tool(
        name: "emcp_get_context",
        description: "Details for one context, including memberships.",
        properties: { context: string_prop("Context id, instance id (context-3), or name") },
        required: %w[context],
      ) { |context:| api_response { context_details(context) } }

      define_tool(
        name: "emcp_create_context",
        description: "Create a context. Attach servers afterwards with emcp_add_context_server.",
        properties: {
          name: string_prop("Context name"),
          description: string_prop("Optional description"),
          tags: string_prop("Optional comma-separated tags"),
        },
        required: %w[name],
        write: true,
      ) { |name:, description: nil, tags: nil| api_response { create_context(name:, description:, tags:) } }

      define_tool(
        name: "emcp_update_context",
        description: "Update a context name, description, tags, or active flag.",
        properties: {
          context: string_prop("Context id, instance id (context-3), or name"),
          name: string_prop("New name"),
          description: string_prop("New description"),
          tags: string_prop("Comma-separated tags. Replaces the current tags."),
          active: boolean_prop("When false, proxied tool calls are refused"),
        },
        required: %w[context],
        write: true,
      ) { |context:, name: nil, description: nil, tags: nil, active: nil| api_response { update_context(context, name:, description:, tags:, active:) } }

      define_tool(
        name: "emcp_add_context_server",
        description: "Attach a server to a context.",
        properties: {
          context: string_prop("Context id, instance id (context-3), or name"),
          server: string_prop(SERVER_REF),
        },
        required: %w[context server],
        write: true,
      ) { |context:, server:| api_response { add_context_server(context, server) } }

      define_tool(
        name: "emcp_update_context_server",
        description: "Pause or resume a server inside a context. Paused servers stay listed.",
        properties: {
          context: string_prop("Context id, instance id (context-3), or name"),
          server: string_prop(SERVER_REF),
          active: boolean_prop("false pauses the membership"),
        },
        required: %w[context server active],
        write: true,
      ) { |context:, server:, active:| api_response { update_context_server(context, server, active:) } }

      define_tool(
        name: "emcp_remove_context_server",
        description: "Remove a server from a context. The server itself is kept.",
        properties: {
          context: string_prop("Context id, instance id (context-3), or name"),
          server: string_prop(SERVER_REF),
        },
        required: %w[context server],
        write: true,
      ) { |context:, server:| api_response { remove_context_server(context, server) } }

      define_tool(
        name: "emcp_create_server",
        description: "Add a server instance of the given type. Configure credentials with emcp_configure_server.",
        properties: {
          type: string_prop("Server type code, for example hey, generic, or teslamate"),
          name: string_prop("Optional display name. Defaults to the type name."),
          description: string_prop("Optional description"),
          tags: string_prop("Optional comma-separated tags"),
        },
        required: %w[type],
        write: true,
      ) { |type:, name: nil, description: nil, tags: nil| api_response { create_server(type:, name:, description:, tags:) } }

      define_tool(
        name: "emcp_update_server",
        description: "Update a server name, description, or tags.",
        properties: {
          server: string_prop(SERVER_REF),
          name: string_prop("New name"),
          description: string_prop("New description"),
          tags: string_prop("Comma-separated tags. Replaces the current tags."),
        },
        required: %w[server],
        write: true,
      ) { |server:, name: nil, description: nil, tags: nil| api_response { update_server(server, name:, description:, tags:) } }

      define_tool(
        name: "emcp_configure_server",
        description: "Save server credentials using the same field names as the auth form. Blank secrets keep the stored value. Returns auth field status and the auth page URL. Does not echo secrets.",
        properties: {
          server: string_prop(SERVER_REF),
          credentials: object_prop("Auth form fields, for example {\"generic_url\":\"https://example.test/mcp\",\"generic_token\":\"...\"}"),
        },
        required: %w[server credentials],
        write: true,
      ) { |server:, credentials:| api_response { configure_server(server, credentials) } }
    end

    private

    def define_service_info_tool
      return if tools.any? { |tool| tool.name == "emcp_service_info" }

      define_tool(
        name: "emcp_service_info",
        description: "Live service_info JSON for one server or context. Same payload as the Service info panel: service_state, authenticated, auth_info, server, emcp, detail.",
        properties: { server: string_prop(SERVER_REF) },
        required: %w[server],
      ) { |server:| api_response { find_owned!(server).persist_service_probe! } }
    end

    def record_auth_failure!(_message) = nil

    def list_server_types
      McpServerType.discover!
      McpServerType.where.not(code: "context").order(:name).map do |type|
        {
          code: type.code,
          name: type.name,
          description: type.description,
        }
      end
    end

    def list_servers
      owned_servers.proxyable.includes(:mcp_server_type).order(:name).map { |server| server_snapshot(server) }
    end

    def list_contexts
      owned_servers.contexts.includes(:mcp_server_type, context_memberships: { mcp_server: :mcp_server_type }).order(:name).map do |context|
        context_snapshot(context)
      end
    end

    def server_details(ref)
      server = find_owned!(ref)
      server_snapshot(server).merge(
        description: server.description,
        tags: server.tag_list,
        active: server.active?,
        auth_url: auth_page_url(server),
        auth_fields: auth_field_summaries(server),
        service_info: server.service_info,
        tool_count: safe_tool_count(server),
      )
    end

    def safe_tool_count(server)
      server.tool_catalog.size
    rescue StandardError, LoadError
      cached = server.service_info.is_a?(Hash) ? server.service_info.dig("detail", "tools") : nil
      cached.is_a?(Integer) ? cached : 0
    end

    def context_details(ref)
      context_snapshot(find_context!(ref))
    end

    def create_context(name:, description:, tags:)
      McpServerType.discover!
      context = @user.mcp_servers.new(
        mcp_server_type: McpServerType.fetch!("context"),
        name: name,
        description: description.to_s,
      )
      context.tag_list = tags if tags
      context.save!
      context_snapshot(sti_record(context))
    end

    def update_context(ref, name:, description:, tags:, active:)
      context = find_context!(ref)
      context.name = name if name
      context.description = description if description
      context.active = active unless active.nil?
      context.tag_list = tags if tags
      context.save!
      context_snapshot(sti_record(context))
    end

    def add_context_server(context_ref, server_ref)
      context = find_context!(context_ref)
      server = find_server!(server_ref)
      membership = context.context_memberships.create!(mcp_server: server)
      membership.proxied_snapshot
    end

    def update_context_server(context_ref, server_ref, active:)
      membership = find_membership!(context_ref, server_ref)
      membership.update!(active: active)
      membership.proxied_snapshot
    end

    def remove_context_server(context_ref, server_ref)
      membership = find_membership!(context_ref, server_ref)
      snapshot = membership.proxied_snapshot
      membership.destroy!
      snapshot.merge(removed: true)
    end

    def create_server(type:, name:, description:, tags:)
      McpServerType.discover!
      code = type.to_s.strip
      raise ArgumentError, "type is required" if code.empty?
      raise ArgumentError, "use emcp_create_context to add a context" if code == "context"

      server_type = McpServerType.fetch!(code)
      server = @user.mcp_servers.new(
        mcp_server_type: server_type,
        name: name.presence || server_type.name,
        description: description.to_s,
      )
      server.tag_list = tags if tags
      server.save!
      server_details(server.id.to_s)
    end

    def sti_record(record)
      McpServer.find(record.id)
    end

    def update_server(ref, name:, description:, tags:)
      server = find_server!(ref)
      server.name = name if name
      server.description = description if description
      server.tag_list = tags if tags
      server.save!
      server_details(server.id.to_s)
    end

    def configure_server(ref, credentials)
      server = find_owned!(ref)
      raise ArgumentError, "contexts have no provider credentials" if server.context?

      params = stringify_credentials(credentials)
      allowed = server.auth_fields.map { |field| field[:name].to_s }
      unknown = params.keys - allowed
      raise ArgumentError, "unknown credential fields: #{unknown.join(", ")}" if unknown.any?

      server.with_instance_credentials do
        server.prepare_provider_oauth!(params) if server.oauth_app_auth_fields.any?
        server.apply_credentials(params)
      end
      server = sti_record(server)
      status = server.auth_status(force: true).to_h.symbolize_keys
      {
        server: server_snapshot(server),
        authenticated: status[:authenticated] == true,
        auth_fields: auth_field_summaries(server),
        auth_url: auth_page_url(server),
        next_step: configure_next_step(server, status),
      }
    end

    def configure_next_step(server, status)
      return "Credentials saved." if status[:authenticated] == true

      "Credentials saved, but the service is not authenticated yet. Finish login, pairing, or provider OAuth at #{auth_page_url(server)}."
    end

    def server_snapshot(server)
      info = server.service_info.is_a?(Hash) ? server.service_info : {}
      auth = info["auth_info"].is_a?(Hash) ? info["auth_info"] : {}
      detail = info["detail"].is_a?(Hash) ? info["detail"] : {}
      {
        id: server.id,
        code: server.code,
        instance: server.activity_log_code,
        name: server.name,
        type: server.mcp_server_type&.name,
        service_state: server.service_state,
        authenticated: info["authenticated"] == true,
        mcp_url: server.mcp_url,
        error: detail["error"].presence || auth["error"].presence,
      }.compact
    end

    def context_snapshot(context)
      server_snapshot(context).merge(
        description: context.description,
        tags: context.tag_list,
        active: context.active?,
        servers: context.context_memberships.includes(mcp_server: :mcp_server_type).order(:id).map(&:proxied_snapshot),
      )
    end

    def auth_field_summaries(server)
      server.auth_fields.map do |field|
        summary = {
          name: field[:name],
          label: field[:label],
          type: field[:type],
          required: field[:required] == true,
          oauth_app: field[:oauth_app] == true,
          configured: server.auth_field_value(field).present?,
        }
        summary[:value] = server.auth_field_value(field) unless secret_field?(field)
        summary.compact
      end
    end

    def secret_field?(field)
      field[:type].to_s == "password" || field[:name].to_s.match?(/token|secret|password|credential/i)
    end

    def auth_page_url(server)
      "#{Emcp.public_url}/servers/#{server.id}/auth"
    end

    def owned_servers
      raise "authentication required" if @user.blank?

      @user.mcp_servers
    end

    def find_owned!(ref)
      sti_record(find_in!(owned_servers.includes(:mcp_server_type), ref, label: "server"))
    end

    def find_server!(ref)
      sti_record(find_in!(owned_servers.proxyable.includes(:mcp_server_type), ref, label: "server"))
    end

    def find_context!(ref)
      sti_record(find_in!(owned_servers.contexts.includes(:mcp_server_type), ref, label: "context"))
    end

    def find_membership!(context_ref, server_ref)
      context = find_context!(context_ref)
      server = find_server!(server_ref)
      context.context_memberships.find_by!(mcp_server: server)
    end

    def find_in!(scope, ref, label:)
      key = ref.to_s.strip
      raise KeyError, "#{label} is required" if key.empty?

      records = scope.to_a
      matches = records.select { |server| server_ref?(server, key) }
      if matches.size > 1
        ids = matches.map(&:activity_log_code).join(", ")
        raise KeyError, "ambiguous #{label} #{key.inspect}; use id or instance (#{ids})"
      end
      matches.first || raise(KeyError, "unknown #{label}: #{key}")
    end

    def server_ref?(server, key)
      server.id.to_s == key ||
        server.activity_log_code == key ||
        server.code.to_s == key ||
        server.name.to_s.casecmp?(key)
    end

    def stringify_credentials(credentials)
      hash =
        case credentials
        when nil then {}
        when Hash then credentials
        when String then JSON.parse(credentials)
        else
          credentials.respond_to?(:to_h) ? credentials.to_h : {}
        end
      raise ArgumentError, "credentials must be an object" unless hash.is_a?(Hash)

      hash.transform_keys(&:to_s)
    rescue JSON::ParserError
      raise ArgumentError, "credentials must be a JSON object"
    end
  end
end
