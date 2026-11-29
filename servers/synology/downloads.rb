# frozen_string_literal: true

require "json"
require "uri"

module Emcp
  module Servers
    module Synology
      module Downloads
        TASK_API = "SYNO.DownloadStation2.Task"

        def download_info
          call("SYNO.DownloadStation.Info", "getinfo", version: 2)
        end

        def download_tasks(offset: 0, limit: nil)
          capped = limit.to_i.positive? ? limit.to_i : 100
          params = {
            "offset" => offset.to_i,
            "limit" => capped,
            "additional" => %w[detail transfer],
          }
          data = call(TASK_API, "list", version: 2, params: params)
          format_tasks(data, offset)
        rescue Error => e
          raise unless missing_api?(e)

          data = call(TASK_API, "list", version: 1, params: { "offset" => offset.to_i, "limit" => capped })
          format_tasks(data, offset)
        end

        def download_statistics
          data = call("SYNO.DownloadStation.Statistic", "getinfo", version: 1)
          {
            "speed_download" => data["speed_download"],
            "speed_upload" => data["speed_upload"],
          }
        rescue Error => e
          raise unless missing_api?(e)

          tasks = download_tasks(limit: 100)["tasks"]
          {
            "speed_download" => tasks.sum { |task| task["speed_download"].to_i },
            "speed_upload" => tasks.sum { |task| task["speed_upload"].to_i },
            "note" => "Calculated from the task list",
          }
        end

        def create_download(uri, destination: nil, username: nil, password: nil)
          raise Error, "Only http, https, ftp, and magnet URIs can be downloaded" unless acceptable_uri?(uri)

          absolute, relative = download_destination(destination)
          info = file_info(absolute)
          raise Error, "Destination is not a folder: #{absolute}" unless info["type"] == "directory"

          relative = info["path"].to_s.delete_prefix("/").presence || relative

          params = {
            "type" => "url",
            "destination" => relative,
            "create_list" => false,
            "url" => [ uri.to_s ],
          }
          params["username"] = username if username.present?
          params["password"] = password if password.present?
          data = call(TASK_API, "create", version: 2, post: true, params: params)
          { "success" => true, "destination" => relative, "task_id" => Array(data["task_id"]).map(&:to_s) }
        rescue Error => e
          raise unless missing_api?(e)

          fallback = { "uri" => uri.to_s, "destination" => relative }
          fallback["username"] = username if username.present?
          fallback["password"] = password if password.present?
          data = call(TASK_API, "create", version: 1, post: true, params: fallback)
          { "success" => true, "destination" => relative, "task_id" => Array(data["task_id"] || data["id"]).map(&:to_s) }
        end

        def pause_downloads(task_ids)
          task_action("pause", task_ids)
        end

        def resume_downloads(task_ids)
          task_action("resume", task_ids)
        end

        def delete_downloads(task_ids, force_complete: false)
          ids = task_ids(task_ids)
          data = call(
            TASK_API,
            "delete",
            version: 2,
            post: true,
            params: { "id" => ids, "force_complete" => force_complete == true || force_complete.to_s == "true" },
          )
          { "success" => true, "task_id" => ids, "result" => data }
        end

        private

        def task_action(method, ids)
          list = task_ids(ids)
          data = call(TASK_API, method, version: 2, post: true, params: { "id" => list })
          { "success" => true, "task_id" => list, "result" => data }
        end

        def task_ids(ids)
          list = Array(ids).map(&:to_s).reject(&:empty?)
          raise Error, "task_ids is required" if list.empty?

          list
        end

        def download_destination(destination)
          chosen = destination.to_s.strip
          chosen = default_download_destination if chosen.empty?
          absolute = chosen.start_with?("/") ? chosen : "/#{chosen}"
          [ absolute, absolute.delete_prefix("/") ]
        end

        def default_download_destination
          data = call("SYNO.DownloadStation.Info", "getconfig", version: 1)
          folder = data["default_destination"].to_s.strip
          folder.empty? ? "downloads" : folder
        rescue Error
          "downloads"
        end

        def acceptable_uri?(value)
          text = value.to_s.strip
          return false if text.empty?
          return true if text.match?(/\Amagnet:\?/i)

          parsed = URI.parse(text)
          %w[http https ftp].include?(parsed.scheme.to_s.downcase)
        rescue URI::InvalidURIError
          false
        end

        def format_tasks(data, offset)
          raw = data["tasks"] || data["task"] || []
          tasks = Array(raw).map { |task| format_task(task) }
          {
            "total" => data["total"] || tasks.size,
            "offset" => data["offset"] || offset.to_i,
            "tasks" => tasks,
          }
        end

        def format_task(task)
          detail = task.dig("additional", "detail")
          detail = {} unless detail.is_a?(Hash)
          transfer = task.dig("additional", "transfer")
          transfer = {} unless transfer.is_a?(Hash)
          {
            "id" => (task["id"] || task["task_id"]).to_s,
            "title" => task["title"] || task["filename"],
            "status" => task["status"],
            "size" => task["size"],
            "destination" => detail["destination"],
            "uri" => detail["uri"],
            "size_downloaded" => transfer["size_downloaded"],
            "speed_download" => transfer["speed_download"],
            "speed_upload" => transfer["speed_upload"],
          }.compact
        end
      end
    end
  end
end
