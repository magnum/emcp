# frozen_string_literal: true

require_relative "slack_client"
require_relative "hook"
require_relative "inbound_message"
require_relative "request_signature"

module Emcp
  module Servers
    module Slack
      class Server < ::McpServer
        server_id "slack"
        display_name "Slack"
        description "One Slack workspace per instance: channels, messages, users, search, files, and any Web API method."
        version "0.1.0"
        oauth_token_retrieval true

        # Rotated Slack tokens expire after 12 hours.
        def self.default_service_token_refresh_in_minutes = 50

        DEFAULT_READ_SCOPES = %w[
          channels:history channels:read
          groups:history groups:read
          im:history im:read
          mpim:history mpim:read
          users:read users:read.email users.profile:read
          search:read files:read reactions:read pins:read
          team:read usergroups:read emoji:read bookmarks:read
        ].freeze

        DEFAULT_WRITE_SCOPES = %w[
          chat:write
          channels:write groups:write im:write mpim:write
          reactions:write pins:write files:write bookmarks:write
          usergroups:write users.profile:write
        ].freeze

        def instructions
          "This Slack instance is bound to one workspace and acts as the signed-in user. " \
            "Create another Slack server to connect a different workspace. " \
            "Use the typed tools for channels, messages, users, and search. " \
            "slack_api_read calls a read-only Web API method. " \
            "slack_api_call can invoke any other Slack Web API method and stays disabled until writes are enabled. " \
            "Method names use Slack dot notation, for example conversations.history. " \
            "Documentation: https://docs.slack.dev/reference/methods"
        end

        def auth_help_content
          {
            title: "Connect a Slack workspace",
            description: "Create one Slack app in this workspace, add the permissions below, then sign in with Retrieve OAuth token. " \
                         "Each Slack server stores one workspace. Create another Slack server, and another Slack app, for another workspace.",
            steps: [
              "Open https://api.slack.com/apps, choose Create New App, then Pick features. Create the app in this workspace.",
              "Open OAuth & Permissions. Under Redirect URLs, add the callback URL of this server. Slack requires HTTPS. The Auth page shows that exact URL.",
              "On the same page, under User Token Scopes, add every read scope listed below. These let eMCP read the workspace as the signed-in user. Do not add them under Bot Token Scopes.",
              "If this server may post messages or change the workspace, also add the write scopes under User Token Scopes.",
              "Open Event Subscriptions and turn them on. Under Subscribe to bot events, add app_mention. Slack adds the bot scope app_mentions:read. The bot display name is the handle people tag, for example @eMCP.",
              "Optional: in OAuth & Permissions, turn on Token Rotation. Access tokens then expire after 12 hours, and eMCP renews them.",
              "Open Basic Information and copy Client ID, Client Secret, and Signing Secret. Paste them on the Auth page. Workspace ID is optional, for example T01234567.",
              "Choose Retrieve OAuth token, sign in, and approve this workspace.",
              "Save the Signing Secret before Slack verifies the Request URL. Copy that URL from this server page into Event Subscriptions.",
              "If Slack asks, reinstall the app to the workspace. Invite the bot to each channel where a mention should count, then enable a webhook on this server page.",
            ],
            commands: [
              { label: "User Token Scopes, read", value: DEFAULT_READ_SCOPES.join(", ") },
              { label: "User Token Scopes, write", value: DEFAULT_WRITE_SCOPES.join(", ") },
              { label: "Bot Token Scopes", value: "app_mentions:read" },
              { label: "Bot event", value: "app_mention" },
            ],
            note: "Use one unpublished Slack app per workspace. An app created in one workspace cannot be installed in another until distribution is enabled, and those outside installs get a much lower history rate limit. Mentions of the bot are posted to the webhooks on this server page.",
          }
        end

        def auth_fields
          [
            {
              name: "slack_client_id",
              label: "Client ID",
              type: "text",
              required: true,
              oauth_app: true,
              help: "From the Slack app Basic Information page.",
              env: "SLACK_CLIENT_ID",
            },
            {
              name: "slack_client_secret",
              label: "Client Secret",
              type: "password",
              required: true,
              oauth_app: true,
              help: "Leave blank to keep a saved secret.",
              env: "SLACK_CLIENT_SECRET",
            },
            {
              name: "slack_signing_secret",
              label: "Signing Secret",
              type: "password",
              required: false,
              help: "From Basic Information. Slack signs app_mention requests with this secret. Leave blank to keep a saved secret.",
              env: "SLACK_SIGNING_SECRET",
            },
            {
              name: "slack_team_id",
              label: "Workspace ID",
              type: "text",
              required: false,
              help: "Optional team ID, such as T01234567. Slack uses it as a hint when you authorize.",
              env: "SLACK_TEAM_ID",
            },
            {
              name: "slack_token",
              label: "User token",
              type: "password",
              required: false,
              help: "Filled by Retrieve OAuth token, or paste a user token that starts with xoxp-. Leave blank to keep the saved token.",
              env: "SLACK_TOKEN",
            },
          ]
        end

        def auth_status_cache_ttl = 120

        def emcp_service_info
          body = slack_body("auth.test")
          {
            team: body["team"],
            team_id: body["team_id"],
            user: body["user"],
            user_id: body["user_id"],
            url: body["url"],
          }
        end

        def fetch_auth_status
          body = slack_body("auth.test")
          {
            authenticated: body["ok"] == true,
            team: body["team"],
            team_id: body["team_id"],
            user: body["user"],
            user_id: body["user_id"],
            url: body["url"],
          }
        rescue StandardError => e
          { authenticated: false, error: e.message }
        end

        def prepare_provider_oauth!(params)
          persist_oauth_app_credentials!(params)
          persist_signing_secret!(params)
          load_credentials!
          replace_client!
        end

        def apply_credentials(params)
          load_credentials!
          updates = oauth_app_credential_updates(params).merge(signing_secret_update(params))
          token = Emcp.sanitize_env_value(params["slack_token"])
          effective_id = updates["SLACK_CLIENT_ID"].presence || credential_value("SLACK_CLIENT_ID")
          effective_secret = updates["SLACK_CLIENT_SECRET"].presence || credential_value("SLACK_CLIENT_SECRET")

          if token.empty?
            raise "SLACK_CLIENT_ID is required" if effective_id.empty?
            raise "SLACK_CLIENT_SECRET is required" if effective_secret.empty?

            persist_credentials!(updates) if updates.any?
            replace_client!
            true
          else
            apply_credentials_probe!(
              updates.merge("SLACK_TOKEN" => token),
              rejection_message: "Slack token was rejected",
            )
          end
        ensure
          token = nil
        end

        def clear_credentials!
          clear_oauth_token_file!
          persist_credentials!(
            "SLACK_TOKEN" => nil,
            "SLACK_REFRESH_TOKEN" => nil,
            "SLACK_TEAM_ID" => nil,
          )
          replace_client!
        end

        def oauth_call(callback_url:, state:)
          load_credentials!
          client_id = credential_value("SLACK_CLIENT_ID")
          client_secret = credential_value("SLACK_CLIENT_SECRET")
          raise "SLACK_CLIENT_ID is required — enter it above and try Retrieve again" if client_id.empty?
          raise "SLACK_CLIENT_SECRET is required — enter it above and try Retrieve again" if client_secret.empty?

          {
            authorization_url: Client.authorization_url(
              callback_url: callback_url,
              state: state,
              scopes: oauth_scopes,
              team_id: credential_value("SLACK_TEAM_ID"),
              client_id: client_id,
            ),
          }
        end

        def oauth_exchange(callback_url:, params:, state_data: nil)
          raise "OAuth callback did not include a code" if params["code"].to_s.empty?

          @client.exchange_authorization_code(callback_url: callback_url, code: params["code"])
        end

        def configure_tools
          define_read_tools
          define_write_tools
          define_api_tools
        end

        def refresh_service_token!
          load_credentials!
          replace_client!
          @client.refresh_access_token!
        end

        def credential_env_keys
          %w[
            SLACK_CLIENT_ID
            SLACK_CLIENT_SECRET
            SLACK_SIGNING_SECRET
            SLACK_TEAM_ID
            SLACK_TOKEN
            SLACK_REFRESH_TOKEN
          ]
        end

        has_many :slack_hooks, class_name: "Emcp::Servers::Slack::Hook",
                 foreign_key: :mcp_server_id, dependent: :destroy

        def slack_events_url
          return if id.blank?

          "#{Emcp.public_url}/servers/#{id}/slack_events"
        end

        def slack_signature_valid?(body:, timestamp:, signature:)
          RequestSignature.valid?(
            secret: slack_signing_secret,
            body: body,
            timestamp: timestamp,
            signature: signature,
          )
        end

        def accept_slack_event!(payload)
          event = payload["event"]
          if payload["type"] == "event_callback" && event.is_a?(Hash) && event["type"] == "app_mention" && slack_team_allowed?(payload["team_id"])
            SlackMentionJob.perform_later(id, payload)
          end
        end

        def deliver_app_mention!(payload)
          with_instance_credentials do
            message = InboundMessage.from_event(payload)
            enrich_mention!(message)
            slack_hooks.enabled.find_each { |hook| hook.deliver_message!(message) }
          end
        end

        def oauth_access_env = "SLACK_TOKEN"
        def oauth_refresh_env = "SLACK_REFRESH_TOKEN"

        def replace_client!
          @client = Client.new(
            token: credential_value("SLACK_TOKEN"),
            refresh_token: credential_value("SLACK_REFRESH_TOKEN"),
            client_id: credential_value("SLACK_CLIENT_ID"),
            client_secret: credential_value("SLACK_CLIENT_SECRET"),
            on_token_refresh: method(:persist_refreshed_token!),
          )
        end

        private

        def oauth_scopes
          custom = Emcp.sanitize_env_value(ENV["SLACK_OAUTH_SCOPES"])
          return custom if custom.present?

          scopes = DEFAULT_READ_SCOPES.dup
          scopes.concat(DEFAULT_WRITE_SCOPES) if allow_write_methods?
          scopes.join(",")
        end

        def oauth_app_credential_updates(params)
          updates = {}
          {
            "slack_client_id" => "SLACK_CLIENT_ID",
            "slack_client_secret" => "SLACK_CLIENT_SECRET",
            "slack_team_id" => "SLACK_TEAM_ID",
          }.each do |form_key, env_key|
            next unless params.key?(form_key)

            value = Emcp.sanitize_env_value(params[form_key])
            updates[env_key] = value if value.present? || form_key == "slack_team_id"
          end
          updates
        end

        def persist_oauth_app_credentials!(params)
          updates = oauth_app_credential_updates(params)
          persist_credentials!(updates) if updates.any?
        end

        def persist_signing_secret!(params)
          updates = signing_secret_update(params)
          persist_credentials!(updates) if updates.any?
        end

        def signing_secret_update(params)
          value = Emcp.sanitize_env_value(params["slack_signing_secret"])
          value.present? ? { "SLACK_SIGNING_SECRET" => value } : {}
        end

        def slack_signing_secret
          stored = credential_hash["SLACK_SIGNING_SECRET"]
          file = read_instance_settings.to_h["SLACK_SIGNING_SECRET"]
          Emcp.sanitize_env_value(file.presence || stored)
        end

        def slack_team_allowed?(team_id)
          expected = Emcp.sanitize_env_value(credential_hash["SLACK_TEAM_ID"])
          expected = Emcp.sanitize_env_value(read_instance_settings.to_h["SLACK_TEAM_ID"]) if expected.empty?
          expected.empty? || expected == team_id.to_s
        end

        def enrich_mention!(message)
          prepare_runtime
          if message.attributes["sender_id"].present?
            user = slack_body("users.info", user: message.attributes["sender_id"])
            profile = user["user"].is_a?(Hash) ? user["user"] : {}
            name = profile["real_name"].presence || profile["name"].presence
            message.assign("sender_name" => name) if name.present?
          end
          if message.chat_id.present?
            channel = slack_body("conversations.info", channel: message.chat_id)
            info = channel["channel"].is_a?(Hash) ? channel["channel"] : {}
            message.assign("chat_title" => info["name"]) if info["name"].present?
          end
        rescue StandardError
          message
        end

        def persist_refreshed_token!(access_token:, refresh_token:, body:)
          persist_refreshed_oauth_token!(
            access_token: access_token,
            refresh_token: refresh_token,
            body: body,
          )
        end

        def slack_body(method, arguments = {})
          result = @client.call(method, arguments)
          body = result[:body]
          body.is_a?(Hash) ? body : {}
        end

        def define_read_tools
          define_tool(
            name: "slack_auth_test",
            description: "Check the connected Slack workspace and user (auth.test).",
          ) { api_response(@client.call("auth.test")) }

          define_tool(
            name: "slack_conversations_list",
            description: "List channels and conversations the signed-in user can see.",
            properties: {
              types: string_prop("Comma-separated types: public_channel, private_channel, mpim, im."),
              cursor: string_prop("Pagination cursor from the previous response."),
              limit: integer_prop("Page size, at most 1000."),
              exclude_archived: boolean_prop("Exclude archived conversations."),
            },
          ) do |types: nil, cursor: nil, limit: nil, exclude_archived: nil|
            api_response(@client.call("conversations.list", compact_hash(
              types: types.presence || "public_channel,private_channel,mpim,im",
              cursor: cursor,
              limit: limit,
              exclude_archived: exclude_archived,
            )))
          end

          define_tool(
            name: "slack_conversations_history",
            description: "Fetch recent messages from one conversation.",
            properties: {
              channel: string_prop("Conversation ID, such as C01234567."),
              cursor: string_prop("Pagination cursor."),
              limit: integer_prop("Number of messages, at most 999."),
              oldest: string_prop("Only messages after this Unix timestamp."),
              latest: string_prop("Only messages before this Unix timestamp."),
            },
            required: ["channel"],
          ) do |channel:, cursor: nil, limit: nil, oldest: nil, latest: nil|
            api_response(@client.call("conversations.history", compact_hash(
              channel: channel, cursor: cursor, limit: limit, oldest: oldest, latest: latest,
            )))
          end

          define_tool(
            name: "slack_conversations_replies",
            description: "Fetch a thread, starting from the parent message timestamp.",
            properties: {
              channel: string_prop("Conversation ID."),
              ts: string_prop("Parent message timestamp."),
              cursor: string_prop("Pagination cursor."),
              limit: integer_prop("Number of replies."),
            },
            required: %w[channel ts],
          ) do |channel:, ts:, cursor: nil, limit: nil|
            api_response(@client.call("conversations.replies", compact_hash(
              channel: channel, ts: ts, cursor: cursor, limit: limit,
            )))
          end

          define_tool(
            name: "slack_conversations_info",
            description: "Get one conversation.",
            properties: { channel: string_prop("Conversation ID.") },
            required: ["channel"],
          ) { |channel:| api_response(@client.call("conversations.info", { channel: channel })) }

          define_tool(
            name: "slack_conversations_members",
            description: "List member IDs in a conversation.",
            properties: {
              channel: string_prop("Conversation ID."),
              cursor: string_prop("Pagination cursor."),
              limit: integer_prop("Page size."),
            },
            required: ["channel"],
          ) do |channel:, cursor: nil, limit: nil|
            api_response(@client.call("conversations.members", compact_hash(channel: channel, cursor: cursor, limit: limit)))
          end

          define_tool(
            name: "slack_users_list",
            description: "List workspace users.",
            properties: {
              cursor: string_prop("Pagination cursor."),
              limit: integer_prop("Page size."),
            },
          ) do |cursor: nil, limit: nil|
            api_response(@client.call("users.list", compact_hash(cursor: cursor, limit: limit)))
          end

          define_tool(
            name: "slack_users_info",
            description: "Get one user.",
            properties: { user: string_prop("User ID.") },
            required: ["user"],
          ) { |user:| api_response(@client.call("users.info", { user: user })) }

          define_tool(
            name: "slack_users_lookup_by_email",
            description: "Find a user by email address.",
            properties: { email: string_prop("Email address.") },
            required: ["email"],
          ) { |email:| api_response(@client.call("users.lookupByEmail", { email: email })) }

          define_tool(
            name: "slack_search_messages",
            description: "Search messages the signed-in user can see.",
            properties: {
              query: string_prop("Slack search query."),
              count: integer_prop("Results per page."),
              page: integer_prop("Page number."),
              sort: string_prop("score or timestamp."),
            },
            required: ["query"],
          ) do |query:, count: nil, page: nil, sort: nil|
            api_response(@client.call("search.messages", compact_hash(query: query, count: count, page: page, sort: sort)))
          end

          define_tool(
            name: "slack_search_files",
            description: "Search files the signed-in user can see.",
            properties: {
              query: string_prop("Slack search query."),
              count: integer_prop("Results per page."),
              page: integer_prop("Page number."),
            },
            required: ["query"],
          ) do |query:, count: nil, page: nil|
            api_response(@client.call("search.files", compact_hash(query: query, count: count, page: page)))
          end
        end

        def define_write_tools
          define_tool(
            name: "slack_chat_post_message",
            description: "Post a message as the signed-in user.",
            properties: {
              channel: string_prop("Conversation ID or channel name."),
              text: string_prop("Message text."),
              thread_ts: string_prop("Parent timestamp when replying in a thread."),
              blocks: { type: "array", description: "Optional Block Kit blocks.", items: { type: "object" } },
            },
            required: %w[channel text],
            write: true,
          ) do |channel:, text:, thread_ts: nil, blocks: nil|
            api_response(@client.call("chat.postMessage", compact_hash(
              channel: channel, text: text, thread_ts: thread_ts, blocks: blocks,
            )))
          end

          define_tool(
            name: "slack_chat_update",
            description: "Update a message.",
            properties: {
              channel: string_prop("Conversation ID."),
              ts: string_prop("Message timestamp."),
              text: string_prop("New message text."),
              blocks: { type: "array", description: "Optional Block Kit blocks.", items: { type: "object" } },
            },
            required: %w[channel ts text],
            write: true,
          ) do |channel:, ts:, text:, blocks: nil|
            api_response(@client.call("chat.update", compact_hash(channel: channel, ts: ts, text: text, blocks: blocks)))
          end

          define_tool(
            name: "slack_chat_delete",
            description: "Delete a message.",
            properties: {
              channel: string_prop("Conversation ID."),
              ts: string_prop("Message timestamp."),
            },
            required: %w[channel ts],
            write: true,
          ) { |channel:, ts:| api_response(@client.call("chat.delete", { channel: channel, ts: ts })) }

          define_tool(
            name: "slack_reactions_add",
            description: "Add an emoji reaction to a message.",
            properties: {
              channel: string_prop("Conversation ID."),
              timestamp: string_prop("Message timestamp."),
              name: string_prop("Emoji name without colons, such as thumbsup."),
            },
            required: %w[channel timestamp name],
            write: true,
          ) do |channel:, timestamp:, name:|
            api_response(@client.call("reactions.add", { channel: channel, timestamp: timestamp, name: name }))
          end

          define_tool(
            name: "slack_conversations_open",
            description: "Open or resume a direct message or group DM.",
            properties: {
              users: string_prop("Comma-separated user IDs."),
              channel: string_prop("Existing conversation ID to resume."),
            },
            write: true,
          ) do |users: nil, channel: nil|
            raise "users or channel is required" if users.to_s.strip.empty? && channel.to_s.strip.empty?

            api_response(@client.call("conversations.open", compact_hash(users: users, channel: channel)))
          end

          define_tool(
            name: "slack_conversations_create",
            description: "Create a channel.",
            properties: {
              name: string_prop("Channel name."),
              is_private: boolean_prop("Create a private channel."),
            },
            required: ["name"],
            write: true,
          ) do |name:, is_private: nil|
            api_response(@client.call("conversations.create", compact_hash(name: name, is_private: is_private)))
          end

          define_tool(
            name: "slack_conversations_invite",
            description: "Invite users to a conversation.",
            properties: {
              channel: string_prop("Conversation ID."),
              users: string_prop("Comma-separated user IDs."),
            },
            required: %w[channel users],
            write: true,
          ) do |channel:, users:|
            api_response(@client.call("conversations.invite", { channel: channel, users: users }))
          end
        end

        def define_api_tools
          properties = {
            method: string_prop("Slack Web API method, for example conversations.history or admin.users.list."),
            arguments: object_prop("Method arguments as a JSON object."),
          }

          define_tool(
            name: "slack_api_read",
            description: "Call a read-only Slack Web API method. See https://docs.slack.dev/reference/methods.",
            properties: properties,
            required: ["method"],
          ) do |method:, arguments: nil|
            raise "method is not classified as read-only; use slack_api_call with writes enabled" unless Client.read_method?(method)

            api_response(@client.call(method, arguments || {}))
          end

          define_tool(
            name: "slack_api_call",
            description: "Call any Slack Web API method except OAuth token exchange. Write-gated because methods may mutate the workspace.",
            properties: properties,
            required: ["method"],
            write: true,
          ) do |method:, arguments: nil|
            api_response(@client.call(method, arguments || {}))
          end
        end
      end
    end
  end
end

Emcp.register_integration(Emcp::Servers::Slack::Server)
