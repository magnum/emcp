# frozen_string_literal: true

require "json"

module Emcp
  module Servers
    module Synology
      module System
        def system_info
          call("SYNO.Core.System", "info")
        rescue Error => e
          raise unless missing_api?(e)

          call("SYNO.DSM.Info", "getinfo", version: 2)
        end

        def utilization
          call("SYNO.Core.System.Utilization", "get")
        end

        def disks
          call("SYNO.Core.Storage.Disk", "list")
        rescue Error => e
          raise unless missing_api?(e)

          { "disks" => storage_info["disks"] || [] }
        end

        def disk_smart(disk_id)
          name = disk_id.to_s.strip
          raise Error, "disk_id is required" if name.empty?

          device = name.start_with?("/dev/") ? name : "/dev/#{name}"
          call("SYNO.Storage.CGI.Smart", "get_smart_info", params: { "device" => device })
        rescue Error => e
          raise if name.start_with?("/dev/")
          raise unless e.code == 117 || missing_api?(e)

          resolved = disk_device(name)
          raise if resolved.blank? || resolved == device

          call("SYNO.Storage.CGI.Smart", "get_smart_info", params: { "device" => resolved })
        end

        def volumes
          call("SYNO.Core.Storage.Volume", "list")
        rescue Error => e
          raise unless missing_api?(e)

          { "volumes" => storage_info["volumes"] || [] }
        end

        def storage_pools
          call("SYNO.Core.Storage.Pool", "list")
        rescue Error => e
          raise unless missing_api?(e)

          storage = storage_info
          { "pools" => storage["storagePools"] || storage["pools"] || [] }
        end

        def network_info
          call("SYNO.Core.Network", "get")
        end

        def packages
          call("SYNO.Core.Package", "list")
        end

        def ups_info
          call("SYNO.Core.ExternalDevice.UPS", "get")
        end

        def system_log(offset: 0, limit: 50)
          call(
            "SYNO.Core.SyslogClient.Log",
            "list",
            params: { "offset" => offset.to_i, "limit" => limit.to_i.positive? ? limit.to_i : 50 },
          )
        end

        def health_summary
          sections = {
            "system" => -> { system_info },
            "utilization" => -> { utilization },
            "disks" => -> { disks },
            "volumes" => -> { volumes },
            "storage_pools" => -> { storage_pools },
            "network" => -> { network_info },
          }
          sections.each_with_object({}) do |(key, reader), summary|
            summary[key] = reader.call
          rescue Error => e
            summary[key] = { "error" => e.message }
          end
        end

        def list_containers(offset: 0, limit: nil)
          call(
            "SYNO.Docker.Container",
            "list",
            version: 1,
            post: true,
            params: {
              "offset" => offset.to_i,
              "limit" => limit.nil? ? -1 : limit.to_i,
              "type" => "all",
            },
          )
        end

        def list_luns
          call(
            "SYNO.Core.ISCSI.LUN",
            "list",
            version: 1,
            params: { "additional" => %w[status is_mapped] },
          )
        end

        def list_users(offset: 0, limit: nil)
          call(
            "SYNO.Core.User",
            "list",
            params: {
              "offset" => offset.to_i,
              "limit" => limit.nil? ? -1 : limit.to_i,
              "type" => "local",
              "additional" => %w[email description expired],
            },
          )
        end

        def get_user(name)
          call("SYNO.Core.User", "get", params: { "name" => required_name(name, "name") })
        end

        def create_user(name, password, description: nil, email: nil, cannot_change_password: false, password_never_expires: true)
          account = required_name(name, "name")
          secret = password.to_s
          raise Error, "password is required" if secret.empty?

          call(
            "SYNO.Core.User",
            "create",
            post: true,
            params: {
              "name" => account,
              "password" => secret,
              "description" => description.to_s,
              "email" => email.to_s,
              "expired" => "normal",
              "cannot_chg_passwd" => truthy?(cannot_change_password),
              "passwd_never_expire" => truthy?(password_never_expires),
              "notify_by_email" => false,
              "send_password" => false,
            },
          )
        end

        def set_user(name, new_name: nil, password: nil, description: nil, email: nil, expired: nil)
          params = { "name" => required_name(name, "name") }
          params["new_name"] = new_name if new_name.present?
          params["password"] = password if password.present?
          params["description"] = description unless description.nil?
          params["email"] = email unless email.nil?
          params["expired"] = expired if expired.present?
          call("SYNO.Core.User", "set", post: true, params: params)
        end

        def delete_user(name)
          call("SYNO.Core.User", "delete", post: true, params: { "name" => required_name(name, "name") })
        end

        def list_groups
          call("SYNO.Core.Group", "list", params: { "offset" => 0, "limit" => -1, "type" => "local" })
        end

        def list_group_members(group)
          call(
            "SYNO.Core.Group.Member",
            "list",
            params: { "group" => required_name(group, "group"), "ingroup" => true },
          )
        end

        def set_user_groups(name, join: [], leave: [])
          call(
            "SYNO.Core.User.Group",
            "join",
            post: true,
            params: {
              "name" => required_name(name, "name"),
              "join_group" => Array(join).map(&:to_s),
              "leave_group" => Array(leave).map(&:to_s),
            },
          )
        end

        def user_permissions(name)
          call(
            "SYNO.Core.Share.Permission",
            "list_by_user",
            params: { "name" => required_name(name, "name"), "user_group_type" => "local_user" },
          )
        end

        def set_user_permissions(name, permissions)
          rows = Array(permissions)
          raise Error, "permissions must be a list" if rows.empty?

          call(
            "SYNO.Core.Share.Permission",
            "set_by_user_group",
            post: true,
            params: {
              "name" => required_name(name, "name"),
              "user_group_type" => "local_user",
              "permissions" => rows,
            },
          )
        end

        private

        def storage_info
          call("SYNO.Storage.CGI.Storage", "load_info")
        end

        def disk_device(disk_id)
          rows = Array(disks["disks"])
          match = rows.find { |disk| disk.is_a?(Hash) && disk["id"].to_s == disk_id }
          match && match["device"].to_s.presence
        end

        def required_name(value, label)
          text = value.to_s.strip
          raise Error, "#{label} is required" if text.empty?

          text
        end

        def truthy?(value)
          value == true || value.to_s == "true"
        end
      end
    end
  end
end
