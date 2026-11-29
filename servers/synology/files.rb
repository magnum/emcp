# frozen_string_literal: true

require "base64"
require "digest"
require "json"

module Emcp
  module Servers
    module Synology
      module Files
        ADDITIONAL = %w[time size owner perm].freeze
        CRITICAL_PATHS = %w[/volume1 /homes /var /etc /usr /bin /sbin].freeze
        DEFAULT_MAX_BYTES = 262_144
        MAX_BYTES = 1_048_576
        SEARCH_ATTEMPTS = 12

        def list_shares
          data = call(
            "SYNO.FileStation.List",
            "list_share",
            version: 2,
            params: { "additional" => %w[time] },
          )
          Array(data["shares"]).map { |share| format_share(share) }
        end

        def list_directory(path)
          folder = format_path(path)
          data = call(
            "SYNO.FileStation.List",
            "list",
            version: 2,
            params: { "folder_path" => folder, "additional" => JSON.generate(ADDITIONAL) },
          )
          Array(data["files"]).map { |file| format_entry(file) }
        end

        def file_info(path)
          formatted = format_path(path)
          data = call(
            "SYNO.FileStation.List",
            "getinfo",
            version: 2,
            params: { "path" => formatted, "additional" => JSON.generate(ADDITIONAL) },
          )
          file = Array(data["files"]).first
          raise NotFound.new("File not found: #{formatted}", code: 408) unless file.is_a?(Hash)
          if file["code"] && !file.key?("name")
            raise NotFound.new("File not found: #{formatted}", code: integer_code(file["code"]) || 408)
          end

          format_entry(file)
        end

        def search_files(path, pattern)
          folder = format_path(path)
          text = pattern.to_s
          raise Error, "pattern is required" if text.strip.empty?

          SEARCH_ATTEMPTS.times do |attempt|
            found = search_once(folder, text)
            return found unless found.nil?

            pause(0.2) if attempt < SEARCH_ATTEMPTS - 1
          end
          raise Error, "File Station discarded the search task. Retry the search."
        end

        def read_file(path, encoding: "text", max_bytes: DEFAULT_MAX_BYTES)
          formatted = format_path(path)
          mode = encoding.to_s
          raise Error, "encoding must be text or base64" unless %w[text base64].include?(mode)

          limit = integer_size(max_bytes)
          raise Error, "max_bytes must be a positive integer" if limit.nil? || limit <= 0
          raise Error, "max_bytes cannot exceed #{MAX_BYTES}" if limit > MAX_BYTES

          info = file_info(formatted)
          raise Error, "Path is not a file: #{formatted}" unless info["type"] == "file"
          if info["size"].is_a?(Integer) && info["size"] > limit
            raise Error, "File is #{info["size"]} bytes, exceeding max_bytes=#{limit}"
          end

          raw = download_bytes(formatted, max_bytes: limit)
          if info["size"].is_a?(Integer) && raw.bytesize != info["size"]
            raise Error, "Downloaded #{raw.bytesize} bytes, File Station reported #{info["size"]}"
          end

          if mode == "text"
            text = raw.dup.force_encoding(Encoding::UTF_8)
            raise Error, "File is not valid UTF-8. Retry with encoding base64." unless text.valid_encoding?

            return { "path" => formatted, "encoding" => "text", "size" => raw.bytesize, "content" => text }
          end

          {
            "path" => formatted,
            "encoding" => "base64",
            "size" => raw.bytesize,
            "sha256" => Digest::SHA256.hexdigest(raw),
            "content" => Base64.strict_encode64(raw),
          }
        end

        def create_folder(folder_path, name, force_parent: false)
          parent = format_path(folder_path)
          clean = plain_name(name, "Directory name")
          raise Error, "Invalid folder path" if parent == "/"

          refuse_critical_exact("#{parent}/#{clean}")
          data = call(
            "SYNO.FileStation.CreateFolder",
            "create",
            version: 2,
            params: {
              "folder_path" => [ parent ],
              "name" => [ clean ],
              "force_parent" => force_parent,
            },
          )
          created = Array(data["folders"]).first
          raise Error, "File Station did not return the created folder" unless created.is_a?(Hash)

          {
            "success" => true,
            "path" => created["path"].presence || "#{parent}/#{clean}",
            "name" => clean,
          }
        end

        def write_file(path, content, encoding: "text", overwrite: false)
          formatted = format_path(path)
          raise Error, "Invalid file path" if formatted == "/"

          directory = File.dirname(formatted)
          filename = plain_name(File.basename(formatted), "Filename")
          refuse_critical_exact(formatted)
          bytes = file_bytes(content, encoding)
          raise Error, "File is larger than #{MAX_BYTES} bytes" if bytes.bytesize > MAX_BYTES

          upload_file(directory, filename, bytes, overwrite: overwrite == true || overwrite.to_s == "true")
          { "success" => true, "path" => formatted, "size" => bytes.bytesize, "encoding" => encoding.to_s }
        end

        def rename_file(path, new_name)
          formatted = format_path(path)
          clean = plain_name(new_name, "New name")
          refuse_critical_exact(formatted)
          call(
            "SYNO.FileStation.Rename",
            "rename",
            version: 2,
            params: { "path" => [ formatted ], "name" => [ clean ] },
          )
          parent = File.dirname(formatted)
          {
            "success" => true,
            "old_path" => formatted,
            "new_path" => parent == "/" ? "/#{clean}" : "#{parent}/#{clean}",
            "name" => clean,
          }
        end

        def copy_file(source_path, destination_folder, overwrite: false)
          transfer(source_path, destination_folder, overwrite: overwrite, remove: false)
        end

        def move_file(source_path, destination, overwrite: false)
          source = format_path(source_path)
          target = format_path(destination)
          if directory?(target)
            return transfer(source, target, overwrite: overwrite, remove: true)
          end

          parent = File.dirname(target)
          name = File.basename(target)
          raise Error, "Destination directory does not exist: #{parent}" unless directory?(parent)
          return transfer(source, parent, overwrite: overwrite, remove: true) if File.basename(source) == name
          return rename_file(source, name) if File.dirname(source) == parent

          raise Error, "Destination #{target} is not an existing folder. Move into a folder, or rename inside the same folder."
        end

        def delete_path(path)
          formatted = format_path(path)
          raise Error, "Cannot delete /" if formatted == "/"
          if critical_prefix?(formatted)
            raise Error, "Cannot delete system path: #{formatted}"
          end

          info = nil
          begin
            info = file_info(formatted)
          rescue NotFound
            raise
          rescue Error
            info = nil
          end
          directory = info&.dig("type") == "directory"
          if share_root?(formatted) && (directory || info.nil?)
            raise Error, "Refusing to delete share root #{formatted}. Delete items inside it."
          end

          started = call(
            "SYNO.FileStation.Delete",
            "start",
            version: 2,
            post: true,
            params: {
              "path" => [ formatted ],
              "accurate_progress" => true,
              "recursive" => directory,
            },
          )
          task_id = started["taskid"].to_s
          raise Error, "File Station did not start the delete" if task_id.empty?

          finished = poll_task("SYNO.FileStation.Delete", version: 2, task_id: task_id, timeout: 60)
          { "success" => true, "path" => formatted, "task_id" => task_id, "finished" => finished["finished"] }
        end

        private

        def search_once(folder, pattern)
          started = call(
            "SYNO.FileStation.Search",
            "start",
            version: 2,
            params: { "folder_path" => folder, "pattern" => pattern },
          )
          task_id = started["taskid"].to_s
          raise Error, "File Station did not start the search" if task_id.empty?

          missing = 0
          deadline = monotonic + 30
          files = []
          offset = 0
          total = nil
          loop do
            page = call(
              "SYNO.FileStation.Search",
              "list",
              version: 2,
              params: {
                "taskid" => task_id,
                "offset" => offset,
                "limit" => 200,
                "additional" => JSON.generate(ADDITIONAL),
              },
            )
            unless page.key?("total") || page.key?("files")
              missing += 1
              return nil if missing >= 2

              pause(0.2)
              next
            end

            missing = 0
            unless page["finished"]
              raise Error, "Search timed out" if monotonic >= deadline

              pause(0.3)
              next
            end

            batch = Array(page["files"])
            files.concat(batch)
            total = page["total"].to_i
            offset = files.size
            break if batch.empty? || files.size >= total
          end
          files.map { |file| format_entry(file) }
        ensure
          release_search(task_id) if task_id.present?
        end

        def release_search(task_id)
          %w[stop clean].each do |action|
            call("SYNO.FileStation.Search", action, version: 2, params: { "taskid" => task_id })
          rescue StandardError
            nil
          end
        end

        def transfer(source_path, destination_folder, overwrite:, remove:)
          source = format_path(source_path)
          folder = format_path(destination_folder)
          raise Error, "Invalid source path" if source == "/"
          raise Error, "Invalid destination path" if folder == "/"

          refuse_critical_exact(source)
          refuse_critical_exact(folder)
          source_info = file_info(source)
          raise Error, "copy only supports a file" if !remove && source_info["type"] != "file"
          raise Error, "Destination directory does not exist: #{folder}" unless directory?(folder)

          final_path = "#{folder}/#{File.basename(source)}"
          raise Error, "Source and destination are the same path" if final_path == source
          replacing = overwrite == true || overwrite.to_s == "true"
          if !replacing && exists?(final_path)
            raise Error, "Destination already exists: #{final_path}"
          end

          started = call(
            "SYNO.FileStation.CopyMove",
            "start",
            version: 3,
            post: true,
            params: {
              "path" => [ source ],
              "dest_folder_path" => folder,
              "overwrite" => replacing,
              "remove_src" => remove,
              "accurate_progress" => true,
            },
          )
          task_id = started["taskid"].to_s
          raise Error, "File Station did not start the transfer" if task_id.empty?

          poll_task("SYNO.FileStation.CopyMove", version: 3, task_id: task_id, timeout: 60)
          target = file_info(final_path)
          if source_info["type"] == "file" && source_info["size"] && target["size"] != source_info["size"]
            raise Error, "Destination size does not match the source: #{final_path}"
          end
          raise Error, "Source still exists after move: #{source}" if remove && exists?(source)

          {
            "success" => true,
            "source_path" => source,
            "destination_path" => final_path,
            "size" => target["size"],
            "removed_source" => remove,
          }
        end

        def poll_task(api, version:, task_id:, timeout:)
          deadline = monotonic + timeout
          loop do
            status = call(api, "status", version: version, params: { "taskid" => task_id })
            if status["finished"]
              raise Error, "#{api} failed: #{status["error"]}" if status["error"]

              return status
            end
            raise Error, "#{api} timed out after #{timeout}s" if monotonic >= deadline

            pause(0.4)
          end
        rescue Error
          begin
            call(api, "stop", version: version, params: { "taskid" => task_id })
          rescue StandardError
            nil
          end
          raise
        end

        def directory?(path)
          file_info(path)["type"] == "directory"
        rescue NotFound
          false
        end

        def exists?(path)
          file_info(path)
          true
        rescue NotFound
          false
        end

        def format_share(share)
          entry = {
            "name" => share["name"],
            "path" => share["path"],
            "description" => share["desc"].to_s,
            "writable" => share["iswritable"] == true,
          }
          times = share.dig("additional", "time")
          if times.is_a?(Hash)
            %w[atime mtime ctime crtime].each do |key|
              epoch = times[key]
              next unless epoch.is_a?(Numeric)

              entry[key] = epoch
              entry["#{key}_iso"] = Time.at(epoch).utc.iso8601
            end
          end
          entry
        end

        def format_entry(file_info)
          additional = file_info["additional"].is_a?(Hash) ? file_info["additional"] : {}
          entry = {
            "name" => file_info["name"],
            "path" => file_info["path"],
            "type" => directory_flag?(file_info["isdir"]) ? "directory" : "file",
            "size" => extract_size(file_info),
          }
          time = additional["time"]
          if time.is_a?(Hash)
            entry["created"] = time["crtime"]
            entry["modified"] = time["mtime"]
            entry["accessed"] = time["atime"]
          end
          owner = additional["owner"]
          if owner.is_a?(Hash)
            entry["owner"] = owner["user"]
            entry["group"] = owner["group"]
          end
          entry["permissions"] = additional.dig("perm", "posix") if additional["perm"].is_a?(Hash)
          entry.compact
        end

        def extract_size(file_info)
          additional = file_info["additional"].is_a?(Hash) ? file_info["additional"] : {}
          integer_size(additional["size"] || file_info["size"])
        end

        def directory_flag?(value)
          value == true || value.to_s == "true" || value.to_s == "1"
        end

        def format_path(path)
          raw = path.to_s.strip.unicode_normalize(:nfc)
          parts = []
          raw.split("/").each do |part|
            next if part.empty? || part == "."

            if part == ".."
              parts.pop
            else
              parts << part
            end
          end
          return "/" if parts.empty?

          "/#{parts.join("/")}"
        end

        def plain_name(name, label)
          clean = name.to_s.strip.gsub(%r{[\\/]}, "")
          raise Error, "#{label} is empty" if clean.empty?

          clean
        end

        def file_bytes(content, encoding)
          if encoding.to_s == "base64"
            Base64.strict_decode64(content.to_s)
          elsif encoding.to_s == "text"
            content.to_s.encode(Encoding::UTF_8)
          else
            raise Error, "encoding must be text or base64"
          end
        rescue ArgumentError
          raise Error, "content is not valid base64"
        end

        def integer_size(value)
          Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def share_root?(path)
          path.split("/").reject(&:empty?).one?
        end

        def critical_prefix?(path)
          CRITICAL_PATHS.any? { |root| path == root || path.start_with?("#{root}/") }
        end

        def refuse_critical_exact(path)
          raise Error, "Refusing system path: #{path}" if CRITICAL_PATHS.include?(path)
        end
      end
    end
  end
end
