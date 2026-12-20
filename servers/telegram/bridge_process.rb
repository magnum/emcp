# frozen_string_literal: true

require "fileutils"

module Emcp
  module Servers
    module Telegram
      class BridgeProcess
        START_TIMEOUT = 20
        DEFAULT_BINARY = File.expand_path("bridge/telegram-bridge", __dir__)

        attr_reader :store_dir, :binary, :token, :inbound_url, :api_id, :api_hash, :phone, :session_key

        def initialize(store_dir:, binary:, token: nil, inbound_url: nil, api_id: nil, api_hash: nil, phone: nil, session_key: nil)
          @store_dir = store_dir.to_s
          @binary = binary.to_s
          @token = token.to_s
          @inbound_url = inbound_url.to_s
          @api_id = api_id.to_s
          @api_hash = api_hash.to_s
          @phone = phone.to_s
          @session_key = session_key.to_s
        end

        def configured?
          resolved_binary.present?
        end

        def missing_binary_message
          "Telegram bridge binary not found (#{binary.presence || "unset"}). " \
            "Build it with: cd servers/telegram/bridge && go build -o telegram-bridge ."
        end

        def resolved_binary
          [ binary, DEFAULT_BINARY ].each do |path|
            return path if native_executable?(path)
          end

          find_on_path(bare_binary_name) || find_on_path("telegram-bridge")
        end

        def running?
          process_alive?(read_pid)
        end

        def url
          return unless File.file?(url_file)

          Emcp.sanitize_env_value(File.read(url_file))
        end

        def ensure_running!
          stop_untracked!
          if running? && url.present? && inbound_current?
            return url
          end

          stop! if running?
          start!
          url
        end

        def start!
          raise missing_binary_message unless configured?

          FileUtils.mkdir_p(store_dir)
          File.write(inbound_file, inbound_url, perm: 0o600)
          File.open(lock_file, File::RDWR | File::CREAT, 0o600) do |lock|
            lock.flock(File::LOCK_EX)
            return url if running? && url.present?

            stop_stale!
            stop_untracked!
            FileUtils.rm_f(url_file)
            pid = Process.spawn(
              spawn_env,
              resolved_binary,
              chdir: store_dir,
              out: [ log_file, "a" ],
              err: [ log_file, "a" ],
              pgroup: true,
            )
            Process.detach(pid)
            File.write(pid_file, "#{pid}\n")
            wait_for_url!
            url
          end
        end

        def stop!
          pid = read_pid
          terminate_bridge!(pid) if pid
          stop_untracked!
        ensure
          FileUtils.rm_f(pid_file)
          FileUtils.rm_f(url_file)
        end

        def pid_file = File.join(store_dir, "bridge.pid")
        def url_file = File.join(store_dir, "bridge.url")
        def lock_file = File.join(store_dir, "bridge.lock")
        def log_file = File.join(store_dir, "bridge.log")
        def inbound_file = File.join(store_dir, "bridge.inbound_url")
        def session_file = File.join(store_dir, "session.bin")

        private

        def bare_binary_name
          name = binary.presence || "telegram-bridge"
          name.include?("/") ? File.basename(name) : name
        end

        def find_on_path(name)
          return if name.blank? || name.include?(File::SEPARATOR)

          ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
            path = File.join(dir, name)
            return path if native_executable?(path)
          end
          nil
        end

        def native_executable?(path)
          return false unless path.present? && path.include?("/") && File.file?(path) && File.executable?(path)

          magic = File.binread(path, 4).to_s.b
          return true if magic.start_with?("#!".b)
          return magic == "\x7FELF".b if RUBY_PLATFORM.include?("linux")
          return mach_o?(magic) if RUBY_PLATFORM.include?("darwin")

          true
        end

        def mach_o?(magic)
          [
            "\xFE\xED\xFA\xCE".b,
            "\xCE\xFA\xED\xFE".b,
            "\xFE\xED\xFA\xCF".b,
            "\xCF\xFA\xED\xFE".b,
            "\xCA\xFE\xBA\xBE".b,
          ].include?(magic.to_s.b)
        end

        def spawn_env
          env = {
            "TELEGRAM_STORE_DIR" => store_dir,
            "TELEGRAM_LISTEN" => "127.0.0.1:0",
            "TELEGRAM_URL_FILE" => url_file,
            "TELEGRAM_BRIDGE_TOKEN" => token,
            "TELEGRAM_API_ID" => api_id,
            "TELEGRAM_API_HASH" => api_hash,
            "TELEGRAM_PHONE" => phone,
            "TELEGRAM_SESSION_KEY" => session_key,
          }
          env["TELEGRAM_INBOUND_URL"] = inbound_url if inbound_url.present?
          env
        end

        def inbound_current?
          recorded = File.file?(inbound_file) ? File.read(inbound_file).strip : ""
          recorded == inbound_url
        end

        def wait_for_url!
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + START_TIMEOUT
          pid = read_pid
          loop do
            return if url.present? && running?

            if pid && !process_alive?(pid)
              raise "Telegram bridge exited before it was ready. See #{log_file}"
            end

            if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
              raise "Telegram bridge did not start within #{START_TIMEOUT}s. See #{log_file}"
            end

            sleep 0.2
          end
        end

        def stop_stale!
          return if running?

          FileUtils.rm_f(pid_file)
        end

        def stop_untracked!
          tracked = read_pid
          untracked_bridge_pids.each do |pid|
            next if pid == tracked

            terminate_bridge!(pid)
          end
        end

        def terminate_bridge!(pid)
          signal_bridge(pid, "TERM")
          20.times do
            break unless process_alive?(pid)

            sleep 0.1
          end
          signal_bridge(pid, "KILL") if process_alive?(pid)
        end

        def signal_bridge(pid, signal)
          Process.kill(signal, -pid)
        rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
          Process.kill(signal, pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end

        def untracked_bridge_pids
          return [] unless File.directory?("/proc")

          binary_name = File.basename(resolved_binary.to_s)
          Dir.children("/proc").filter_map do |entry|
            next unless entry.match?(/\A\d+\z/)

            pid = entry.to_i
            cmdline = File.read("/proc/#{pid}/cmdline").tr("\0", " ")
            next unless cmdline.include?(binary_name)

            cwd = File.readlink("/proc/#{pid}/cwd")
            pid if cwd == store_dir
          rescue Errno::ENOENT, Errno::EACCES
            nil
          end
        end

        def read_pid
          return unless File.file?(pid_file)

          Integer(File.read(pid_file).to_s.strip, exception: false)
        end

        def process_alive?(pid)
          return false unless pid

          Process.kill(0, pid)
          bridge_process?(pid)
        rescue Errno::ESRCH, Errno::EPERM
          false
        end

        def bridge_process?(pid)
          return true unless File.directory?("/proc")

          cmdline = File.read("/proc/#{pid}/cmdline").tr("\0", " ")
          cmdline.include?(File.basename(resolved_binary.to_s))
        rescue Errno::ENOENT, Errno::EACCES
          false
        end
      end
    end
  end
end
