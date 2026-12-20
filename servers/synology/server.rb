# frozen_string_literal: true

require_relative "client"

module Emcp
  module Servers
    module Synology
      class Server < ::McpServer
        server_id "synology"
        display_name "Synology"
        description "DSM system, File Station, Download Station, users, and other Synology Web API services."
        version "0.1.0"

        WRITE_METHODS = %w[
          create set delete start stop pause resume rename upload clean build join
          apply update remove add enable disable restart reboot shutdown install
          uninstall copy move kill attach detach map unmap
        ].freeze

        def instructions
          "Synology tools talk to one NAS over the DSM Web API. " \
            "The session is opened from the URL, username, and password saved on this instance. " \
            "A 2FA account needs synology_otp_code only for the first login; DSM then issues a device token that is stored for later sessions. " \
            "File Station paths start with /, for example /documents/report.pdf. " \
            "Read tools are available immediately. Create, delete, move, download tasks, and user changes stay disabled until allow write is on. " \
            "synology_call reaches any other SYNO.* API on this NAS, including Container Manager (SYNO.Docker.Container) and SAN Manager (SYNO.Core.ISCSI.LUN). " \
            "Mutating method names require allow write."
        end

        def auth_help_content
          {
            title: "Connect a Synology NAS",
            description: "EmCP signs in with SYNO.API.Auth and keeps the DSM session for this instance. " \
                         "One instance is one NAS.",
            steps: [
              "Use the address you open in a browser. HTTPS is usually https://nas.local:5001 and HTTP is http://nas.local:5000.",
              "Enter a DSM account and password. The account's permissions are the permissions of every tool.",
              "If the account uses 2-step verification, enter the current 6-digit code once. EmCP stores the device token DSM returns and will not ask again.",
              "Leave Verify TLS off when the NAS uses its own certificate. Turn it on for a certificate you trust.",
              "Leave Allow write off until you want File Station changes, download tasks, or user changes.",
            ],
            commands: [
              {
                label: "DSM login",
                value: 'curl -k -X POST "https://nas.local:5001/webapi/auth.cgi" ' \
                       '-d "api=SYNO.API.Auth&version=7&method=login&account=USER&passwd=PASSWORD&session=webui&format=sid"',
              },
            ],
            note: "The password and device token stay encrypted on this instance. A redirect during login is refused; paste the final NAS URL.",
          }
        end

        def auth_fields
          [
            {
              name: "synology_url",
              label: "NAS URL",
              type: "text",
              required: true,
              help: "Example: https://192.168.1.10:5001. A host:5000 without a scheme uses HTTP. Anything else uses HTTPS.",
              env: "SYNOLOGY_URL",
            },
            {
              name: "synology_username",
              label: "Username",
              type: "text",
              required: true,
              help: "DSM account. Leave blank to keep the saved username.",
              env: "SYNOLOGY_USERNAME",
            },
            {
              name: "synology_password",
              label: "Password",
              type: "password",
              required: true,
              help: "DSM password. Leave blank to keep the saved password.",
              env: "SYNOLOGY_PASSWORD",
            },
            {
              name: "synology_otp_code",
              label: "2FA code",
              type: "password",
              required: false,
              help: "One-time authenticator code. Used only when no device token is stored. Leave blank to keep a saved code.",
              env: "SYNOLOGY_OTP_CODE",
            },
            {
              name: "synology_device_id",
              label: "Device token",
              type: "password",
              required: false,
              help: "Stored automatically after the first 2FA login. Paste an existing DSM device token to skip the code. Leave blank to keep it.",
              env: "SYNOLOGY_DEVICE_ID",
            },
            {
              name: "synology_verify_ssl",
              label: "Verify TLS certificate",
              type: "checkbox",
              help: "Off trusts the NAS certificate. On requires a certificate this host already trusts.",
              value: -> { verify_ssl? ? "true" : "false" },
              env: "SYNOLOGY_VERIFY_SSL",
            },
            {
              name: "synology_allow_write",
              label: "Allow write",
              type: "checkbox",
              help: "File Station changes, download tasks, user changes, and other mutating DSM methods.",
              value: -> { allow_write? ? "true" : "false" },
            },
          ]
        end

        def auth_status_cache_ttl = 120

        def emcp_service_info
          load_credentials!
          replace_client! unless @client
          info = @client.system_info
          remember_device_id!
          {
            url: @client.base_url,
            model: info["model"],
            version: info["firmware_ver"] || info["version_string"] || info["version"],
            device_token: @client.device_id.present?,
          }
        end

        def fetch_auth_status
          load_credentials!
          replace_client! unless @client
          missing = []
          missing << "URL" if Emcp.sanitize_env_value(ENV["SYNOLOGY_URL"]).empty?
          missing << "username" if Emcp.sanitize_env_value(ENV["SYNOLOGY_USERNAME"]).empty?
          missing << "password" if Emcp.sanitize_env_value(ENV["SYNOLOGY_PASSWORD"]).empty?
          if missing.any?
            return { authenticated: false, error: "Synology #{missing.join(", ")} is required" }
          end

          info = @client.system_info
          remember_device_id!
          {
            authenticated: true,
            url: @client.base_url,
            model: info["model"],
            version: info["firmware_ver"] || info["version_string"] || info["version"],
            device_token: @client.device_id.present?,
          }
        rescue StandardError => e
          { authenticated: false, error: e.message }
        end

        def apply_credentials(params)
          load_credentials!
          updates = {}
          url = Emcp.sanitize_env_value(params["synology_url"])
          username = Emcp.sanitize_env_value(params["synology_username"])
          password = Emcp.sanitize_env_value(params["synology_password"])
          otp = Emcp.sanitize_env_value(params["synology_otp_code"])
          device = Emcp.sanitize_env_value(params["synology_device_id"])
          updates["SYNOLOGY_URL"] = url if url.present?
          updates["SYNOLOGY_USERNAME"] = username if username.present?
          updates["SYNOLOGY_PASSWORD"] = password if password.present?
          updates["SYNOLOGY_OTP_CODE"] = otp if otp.present?
          updates["SYNOLOGY_DEVICE_ID"] = device if device.present?
          if params.key?("synology_verify_ssl")
            updates["SYNOLOGY_VERIFY_SSL"] = ActiveModel::Type::Boolean.new.cast(params["synology_verify_ssl"]) ? "true" : "false"
          end

          effective_url = updates["SYNOLOGY_URL"].presence || Emcp.sanitize_env_value(ENV["SYNOLOGY_URL"])
          effective_user = updates["SYNOLOGY_USERNAME"].presence || Emcp.sanitize_env_value(ENV["SYNOLOGY_USERNAME"])
          effective_password = updates["SYNOLOGY_PASSWORD"].presence || Emcp.sanitize_env_value(ENV["SYNOLOGY_PASSWORD"])
          raise "Synology URL is required" if effective_url.empty?
          raise "Synology username is required" if effective_user.empty?
          raise "Synology password is required" if effective_password.empty?

          apply_credentials_probe!(updates, rejection_message: "Synology NAS rejected the login")
          if params.key?("synology_allow_write")
            update!(allow_write: ActiveModel::Type::Boolean.new.cast(params["synology_allow_write"]))
          end
          true
        ensure
          password = nil
        end

        def clear_credentials!
          load_credentials!
          replace_client! unless @client
          @client.logout!
        ensure
          persist_credentials!(
            "SYNOLOGY_URL" => nil,
            "SYNOLOGY_USERNAME" => nil,
            "SYNOLOGY_PASSWORD" => nil,
            "SYNOLOGY_OTP_CODE" => nil,
            "SYNOLOGY_DEVICE_ID" => nil,
            "SYNOLOGY_VERIFY_SSL" => nil,
          )
          replace_client!
        end

        def configure_tools
          define_system_tools
          define_file_tools
          define_download_tools
          define_user_tools
          define_api_tool
        end

        def replace_client!
          @client = Client.new
        end

        def credential_env_keys
          %w[SYNOLOGY_URL SYNOLOGY_USERNAME SYNOLOGY_PASSWORD SYNOLOGY_OTP_CODE SYNOLOGY_DEVICE_ID SYNOLOGY_VERIFY_SSL]
        end

        private

        def verify_ssl?
          ActiveModel::Type::Boolean.new.cast(ENV["SYNOLOGY_VERIFY_SSL"])
        end

        def remember_device_id!
          did = @client.issued_device_id.to_s
          return if did.empty?
          return if did == Emcp.sanitize_env_value(ENV["SYNOLOGY_DEVICE_ID"])

          persist_credentials!("SYNOLOGY_DEVICE_ID" => did, "SYNOLOGY_OTP_CODE" => nil)
        end

        def define_system_tools
          define_tool(
            name: "synology_system_info",
            description: "DSM model, serial, firmware version, uptime, and temperature. SYNO.Core.System info, or SYNO.DSM.Info on older DSM.",
          ) { api_response(@client.system_info) }

          define_tool(
            name: "synology_utilization",
            description: "Current CPU, memory, and disk utilization. SYNO.Core.System.Utilization.",
          ) { api_response(@client.utilization) }

          define_tool(
            name: "synology_disks",
            description: "Physical disks, model, temperature, and health. Falls back to the DSM 6 storage overview when the Core API is absent.",
          ) { api_response(@client.disks) }

          define_tool(
            name: "synology_disk_smart",
            description: "SMART attributes for one disk. disk_id is a DSM id such as sata1, or a device path such as /dev/sda.",
            properties: { disk_id: string_prop("Disk id or /dev path") },
            required: [ "disk_id" ],
          ) { |disk_id:| api_response(@client.disk_smart(disk_id)) }

          define_tool(
            name: "synology_volumes",
            description: "Volumes with status, size, and filesystem.",
          ) { api_response(@client.volumes) }

          define_tool(
            name: "synology_storage_pools",
            description: "Storage pools with RAID level and member disks.",
          ) { api_response(@client.storage_pools) }

          define_tool(
            name: "synology_network",
            description: "Network interfaces. SYNO.Core.Network.",
          ) { api_response(@client.network_info) }

          define_tool(
            name: "synology_packages",
            description: "Installed packages and whether they are running. SYNO.Core.Package.",
          ) { api_response(@client.packages) }

          define_tool(
            name: "synology_ups",
            description: "UPS status when a UPS is connected. SYNO.Core.ExternalDevice.UPS.",
          ) { api_response(@client.ups_info) }

          define_tool(
            name: "synology_system_log",
            description: "Recent system log entries. SYNO.Core.SyslogClient.Log.",
            properties: {
              offset: integer_prop("Starting offset. Default 0."),
              limit: integer_prop("Maximum entries. Default 50."),
            },
          ) { |offset: 0, limit: 50| api_response(@client.system_log(offset: offset, limit: limit)) }

          define_tool(
            name: "synology_health_summary",
            description: "System, utilization, disks, volumes, storage pools, and network in one reply. A section that fails is returned as an error and the others are still included.",
          ) { api_response(@client.health_summary) }

          define_tool(
            name: "synology_containers",
            description: "Container Manager containers. SYNO.Docker.Container list. Requires the Container Manager package.",
            properties: {
              offset: integer_prop("Starting offset. Default 0."),
              limit: integer_prop("Maximum containers. Default is every container."),
            },
          ) { |offset: 0, limit: nil| api_response(@client.list_containers(offset: offset, limit: limit)) }

          define_tool(
            name: "synology_luns",
            description: "SAN Manager iSCSI LUNs, including status and whether each LUN is mapped. SYNO.Core.ISCSI.LUN list.",
          ) { api_response(@client.list_luns) }
        end

        def define_file_tools
          define_tool(
            name: "synology_list_shares",
            description: "Shared folders visible to this account, with path and timestamps. SYNO.FileStation.List list_share.",
          ) { api_response(@client.list_shares) }

          define_tool(
            name: "synology_list_directory",
            description: "Files and folders in one directory. The path starts with /, for example /documents.",
            properties: { path: string_prop("Directory path starting with /") },
            required: [ "path" ],
          ) { |path:| api_response(@client.list_directory(path)) }

          define_tool(
            name: "synology_file_info",
            description: "Name, type, size, owner, and timestamps for one file or directory.",
            properties: { path: string_prop("File or directory path starting with /") },
            required: [ "path" ],
          ) { |path:| api_response(@client.file_info(path)) }

          define_tool(
            name: "synology_search_files",
            description: "Recursive File Station search. pattern is a case-insensitive substring of the name. Wildcards are not special. DSM sometimes discards a search task; the call retries.",
            properties: {
              path: string_prop("Directory to search, starting with /"),
              pattern: string_prop("Text to find in the name, for example invoice or .pdf"),
            },
            required: %w[path pattern],
          ) { |path:, pattern:| api_response(@client.search_files(path, pattern)) }

          define_tool(
            name: "synology_read_file",
            description: "Read a file. encoding text requires UTF-8. encoding base64 returns the bytes. Default max_bytes is 262144 and the ceiling is 1048576.",
            properties: {
              path: string_prop("File path starting with /"),
              encoding: string_prop("text or base64. Default text."),
              max_bytes: integer_prop("Maximum bytes to read."),
            },
            required: [ "path" ],
          ) do |path:, encoding: "text", max_bytes: nil|
            api_response(@client.read_file(path, encoding: encoding, max_bytes: max_bytes || Files::DEFAULT_MAX_BYTES))
          end

          define_tool(
            name: "synology_create_folder",
            description: "Create a directory in an existing parent. force_parent creates missing parents.",
            properties: {
              folder_path: string_prop("Parent directory, starting with /"),
              name: string_prop("New directory name, without slashes"),
              force_parent: boolean_prop("Create missing parent directories."),
            },
            required: %w[folder_path name],
            write: true,
          ) do |folder_path:, name:, force_parent: false|
            api_response(@client.create_folder(folder_path, name, force_parent: flag?(force_parent)))
          end

          define_tool(
            name: "synology_write_file",
            description: "Upload a file into File Station. encoding text is UTF-8. encoding base64 is raw bytes. The file must be 1 MiB or smaller.",
            properties: {
              path: string_prop("Full destination path, starting with /"),
              content: string_prop("File contents, as text or base64"),
              encoding: string_prop("text or base64. Default text."),
              overwrite: boolean_prop("Replace an existing file."),
            },
            required: %w[path content],
            write: true,
          ) do |path:, content:, encoding: "text", overwrite: false|
            api_response(@client.write_file(path, content, encoding: encoding, overwrite: flag?(overwrite)))
          end

          define_tool(
            name: "synology_rename",
            description: "Rename a file or directory. new_name is the name only, not a path.",
            properties: {
              path: string_prop("Existing path, starting with /"),
              new_name: string_prop("New name, without slashes"),
            },
            required: %w[path new_name],
            write: true,
          ) { |path:, new_name:| api_response(@client.rename_file(path, new_name)) }

          define_tool(
            name: "synology_copy",
            description: "Copy one file into an existing directory on the NAS.",
            properties: {
              source_path: string_prop("File to copy, starting with /"),
              destination_folder: string_prop("Existing directory, starting with /"),
              overwrite: boolean_prop("Replace a file with the same name."),
            },
            required: %w[source_path destination_folder],
            write: true,
          ) do |source_path:, destination_folder:, overwrite: false|
            api_response(@client.copy_file(source_path, destination_folder, overwrite: flag?(overwrite)))
          end

          define_tool(
            name: "synology_move",
            description: "Move a file or directory into an existing folder. A destination in the same folder with a new final name renames it.",
            properties: {
              source_path: string_prop("Path to move, starting with /"),
              destination: string_prop("Existing folder, or a new path in the same folder"),
              overwrite: boolean_prop("Replace a file with the same name."),
            },
            required: %w[source_path destination],
            write: true,
          ) do |source_path:, destination:, overwrite: false|
            api_response(@client.move_file(source_path, destination, overwrite: flag?(overwrite)))
          end

          define_tool(
            name: "synology_delete",
            description: "Delete a file or directory. Share roots and system paths such as /volume1 and /homes are refused.",
            properties: { path: string_prop("Path to delete, starting with /") },
            required: [ "path" ],
            write: true,
          ) { |path:| api_response(@client.delete_path(path)) }
        end

        def define_download_tools
          define_tool(
            name: "synology_download_info",
            description: "Download Station version. SYNO.DownloadStation.Info.",
          ) { api_response(@client.download_info) }

          define_tool(
            name: "synology_download_tasks",
            description: "Download tasks with status, destination, and transfer speeds. SYNO.DownloadStation2.Task.",
            properties: {
              offset: integer_prop("Starting offset. Default 0."),
              limit: integer_prop("Maximum tasks. Default 100."),
            },
          ) { |offset: 0, limit: nil| api_response(@client.download_tasks(offset: offset, limit: limit)) }

          define_tool(
            name: "synology_download_statistics",
            description: "Current download and upload speed.",
          ) { api_response(@client.download_statistics) }

          define_tool(
            name: "synology_download_create",
            description: "Add an http, https, ftp, or magnet download. destination is an existing shared folder, default downloads. The NAS fetches the URI.",
            properties: {
              uri: string_prop("http, https, ftp, or magnet URI"),
              destination: string_prop("Existing shared folder. Default is the Download Station folder, or downloads."),
              username: string_prop("Username for a protected URL."),
              password: string_prop("Password for a protected URL."),
            },
            required: [ "uri" ],
            write: true,
          ) do |uri:, destination: nil, username: nil, password: nil|
            api_response(@client.create_download(uri, destination: destination, username: username, password: password))
          end

          define_tool(
            name: "synology_download_pause",
            description: "Pause download tasks by id.",
            properties: { task_ids: array_prop("Task ids from synology_download_tasks") },
            required: [ "task_ids" ],
            write: true,
          ) { |task_ids:| api_response(@client.pause_downloads(task_ids)) }

          define_tool(
            name: "synology_download_resume",
            description: "Resume paused download tasks by id.",
            properties: { task_ids: array_prop("Task ids from synology_download_tasks") },
            required: [ "task_ids" ],
            write: true,
          ) { |task_ids:| api_response(@client.resume_downloads(task_ids)) }

          define_tool(
            name: "synology_download_delete",
            description: "Delete download tasks by id.",
            properties: {
              task_ids: array_prop("Task ids from synology_download_tasks"),
              force_complete: boolean_prop("Also delete tasks Download Station still marks as finished."),
            },
            required: [ "task_ids" ],
            write: true,
          ) do |task_ids:, force_complete: false|
            api_response(@client.delete_downloads(task_ids, force_complete: flag?(force_complete)))
          end
        end

        def define_user_tools
          define_tool(
            name: "synology_list_users",
            description: "Local DSM users. SYNO.Core.User list.",
            properties: {
              offset: integer_prop("Starting offset. Default 0."),
              limit: integer_prop("Maximum users. Default is every user."),
            },
          ) { |offset: 0, limit: nil| api_response(@client.list_users(offset: offset, limit: limit)) }

          define_tool(
            name: "synology_get_user",
            description: "One local DSM user. SYNO.Core.User get.",
            properties: { name: string_prop("Username") },
            required: [ "name" ],
          ) { |name:| api_response(@client.get_user(name)) }

          define_tool(
            name: "synology_list_groups",
            description: "Local DSM groups. SYNO.Core.Group list.",
          ) { api_response(@client.list_groups) }

          define_tool(
            name: "synology_list_group_members",
            description: "DSM user accounts in a group. Service accounts that are not DSM users are omitted. SYNO.Core.Group.Member.",
            properties: { group: string_prop("Group name") },
            required: [ "group" ],
          ) { |group:| api_response(@client.list_group_members(group)) }

          define_tool(
            name: "synology_user_permissions",
            description: "Shared-folder permissions for one local user.",
            properties: { name: string_prop("Username") },
            required: [ "name" ],
          ) { |name:| api_response(@client.user_permissions(name)) }

          define_tool(
            name: "synology_create_user",
            description: "Create a local DSM user.",
            properties: {
              name: string_prop("Username"),
              password: string_prop("Initial password"),
              description: string_prop("Description"),
              email: string_prop("Email address"),
              cannot_change_password: boolean_prop("The user cannot change this password."),
              password_never_expires: boolean_prop("Password does not expire. Default true."),
            },
            required: %w[name password],
            write: true,
          ) do |name:, password:, description: nil, email: nil, cannot_change_password: false, password_never_expires: true|
            api_response(@client.create_user(
              name,
              password,
              description: description,
              email: email,
              cannot_change_password: flag?(cannot_change_password),
              password_never_expires: flag?(password_never_expires),
            ))
          end

          define_tool(
            name: "synology_set_user",
            description: "Change a local user's name, password, description, email, or expired status. expired is normal or now (disabled).",
            properties: {
              name: string_prop("Current username"),
              new_name: string_prop("New username"),
              password: string_prop("New password"),
              description: string_prop("New description"),
              email: string_prop("New email"),
              expired: string_prop("normal or now"),
            },
            required: [ "name" ],
            write: true,
          ) do |name:, new_name: nil, password: nil, description: nil, email: nil, expired: nil|
            api_response(@client.set_user(
              name,
              new_name: new_name,
              password: password,
              description: description,
              email: email,
              expired: expired,
            ))
          end

          define_tool(
            name: "synology_delete_user",
            description: "Delete a local DSM user.",
            properties: { name: string_prop("Username") },
            required: [ "name" ],
            write: true,
          ) { |name:| api_response(@client.delete_user(name)) }

          define_tool(
            name: "synology_set_user_groups",
            description: "Add or remove a user from local groups. DSM applies the change as a batch task. Confirm with synology_list_group_members. The request sends join_group and leave_group.",
            properties: {
              name: string_prop("Username"),
              join: array_prop("Groups the user should join"),
              leave: array_prop("Groups the user should leave"),
            },
            required: [ "name" ],
            write: true,
          ) { |name:, join: [], leave: []| api_response(@client.set_user_groups(name, join: join, leave: leave)) }

          define_tool(
            name: "synology_set_user_permissions",
            description: "Replace shared-folder permissions for a local user. Each entry needs name, and can set is_writable and is_deny.",
            properties: {
              name: string_prop("Username"),
              permissions: {
                type: "array",
                description: "Share permissions. Example: [{\"name\":\"documents\",\"is_writable\":true,\"is_deny\":false}]",
                items: { type: "object", additionalProperties: true },
              },
            },
            required: %w[name permissions],
            write: true,
          ) { |name:, permissions:| api_response(@client.set_user_permissions(name, permissions)) }
        end

        def define_api_tool
          define_tool(
            name: "synology_describe_api",
            description: "Ask the NAS which path and versions implement one SYNO.* API. SYNO.API.Info query. Does not require a logged-in session.",
            properties: { api: string_prop("API name, for example SYNO.Docker.Container") },
            required: [ "api" ],
          ) { |api:| api_response(@client.describe_api(api)) }

          define_tool(
            name: "synology_call",
            description: "Call any SYNO.* API on this NAS. Use synology_describe_api for the path and max version. " \
                         "Arrays and objects are sent as JSON, which DSM 7 expects for additional, path, and id fields. " \
                         "post true sends a form body and the CSRF token. " \
                         "Creating, deleting, starting, stopping, and the other mutating methods require allow write. " \
                         "Examples: SYNO.Docker.Container list (post true), SYNO.Core.ISCSI.LUN list.",
            properties: {
              api: string_prop("API name, for example SYNO.Docker.Container"),
              method: string_prop("Method name, for example list"),
              version: integer_prop("API version. Default 1."),
              params: object_prop("Extra DSM parameters. Arrays are encoded as JSON."),
              post: boolean_prop("Send POST instead of GET."),
            },
            required: %w[api method],
          ) do |api:, method:, version: nil, params: nil, post: false|
            writing = flag?(post) || writing_method?(method)
            raise SecurityError, "write method disabled" if writing && !allow_write_methods?

            api_response(@client.invoke(api, method, version: version, params: params || {}, post: flag?(post)))
          end
        end

        def writing_method?(name)
          verb = name.to_s
          return true if verb.match?(/delete|remove|uninstall|reboot|shutdown|poweroff|reset|format|eject|kill|destroy|wipe|erase/i)

          WRITE_METHODS.any? { |word| verb == word || verb.start_with?("#{word}_") }
        end

        def flag?(value)
          ActiveModel::Type::Boolean.new.cast(value)
        end
      end
    end
  end
end

Emcp.register_integration(Emcp::Servers::Synology::Server)
