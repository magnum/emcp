# frozen_string_literal: true

require "fileutils"

module Emcp
  module Servers
    module Whatsapp
      class BridgeProcess
        START_TIMEOUT = 20
        DEFAULT_BINARY = File.expand_path("bridge/whatsapp-bridge", __dir__)

        attr_reader :store_dir, :binary, :token, :inbound_url

        def initialize(store_dir:, binary:, token: nil, inbound_url: nil)
          @store_dir = store_dir.to_s
          @binary = binary.to_s
          @token = token.to_s
          @inbound_url = inbound_url.to_s
        end

        def configured?
          resolved_binary.present?
        end

        def missing_binary_message
          "WhatsApp bridge binary not found (#{binary.presence || "unset"}). " \
            "Build it with: cd servers/whatsapp/bridge && go build -o whatsapp-bridge ."
        end

        def resolved_binary
          candidates = [ binary, DEFAULT_BINARY, "whatsapp-bridge" ]
          candidates.find { |path| path.present? && path.include?("/") && File.executable?(path) } ||
            find_on_path(binary.presence || "whatsapp-bridge")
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

        private

        def find_on_path(name)
          return if name.blank? || name.include?(File::SEPARATOR)

          ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
            path = File.join(dir, name)
            return path if File.executable?(path)
          end
          nil
        end

        def spawn_env
          env = {
            "WHATSAPP_STORE_DIR" => store_dir,
            "WHATSAPP_LISTEN" => "127.0.0.1:0",
            "WHATSAPP_URL_FILE" => url_file,
            "WHATSAPP_BRIDGE_TOKEN" => token
          }
          env["WHATSAPP_INBOUND_URL"] = inbound_url if inbound_url.present?
          env
        end

        def inbound_current?
          recorded = File.file?(inbound_file) ? File.read(inbound_file).strip : ""
          recorded == inbound_url
        end

        def wait_for_url!
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + START_TIMEOUT
          loop do
            return if url.present? && running?

            if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
              raise "WhatsApp bridge did not start within #{START_TIMEOUT}s. See #{log_file}"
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
