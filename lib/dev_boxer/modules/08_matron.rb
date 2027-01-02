require "securerandom"
require "shellwords"
require_relative "../journal_enrollment"
require_relative "../components"
require "json"

module DevBoxer
  module Modules
    # Matron chat stack: matron-journal (bundled mode only) + matron-bridge.
    #
    #   journal.mode: bundled  — install matron-journal on this box
    #     (loopback :9810), create the journal user, mint the agent token
    #     locally. Remote clients reach it through the Exposure layer.
    #   journal.mode: external — the bridge talks to a central journal over
    #     wss://; the agent token comes from a pre-provisioned file or
    #     app-approved pairing (JournalEnrollment).
    class Matron < ModuleBase
      module_name  "matron"
      module_order 8

      JOURNAL_REPO = "https://github.com/Matronhq/matron-journal.git".freeze
      BRIDGE_REPO  = "https://github.com/Matronhq/matron-bridge.git".freeze
      JOURNAL_DIR  = JournalEnrollment::JOURNAL_DIR
      JOURNAL_LOCAL_HTTP = "http://127.0.0.1:9810".freeze
      JOURNAL_LOCAL_WS   = "ws://127.0.0.1:9810/ws".freeze
      # Where the bridge's own installer puts whisper.cpp, and the model the
      # bridge falls back to when WHISPER_MODEL_PATH is unset.
      WHISPER_SUBDIR = ".local/share/whisper-cpp".freeze
      DEFAULT_WHISPER_MODEL = "small".freeze
      # Beside the journal agent token.
      DEEPINFRA_KEY_PATH = "/etc/matron/deepinfra-api-key".freeze

      def run
        section "Matron chat stack"
        # The journal and bridge use separate users. A restrictive caller
        # umask must not make their shared directory root-only; each secret
        # inside keeps its own owner and private file mode.
        shell.sh!("install -d -m 0755 /etc/matron") if starter?

        case journal_mode
        when "bundled"
          install_journal
          ensure_journal_user
          shell.sh!(matron_admin("user admin #{Shellwords.escape(journal_username)} on")) if starter?
        when "external"
          probe_external_journal!
        else
          raise "Unknown journal.mode: #{journal_mode.inspect} (expected bundled or external)"
        end

        token_file = enrollment.resolve!
        enrollment.ensure_readable_by_user!(token_file)
        install_bridge
        install_voice_notes
        remove_voice_notes
        write_bridge_env(token_file)
        write_mcp_config
        install_systemd_units
        ok "Matron chat stack ready"
      end

      private

      def journal_mode = config.journal&.mode || "bundled"
      def starter? = config.setup&.profile == "starter"
      def username = config.user.name
      def home_dir = "/home/#{username}"
      def bridge_dir = "#{home_dir}/matron-bridge"
      def journal_username = config.journal&.username || username
      def unit_dir = "/etc/systemd/system"

      def enrollment
        @enrollment ||= JournalEnrollment.new(
          config: config, shell: shell, log: log, interactive: interactive?,
        )
      end

      # ----- bundled journal -----

      def install_journal
        unless shell.user_exists?("matron")
          shell.sh!("useradd --system --home-dir #{JOURNAL_DIR} --shell /usr/sbin/nologin matron")
          ok "System user matron created"
        end

        if starter?
          shell.sh!("install -d -o matron -g matron #{JOURNAL_DIR}")
          Components.checkout("journal", JOURNAL_DIR, owner: "matron", shell: shell)
        elsif Dir.exist?(JOURNAL_DIR)
          skip "matron-journal already cloned"
          shell.sh!(as_matron("git -C #{JOURNAL_DIR} pull --ff-only"))
        else
          info "Cloning matron-journal"
          shell.sh!("git clone #{JOURNAL_REPO} #{JOURNAL_DIR}")
          shell.sh!("chown -R matron:matron #{JOURNAL_DIR}")
        end

        info "Installing matron-journal dependencies"
        shell.sh!(as_matron("cd #{JOURNAL_DIR} && ONNXRUNTIME_NODE_INSTALL_CUDA=skip npm ci --omit=dev"))
        shell.sh!(as_matron("mkdir -p #{JOURNAL_DIR}/data"))

        FileUtils.cp("#{JOURNAL_DIR}/deploy/matron-journal.service", "#{unit_dir}/matron-journal.service")
        configure_starter_journal if starter?
        shell.sh!("systemctl daemon-reload")
        shell.systemctl(:enable, "matron-journal")
        shell.systemctl(:restart, "matron-journal")

        # /metrics 401s without a token — any HTTP status means it's up.
        unless shell.wait_for_http("#{JOURNAL_LOCAL_HTTP}/metrics", timeout: 30)
          raise "matron-journal failed to start. Check: journalctl -u matron-journal"
        end
        ok "matron-journal running on loopback :9810"
      end

      # Run journal admin/file commands as the matron user — root would
      # leave root-owned SQLite WAL files / git objects behind and break
      # the service (git also refuses cross-owner repos).
      def as_matron(cmd)
        "runuser -u matron -- sh -c #{Shellwords.escape(cmd)}"
      end

      def matron_admin(args)
        JournalEnrollment.matron_admin_command(args)
      end

      def ensure_journal_user
        unless config.journal&.user_password.to_s.empty?
          skip "Journal user #{journal_username} already onboarded (password in secrets.yml)"
          return
        end

        password = SecureRandom.urlsafe_base64(18)
        if journal_user_exists?
          # Partial earlier run: user exists but the password was never
          # recorded. matron-admin user passwd converges us.
          info "Journal user #{journal_username} exists but secrets.yml has no password — resetting it"
          shell.sh!(matron_admin("user passwd #{Shellwords.escape(journal_username)} --password-stdin"), stdin: password)
        else
          info "Creating journal user #{journal_username}"
          shell.sh!(matron_admin("user add #{Shellwords.escape(journal_username)} --password-stdin"), stdin: password)
        end
        persist_journal_secrets(password)
        ok "Journal user #{journal_username} ready — the password in secrets.yml is your Matron app login"
      end

      def journal_user_exists?
        shell.sh(matron_admin("device list #{Shellwords.escape(journal_username)}") + " >/dev/null 2>&1")
      end

      def persist_journal_secrets(password)
        raise "secrets_path not provided to runner" unless secrets_path
        Config.merge_into_file(secrets_path, {
          "journal" => { "username" => journal_username, "user_password" => password },
        })
      end

      # ----- external journal -----

      def probe_external_journal!
        url = config.journal&.url
        raise "journal.url is required when journal.mode is external" if url.to_s.empty?
        base = JournalEnrollment.https_base(url)
        info "Probing external journal at #{base}"
        result = JournalEnrollment.probe(base, ca_file: config.journal&.ca_file)
        unless result == :ok
          raise "External journal unreachable at #{base}: #{result}\n" \
                "Refusing to install a bridge that would crash-loop — fix journal.url/journal.ca_file and re-run."
        end
        ok "External journal reachable"
      end

      # ----- bridge -----

      def install_bridge
        if starter?
          Components.checkout("bridge", bridge_dir, owner: username, shell: shell)
        elsif Dir.exist?(bridge_dir)
          skip "matron-bridge already cloned"
          unless shell.sh("su - #{username} -c 'cd #{bridge_dir} && git pull --ff-only'")
            warn "Could not update matron-bridge (git pull --ff-only failed); continuing with the current checkout"
          end
        else
          ensure_dev_user_can_clone
          info "Cloning matron-bridge"
          shell.run_as_user(username, "git clone #{BRIDGE_REPO} #{bridge_dir}")
        end

        # Always run: npm install is quick when nothing changed, and it repairs
        # an interrupted install or picks up dependencies after the pull above.
        info "Installing npm dependencies"
        shell.run_as_user(username, "cd #{bridge_dir} && #{starter? ? 'npm ci --omit=dev' : 'npm install'}")
        ok "matron-bridge installed"
      end

      # matron-bridge is public, so this probe normally passes silently;
      # it still matters for private forks (BRIDGE_REPO overridden).
      def ensure_dev_user_can_clone
        probe = "GIT_TERMINAL_PROMPT=0 git ls-remote #{Shellwords.escape(BRIDGE_REPO)} HEAD >/dev/null 2>&1"
        if shell.sh("su - #{Shellwords.escape(username)} -c #{Shellwords.escape(probe)}")
          return
        end

        unless interactive?
          raise "#{username} cannot clone #{BRIDGE_REPO}; re-run interactively so we can run `gh auth login --web` as #{username}"
        end

        info "GitHub auth required for #{username} to clone the bridge repo"
        info "About to run: gh auth login --web --git-protocol https --hostname github.com (as #{username})"
        info "You'll see a one-time code and a URL — open the URL in any browser, paste the code, and authorize."
        shell.run_as_user_interactive(username, "gh auth login --web --git-protocol https --hostname github.com")
        shell.run_as_user_interactive(username, "gh auth setup-git")
        ok "GitHub CLI authenticated for #{username}"
      end

      # ----- voice notes -----

      # The bridge transcribes voice notes locally by shelling out to ffmpeg
      # and whisper.cpp. Neither arrives with its npm dependencies (dev-tools
      # installs ffmpeg; whisper.cpp is built here), so a box
      # provisioned without this step looks healthy until someone actually
      # sends a voice note — the bridge answers every one of them with
      # "Could not transcribe that voice note" (the underlying missing
      # whisper-cli only ever reaches the service log).
      #
      # The bridge ships the installer, so it stays the single source of
      # truth for the whisper.cpp version, build flags and install paths;
      # we only choose the model and honour the operator's opt-out.
      #
      # Best-effort by design: a failed build or model download costs voice
      # notes, never the bridge, so a low-memory or slow-network box still
      # finishes setup with a working chat stack.
      def install_voice_notes
        unless voice_notes_enabled?
          skip "Voice-note transcription disabled (bridge.voice_notes.enabled: false)"
          return
        end
        if file_exists?(whisper_bin) && file_exists?(whisper_model_path)
          skip "Whisper #{whisper_model} model already installed"
          return
        end

        info "Installing ffmpeg + whisper.cpp (#{whisper_model} model) for voice notes — builds from source, takes a few minutes"
        shell.run_as_user(username, whisper_install_cmd)
        ok "Voice-note transcription ready"
      rescue Shell::Error => e
        warn "Whisper install failed — voice notes will not transcribe until you re-run " \
             "`#{whisper_install_cmd}` as #{username}: #{e.message.lines.first&.strip}"
      end

      # Opting out means the journal transcribes voice notes, so a whisper.cpp
      # build left by an earlier run is only dead weight (sources plus a model
      # of hundreds of MB). ffmpeg stays: dev-tools installs it on its own for
      # video key frames.
      def remove_voice_notes
        # Enabled: install_voice_notes owns the directory and already logged.
        return if voice_notes_enabled?
        unless shell.sh("test -d #{Shellwords.escape(whisper_dir)}")
          skip "No local whisper.cpp to remove"
          return
        end

        shell.run_as_user(username, "rm -rf #{Shellwords.escape(whisper_dir)}")
        info "Removed local whisper.cpp — voice notes are transcribed by the journal"
      rescue Shell::Error => e
        # Housekeeping only: a tree the dev user cannot delete (root-owned
        # files) must not stop the bridge .env and units being written.
        warn "Could not remove #{whisper_dir} — delete it by hand to free the space: " \
             "#{e.message.lines.first&.strip}"
      end

      # Both the install and the recovery advice have to carry WHISPER_MODEL.
      # The installer defaults to `small` while .env points WHISPER_MODEL_PATH
      # at the configured model, so a bare re-run on a non-default box installs
      # a model the bridge never reads — and voice notes stay broken in exactly
      # the case the operator is trying to fix.
      def whisper_install_cmd
        "WHISPER_MODEL=#{Shellwords.escape(whisper_model)} bash #{bridge_dir}/setup/install-whisper.sh"
      end

      def voice_notes_enabled? = config.bridge&.voice_notes&.enabled != false
      def whisper_model = config.bridge&.voice_notes&.model || DEFAULT_WHISPER_MODEL
      def whisper_dir = "#{home_dir}/#{WHISPER_SUBDIR}"
      def whisper_bin = "#{whisper_dir}/build/bin/whisper-cli"
      def whisper_model_path = "#{whisper_dir}/models/ggml-#{whisper_model}.bin"

      # Via shell rather than File.exist? so module tests can drive the
      # already-installed / not-yet-installed branches without a real
      # /home/<user> tree.
      def file_exists?(path) = shell.sh("test -f #{Shellwords.escape(path)}")

      # The bridge already defaults to the small model at this exact path, so
      # this line only strictly matters when the operator picks another model
      # — but writing it always keeps .env honest about which model the box
      # actually built.
      def whisper_model_line
        voice_notes_enabled? ? "WHISPER_MODEL_PATH=#{whisper_model_path}" : ""
      end

      def write_bridge_env(token_file)
        info "Generating bridge .env"
        vars = bridge_env_vars(token_file)
        # Before .env, so .env never names a key file that is not there yet.
        write_deepinfra_key_file
        render_private_template("matron-bridge.env", "#{bridge_dir}/.env", vars)
        shell.sh!("chown #{username}:#{username} #{bridge_dir}/.env")
        if starter?
          File.open("#{bridge_dir}/.env", "a") do |f|
            f.puts "MATRON_DEFAULT_AGENT=#{config.agent.provider}"
            f.puts "DEFAULT_WORKDIR=#{home_dir}/work"
          end
          shell.sh!("install -d -o #{username} -g #{username} #{home_dir}/work")
        end
        ok "Bridge .env generated"
      end

      # Memoised: rendered into .env + mcp config within one run, and
      # HMAC_SECRET must be identical across those renders. Persisted so
      # re-runs keep old viewer links valid.
      def bridge_env_vars(token_file = nil)
        @bridge_env_vars ||= {
          "JOURNAL_WS_URL" => journal_ws_url,
          "JOURNAL_TOKEN_FILE" => token_file,
          "USERNAME" => username,
          # The bridge's single-user identity: ALLOWED_USER_IDS[0] is the
          # sender for !start/!resume — without it every command bounces
          # with "Cannot determine sender."
          "ALLOWED_USER_IDS" => "@#{username}:#{enrollment.agent_name}",
          "HMAC_SECRET" => hmac_secret,
          "VIEWER_BASE_URL" => exposure.viewer_base_url,
          "NODE_EXTRA_CA_LINE" => node_extra_ca_line,
          "WHISPER_MODEL_LINE" => whisper_model_line,
          "OPENAI_API_KEY_LINE" => openai_api_key_line,
          "DEEPINFRA_API_KEY_FILE_LINE" => deepinfra_api_key_file_line,
          "SUMMARY_PROVIDERS_LINE" => summary_providers_line,
          "SUMMARY_ANTHROPIC_API_KEY_LINE" => summary_anthropic_api_key_line,
          # /sleep: the host command the bridge runs to stop this box on
          # demand. Empty by default and never guessed — whether stopping the
          # box is reversible is a property of the surrounding infrastructure
          # (an orchestrator that starts it again on demand), which dev-boxer
          # cannot see. The deployer that knows sets it; everyone else gets a
          # /sleep that politely says it is not configured.
          "MATRON_SLEEP_COMMAND" => config.bridge&.sleep_command.to_s,
          "MATRON_SLEEP_WAKE_HINT" => config.bridge&.sleep_wake_hint.to_s,
          "MATRON_DEFAULT_MODEL_LINE" => default_model_line,
        }
      end

      # Render input for the world-readable bridge files (MCP config, unit
      # files). Everything they need is non-secret.
      def public_render_vars = { "USERNAME" => username }

      def journal_ws_url
        journal_mode == "bundled" ? JOURNAL_LOCAL_WS : config.journal.url
      end

      def hmac_secret
        existing = config.bridge&.hmac_secret
        return existing unless existing.to_s.empty?
        generated = SecureRandom.hex(32)
        Config.merge_into_file(secrets_path, { "bridge" => { "hmac_secret" => generated } }) if secrets_path
        generated
      end

      def node_extra_ca_line
        ca = config.journal&.ca_file
        ca.to_s.empty? ? "" : "NODE_EXTRA_CA_CERTS=#{ca}"
      end

      # Optional: the bridge titles conversations and writes rolling TOC
      # summaries through an LLM, preferring OpenAI when a key is set and
      # falling back to Gemini. With neither, sessions still work — titles
      # just keep the first-message fallback — so this stays a whole-line
      # placeholder that renders to nothing when unset, exactly like
      # NODE_EXTRA_CA_LINE. Absent means "summarisation off", not "broken".
      def openai_api_key_line
        key = config.bridge&.openai_api_key
        key.to_s.empty? ? "" : "OPENAI_API_KEY=#{key}"
      end

      # Separate from ANTHROPIC_API_KEY so agent sessions retain their own
      # authentication. Never log or interpolate the value into shell argv.
      def summary_anthropic_api_key_line
        key = config.bridge&.summary_anthropic_api_key.to_s
        return "" if key.empty?
        raise "Invalid bridge.summary_anthropic_api_key format" unless key.match?(/\A[A-Za-z0-9_-]+\z/)
        "SUMMARY_ANTHROPIC_API_KEY=#{key}"
      end

      # Optional: with a DeepInfra key the bridge offers DeepSeek models. It
      # reads the key from a file, so .env carries only the path. Never log
      # the value or interpolate it into shell argv.
      def deepinfra_api_key
        key = config.bridge&.deepinfra_api_key.to_s
        return "" if key.empty?
        raise "Invalid bridge.deepinfra_api_key format" unless key.match?(/\A[A-Za-z0-9_-]+\z/)
        key
      end

      def deepinfra_key_path = DEEPINFRA_KEY_PATH

      def deepinfra_api_key_file_line
        deepinfra_api_key.empty? ? "" : "DEEPINFRA_API_KEY_FILE=#{deepinfra_key_path}"
      end

      # Private to the dev user, whom the bridge runs as. Unset leaves any
      # existing file alone: without the .env line the bridge never reads it.
      def write_deepinfra_key_file
        return if deepinfra_api_key.empty?
        dir = File.dirname(deepinfra_key_path)
        unless Dir.exist?(dir)
          FileUtils.mkdir_p(dir)
          # Whatever root's umask, the dev user must be able to reach the file.
          File.chmod(0o755, dir)
        end
        shell.write_file(deepinfra_key_path, "#{deepinfra_api_key}\n", mode: 0o600, owner: "#{username}:#{username}")
        ok "DeepInfra key file written"
      end

      # Optional order override; unset leaves the bridge default in charge.
      def summary_providers_line
        order = config.bridge&.summary_providers.to_s.delete(" ")
        return "" if order.empty?
        names = order.split(",", -1)
        unless names.any? && names.uniq == names && (names - %w[journal anthropic openai gemini]).empty?
          raise "bridge.summary_providers must be a comma-separated order of journal, anthropic, openai, gemini"
        end
        "SUMMARY_PROVIDERS=#{order}"
      end

      # Box-wide default Claude model for fresh sessions (New Chat picker with
      # no pick, /start without --model, agent_session_start without a model).
      # A whole-line placeholder like OPENAI_API_KEY_LINE: unset renders to
      # nothing, and the bridge falls back to its own default (fable) rather
      # than reading a configured-but-empty value. Resumed sessions keep their
      # own model, and Codex takes its model from its own config.
      # Only an alias or a model name ([A-Za-z0-9._-], plus [1m]-style
      # suffixes) reaches .env: anything else, a line break above all, would
      # inject further lines into the bridge's EnvironmentFile. A bad value
      # warns and renders nothing, leaving the bridge on its own default.
      def default_model_line
        model = config.bridge&.default_model.to_s.strip
        return "" if model.empty?
        unless model.match?(/\A[A-Za-z0-9._\[\]-]+\z/)
          warn "Ignoring bridge.default_model #{model.inspect}: expected an alias such as opus or a claude-* name"
          return ""
        end
        "MATRON_DEFAULT_MODEL=#{model}"
      end

      def write_mcp_config
        if starter?
          # Both AI backends read this persistent overlay. Never regenerate
          # it: connector installers own their entries.
          path = "#{bridge_dir}/mcp-config.local.json"
          shell.write_file(path, JSON.pretty_generate({"mcpServers" => {}, "mcpExtras" => {}}), mode: 0o600, owner: "#{username}:#{username}") unless File.exist?(path)
          return
        end
        info "Generating bridge MCP config"
        # World-readable, so the secrets in bridge_env_vars must not even be
        # in its render input.
        render_template("mcp-config.json", "#{bridge_dir}/mcp-config-generated.json", public_render_vars)
        shell.sh!("chown #{username}:#{username} #{bridge_dir}/mcp-config-generated.json")
        ok "Bridge MCP config generated"
      end

      def install_systemd_units
        info "Installing systemd services"
        # Unit files are world-readable: render them from the username only,
        # never from bridge_env_vars (which carries the .env secrets).
        render_template("matron-bridge.service", "#{unit_dir}/matron-bridge.service", public_render_vars)
        render_template("matron-viewer.service", "#{unit_dir}/matron-viewer.service", public_render_vars)
        shell.sh!("systemctl daemon-reload")
        shell.systemctl(:enable, "matron-bridge")
        shell.systemctl(:enable, "matron-viewer")
        shell.systemctl(:restart, "matron-bridge")
        shell.systemctl(:restart, "matron-viewer")
        ok "Bridge services installed and started"
      end

      def configure_starter_journal
        web_dir = "/opt/matron-web"
        shell.sh!("install -d -o matron -g matron #{web_dir}")
        Components.checkout("web", web_dir, owner: "matron", shell: shell)
        shell.sh!(as_matron("cd #{web_dir} && npx --yes pnpm@10.29.3 install --frozen-lockfile && npx --yes pnpm@10.29.3 build"))
        origin = JournalEnrollment.https_base(exposure.journal_public_url)
        shell.write_file("#{web_dir}/webapp/config.json", JSON.generate({"brand" => "Matron", "journal_server_url" => origin}))
        saved = File.exist?(secrets_path) ? YAML.safe_load_file(secrets_path) : {}
        key = saved.dig("journal", "token_key") || SecureRandom.hex(32)
        raise SetupError, "Invalid saved journal encryption key" unless key.match?(/\A[0-9a-f]{64}\z/)
        Config.merge_into_file(secrets_path, {"journal" => {"token_key" => key}})
        shell.write_file("/etc/matron/journal.env", <<~ENV, mode: 0o640, owner: "root:matron")
          MATRON_PUBLIC_URL=#{origin}
          MATRON_WEB_DIR=#{web_dir}/webapp
          MATRON_TOKEN_KEY=#{key}
          MATRON_PUSH_GATEWAY_URL=https://push.matron.chat
        ENV
        shell.write_file("#{unit_dir}/matron-journal.service.d/onboarding.conf", <<~UNIT)
          [Service]
          EnvironmentFile=/etc/matron/journal.env
        UNIT
      end
    end
  end
end
