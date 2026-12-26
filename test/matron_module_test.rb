require_relative "test_helper"
require "tmpdir"
require_relative "support/module_test_case"
require_relative "../lib/dev_boxer/modules/08_matron"

class MatronModuleTest < DevBoxer::Testing::ModuleTestCase
  def base_config(overrides = {})
    DevBoxer::Config.deep_merge({
      "user" => { "name" => "dev" },
      "journal" => { "mode" => "bundled", "username" => "dev" },
      "exposure" => { "mode" => "ip", "ip" => { "address" => "203.0.113.7" } },
      "hello_world" => { "port" => 9820 },
    }, overrides)
  end

  def build_matron(config_hash = {}, secrets_path: nil)
    DevBoxer::Modules::Matron.new(
      config: DevBoxer::Config.from_hash(base_config(config_hash)),
      log: @log,
      shell: @shell,
      templates_dir: TEMPLATES_DIR,
      secrets_path: secrets_path,
    )
  end

  def test_claude_summary_key_is_private_and_order_defaults_to_the_bridge
    Dir.mktmpdir do |dir|
      mod = build_matron({"bridge" => {"summary_anthropic_api_key" => "test-claude"}}, secrets_path: File.join(dir, "secrets.yml"))
      vars = mod.send(:bridge_env_vars, "/t")
      assert_equal "", vars["SUMMARY_PROVIDERS_LINE"]
      assert_equal "SUMMARY_ANTHROPIC_API_KEY=test-claude", vars["SUMMARY_ANTHROPIC_API_KEY_LINE"]
      refute_includes mod.send(:public_render_vars).values, "test-claude"
      mod.define_singleton_method(:bridge_dir) { dir }
      mod.send(:write_bridge_env, "/t")
      rendered = File.read(File.join(dir, ".env"))
      assert_includes rendered, "SUMMARY_ANTHROPIC_API_KEY=test-claude"
      refute_match(/^ANTHROPIC_API_KEY=/, rendered)
      assert_equal 0o600, File.stat(File.join(dir, ".env")).mode & 0o777
    end
  end

  def test_claude_summary_order_override_and_missing_key
    mod = build_matron({"bridge" => {"summary_providers" => "openai, gemini", "hmac_secret" => "test-hmac"}})
    vars = mod.send(:bridge_env_vars, "/t")
    assert_equal "SUMMARY_PROVIDERS=openai,gemini", vars["SUMMARY_PROVIDERS_LINE"]
    assert_equal "", vars["SUMMARY_ANTHROPIC_API_KEY_LINE"]
  end

  def test_summary_order_accepts_the_journal
    mod = build_matron({"bridge" => {"summary_providers" => "journal,anthropic"}})
    assert_equal "SUMMARY_PROVIDERS=journal,anthropic", mod.send(:summary_providers_line)
  end

  def test_claude_summary_rejects_invalid_settings_without_echoing_the_key
    %w[legacy openai,openai anthropic,typo journal,journal openai, ,openai].each do |order|
      mod = build_matron({"bridge" => {"summary_providers" => order}})
      assert_raises(RuntimeError) { mod.send(:summary_providers_line) }
    end
    mod = build_matron({"bridge" => {"summary_anthropic_api_key" => "private\nINJECT=1"}})
    error = assert_raises(RuntimeError) { mod.send(:summary_anthropic_api_key_line) }
    refute_includes error.message, "private"
  end

  def test_bridge_env_vars_bundled_uses_loopback_ws_and_viewer_from_exposure
    Dir.mktmpdir do |dir|
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))

      vars = mod.send(:bridge_env_vars, "/etc/matron/agent-token")

      assert_equal "ws://127.0.0.1:9810/ws", vars["JOURNAL_WS_URL"]
      assert_equal "/etc/matron/agent-token", vars["JOURNAL_TOKEN_FILE"]
      assert_equal "https://203.0.113.7:8444", vars["VIEWER_BASE_URL"]
      assert_equal "", vars["NODE_EXTRA_CA_LINE"]
      assert vars["HMAC_SECRET"]
      refute(vars.keys.any? { |k| k.start_with?("MATRIX_") })
    end
  end

  # Without ALLOWED_USER_IDS the bridge has no sender identity and answers
  # every !start/!resume with "Cannot determine sender."
  def test_bridge_env_vars_sets_allowed_user_ids_from_user_and_agent_name
    Dir.mktmpdir do |dir|
      mod = build_matron(
        { "journal" => { "agent_name" => "dev-z" } },
        secrets_path: File.join(dir, "secrets.yml"),
      )

      assert_equal "@dev:dev-z", mod.send(:bridge_env_vars, "/t")["ALLOWED_USER_IDS"]
    end
  end

  def test_allowed_user_ids_agent_name_falls_back_to_hostname
    Dir.mktmpdir do |dir|
      respond("hostname -s", success: true, stdout: "box-6\n")
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))

      assert_equal "@dev:box-6", mod.send(:bridge_env_vars, "/t")["ALLOWED_USER_IDS"]
    end
  end

  def test_bridge_env_template_renders_allowed_user_ids
    template = File.read(File.join(TEMPLATES_DIR, "matron-bridge.env"))
    assert_includes template, "ALLOWED_USER_IDS={{ALLOWED_USER_IDS}}"
  end

  # mcp-config-generated.json and the unit files are world-readable: nothing
  # secret may be in their render input, let alone their output.
  def test_public_bridge_files_render_input_carries_no_secrets
    Dir.mktmpdir do |dir|
      mod = build_matron(
        { "bridge" => { "openai_api_key" => "sk-test-123" } },
        secrets_path: File.join(dir, "secrets.yml"),
      )

      assert_equal({ "USERNAME" => "dev" }, mod.send(:public_render_vars))
      %w[mcp-config.json matron-bridge.service matron-viewer.service].each do |name|
        template = File.read(File.join(TEMPLATES_DIR, name))
        assert_equal ["USERNAME"], template.scan(DevBoxer::Template::PLACEHOLDER).flatten.uniq,
                     "#{name} grew a placeholder; add it to public_render_vars only if it is not a secret"
      end
    end
  end

  def test_bridge_env_is_written_private
    Dir.mktmpdir do |dir|
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))
      mod.define_singleton_method(:bridge_dir) { dir }

      mod.send(:write_bridge_env, "/t")

      assert_equal 0o600, File.stat(File.join(dir, ".env")).mode & 0o777
    end
  end

  def test_bridge_env_template_carries_the_openai_key_line
    template = File.read(File.join(TEMPLATES_DIR, "matron-bridge.env"))
    assert_includes template, "{{OPENAI_API_KEY_LINE}}"
  end

  # No key configured is the norm, not an error: the bridge falls back to
  # first-message titles. The line must render away entirely rather than
  # leaving a bare OPENAI_API_KEY=, which would read as a configured-but-
  # empty key.
  def test_openai_key_line_is_empty_when_unconfigured
    Dir.mktmpdir do |dir|
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))
      vars = mod.send(:bridge_env_vars, "/t")

      assert_equal "", vars["OPENAI_API_KEY_LINE"]
      rendered = DevBoxer::Template.render(File.join(TEMPLATES_DIR, "matron-bridge.env"), vars)
      refute_match(/^OPENAI_API_KEY=/, rendered)
    end
  end

  # When a config-management tool supplies the key, it merges it into
  # secrets.yml (never config.yml), and Config.load folds secrets.yml over
  # config.yml.
  def test_openai_key_line_renders_from_secrets_yml
    Dir.mktmpdir do |dir|
      config_path = File.join(dir, "config.yml")
      secrets_path = File.join(dir, "secrets.yml")
      File.write(config_path, base_config.to_yaml)
      File.write(secrets_path, { "bridge" => { "openai_api_key" => "sk-test-123" } }.to_yaml)

      mod = DevBoxer::Modules::Matron.new(
        config: DevBoxer::Config.load(config_path),
        log: @log,
        shell: @shell,
        templates_dir: TEMPLATES_DIR,
        secrets_path: secrets_path,
      )

      assert_equal "OPENAI_API_KEY=sk-test-123", mod.send(:bridge_env_vars, "/t")["OPENAI_API_KEY_LINE"]
    end
  end

  # The rendered .env must be a single OPENAI_API_KEY= line and nothing else —
  # a stray blank-line artifact is harmless, a duplicated key is not.
  def test_rendered_env_contains_the_key_exactly_once
    Dir.mktmpdir do |dir|
      mod = build_matron(
        { "bridge" => { "openai_api_key" => "sk-test-123" } },
        secrets_path: File.join(dir, "secrets.yml"),
      )
      vars = mod.send(:bridge_env_vars, "/t")

      rendered = DevBoxer::Template.render(File.join(TEMPLATES_DIR, "matron-bridge.env"), vars)

      assert_equal 1, rendered.lines.count { |l| l.start_with?("OPENAI_API_KEY=") }
      assert_includes rendered, "OPENAI_API_KEY=sk-test-123"
    end
  end

  def test_deepinfra_key_goes_to_a_private_file_and_env_names_only_the_path
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "deepinfra_api_key" => "test-deepinfra" } }, secrets_path: File.join(dir, "secrets.yml"))
      key_file = File.join(dir, "matron", "deepinfra-api-key")
      mod.define_singleton_method(:bridge_dir) { dir }
      mod.define_singleton_method(:deepinfra_key_path) { key_file }

      mod.send(:write_bridge_env, "/t")

      assert_equal "test-deepinfra\n", File.read(key_file)
      assert_equal 0o600, File.stat(key_file).mode & 0o777
      assert_recorded "chown dev:dev #{key_file}"
      rendered = File.read(File.join(dir, ".env"))
      assert_equal ["DEEPINFRA_API_KEY_FILE=#{key_file}\n"], rendered.lines.grep(/DEEPINFRA/)
      refute_includes rendered, "test-deepinfra"
      refute_recorded(/test-deepinfra/)
      refute_includes @log_io.string, "test-deepinfra"
      refute_includes mod.send(:public_render_vars).values, "test-deepinfra"
    end
  end

  def test_deepinfra_key_directory_is_reachable_under_a_strict_umask
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "deepinfra_api_key" => "test-deepinfra" } })
      key_file = File.join(dir, "matron", "deepinfra-api-key")
      mod.define_singleton_method(:deepinfra_key_path) { key_file }
      old_umask = File.umask(0o077)
      begin
        mod.send(:write_deepinfra_key_file)
      ensure
        File.umask(old_umask)
      end

      assert_equal 0o755, File.stat(File.dirname(key_file)).mode & 0o777
      assert_equal 0o600, File.stat(key_file).mode & 0o777
    end
  end

  def test_deepinfra_key_file_sits_beside_the_agent_token
    mod = build_matron({ "bridge" => { "deepinfra_api_key" => "test-deepinfra" } })
    assert_equal "DEEPINFRA_API_KEY_FILE=/etc/matron/deepinfra-api-key", mod.send(:deepinfra_api_key_file_line)
    assert_equal File.dirname(DevBoxer::JournalEnrollment::TOKEN_PATH), File.dirname(mod.send(:deepinfra_key_path))
  end

  def test_no_deepinfra_key_renders_no_line_and_leaves_the_file_alone
    [{}, { "bridge" => { "deepinfra_api_key" => "" } }].each do |config|
      Dir.mktmpdir do |dir|
        mod = build_matron(config, secrets_path: File.join(dir, "secrets.yml"))
        key_file = File.join(dir, "deepinfra-api-key")
        File.write(key_file, "existing")
        mod.define_singleton_method(:bridge_dir) { dir }
        mod.define_singleton_method(:deepinfra_key_path) { key_file }

        mod.send(:write_bridge_env, "/t")

        refute_match(/DEEPINFRA/, File.read(File.join(dir, ".env")))
        assert_equal "existing", File.read(key_file)
      end
    end
  end

  def test_invalid_deepinfra_key_stops_before_writing_and_is_not_echoed
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "deepinfra_api_key" => "private\nINJECT=1" } }, secrets_path: File.join(dir, "secrets.yml"))
      key_file = File.join(dir, "deepinfra-api-key")
      mod.define_singleton_method(:bridge_dir) { dir }
      mod.define_singleton_method(:deepinfra_key_path) { key_file }

      error = assert_raises(RuntimeError) { mod.send(:write_bridge_env, "/t") }

      refute_includes error.message, "private"
      refute_path_exists key_file
      refute_path_exists File.join(dir, ".env")
    end
  end

  # /sleep stops the whole box, and whether that is reversible depends on the
  # deployment (here: the host's vm-wake starts a stopped guest again). Only a
  # deployer knows, so dev-boxer ships the key empty and never guesses.
  def test_bridge_env_vars_sleep_command_is_empty_by_default
    Dir.mktmpdir do |dir|
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))

      vars = mod.send(:bridge_env_vars, "/t")

      assert_equal "", vars["MATRON_SLEEP_COMMAND"]
      assert_equal "", vars["MATRON_SLEEP_WAKE_HINT"]
    end
  end

  def test_bridge_env_vars_sleep_command_from_config
    Dir.mktmpdir do |dir|
      mod = build_matron(
        { "bridge" => { "sleep_command" => "sudo systemctl poweroff",
                        "sleep_wake_hint" => "you message this chat" } },
        secrets_path: File.join(dir, "secrets.yml"),
      )

      vars = mod.send(:bridge_env_vars, "/t")

      assert_equal "sudo systemctl poweroff", vars["MATRON_SLEEP_COMMAND"]
      assert_equal "you message this chat", vars["MATRON_SLEEP_WAKE_HINT"]
    end
  end

  def test_bridge_env_template_renders_sleep_keys
    template = File.read(File.join(TEMPLATES_DIR, "matron-bridge.env"))
    assert_includes template, "MATRON_SLEEP_COMMAND={{MATRON_SLEEP_COMMAND}}"
    assert_includes template, "MATRON_SLEEP_WAKE_HINT={{MATRON_SLEEP_WAKE_HINT}}"
  end

  # Unset must render no line at all, so the bridge applies its own default
  # instead of reading a configured-but-empty MATRON_DEFAULT_MODEL.
  def test_default_model_line_is_empty_when_unconfigured
    Dir.mktmpdir do |dir|
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))
      vars = mod.send(:bridge_env_vars, "/t")

      assert_equal "", vars["MATRON_DEFAULT_MODEL_LINE"]
      rendered = DevBoxer::Template.render(File.join(TEMPLATES_DIR, "matron-bridge.env"), vars)
      refute_match(/^MATRON_DEFAULT_MODEL=/, rendered)
    end
  end

  def test_default_model_line_renders_from_config
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "default_model" => "opus" } },
                         secrets_path: File.join(dir, "secrets.yml"))
      vars = mod.send(:bridge_env_vars, "/t")

      rendered = DevBoxer::Template.render(File.join(TEMPLATES_DIR, "matron-bridge.env"), vars)
      assert_equal ["MATRON_DEFAULT_MODEL=opus\n"], rendered.lines.grep(/^MATRON_DEFAULT_MODEL=/)
    end
  end

  def test_default_model_line_rejects_line_breaks
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "default_model" => "opus\nEVIL=1" } },
                         secrets_path: File.join(dir, "secrets.yml"))

      assert_equal "", mod.send(:bridge_env_vars, "/t")["MATRON_DEFAULT_MODEL_LINE"]
    end
  end

  def test_default_model_line_accepts_context_suffix
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "default_model" => "opus[1m]" } },
                         secrets_path: File.join(dir, "secrets.yml"))

      assert_equal "MATRON_DEFAULT_MODEL=opus[1m]", mod.send(:bridge_env_vars, "/t")["MATRON_DEFAULT_MODEL_LINE"]
    end
  end

  def test_bridge_env_vars_external_uses_journal_url_and_ca_line
    Dir.mktmpdir do |dir|
      mod = build_matron(
        { "journal" => { "mode" => "external", "url" => "wss://chat.example.com/ws", "ca_file" => "/etc/matron/chat-ca.pem" } },
        secrets_path: File.join(dir, "secrets.yml"),
      )

      vars = mod.send(:bridge_env_vars, "/etc/matron/agent-token")

      assert_equal "wss://chat.example.com/ws", vars["JOURNAL_WS_URL"]
      assert_equal "NODE_EXTRA_CA_CERTS=/etc/matron/chat-ca.pem", vars["NODE_EXTRA_CA_LINE"]
    end
  end

  def test_hmac_secret_is_memoised_and_persisted
    Dir.mktmpdir do |dir|
      secrets_path = File.join(dir, "secrets.yml")
      mod = build_matron({}, secrets_path: secrets_path)

      first = mod.send(:bridge_env_vars, "/t")["HMAC_SECRET"]
      second = mod.send(:bridge_env_vars, "/t")["HMAC_SECRET"]

      assert_equal first, second
      assert_equal first, YAML.safe_load_file(secrets_path).dig("bridge", "hmac_secret")
    end
  end

  def test_hmac_secret_reused_from_config
    mod = DevBoxer::Modules::Matron.new(
      config: DevBoxer::Config.from_hash(base_config("bridge" => { "hmac_secret" => "keepme" })),
      log: @log, shell: @shell, templates_dir: TEMPLATES_DIR,
    )

    assert_equal "keepme", mod.send(:bridge_env_vars, "/t")["HMAC_SECRET"]
  end

  def test_ensure_journal_user_skips_when_password_recorded
    Dir.mktmpdir do |dir|
      mod = build_matron({ "journal" => { "user_password" => "already" } }, secrets_path: File.join(dir, "secrets.yml"))

      mod.send(:ensure_journal_user)

      refute_recorded(/matron-admin/)
    end
  end

  def test_ensure_journal_user_adds_user_and_persists_password
    Dir.mktmpdir do |dir|
      secrets_path = File.join(dir, "secrets.yml")
      respond_default(success: true)
      mod = build_matron({}, secrets_path: secrets_path)
      mod.stub(:journal_user_exists?, false) do
        mod.send(:ensure_journal_user)
      end

      # Inner command is Shellwords-escaped inside the runuser wrapper, so
      # spaces arrive as backslash-space in the recorded string.
      assert_recorded(/matron-admin\\ user\\ add\\ dev\\ --password/)
      secrets = YAML.safe_load_file(secrets_path)
      assert_equal "dev", secrets.dig("journal", "username")
      assert secrets.dig("journal", "user_password")
    end
  end

  def test_ensure_journal_user_resets_password_when_user_exists_but_unrecorded
    Dir.mktmpdir do |dir|
      respond_default(success: true)
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))
      mod.stub(:journal_user_exists?, true) do
        mod.send(:ensure_journal_user)
      end

      assert_recorded(/matron-admin\\ user\\ passwd\\ dev\\ --password/)
      refute_recorded(/matron-admin\\ user\\ add/)
    end
  end

  def test_probe_failure_raises_before_bridge_install
    mod = build_matron({ "journal" => { "mode" => "external", "url" => "wss://chat.example.com/ws" } })

    DevBoxer::JournalEnrollment.stub(:probe, "Errno::ECONNREFUSED: nope") do
      error = assert_raises(RuntimeError) { mod.send(:probe_external_journal!) }
      assert_match(/chat\.example\.com/, error.message)
      assert_match(/ECONNREFUSED/, error.message)
    end
  end

  # Voice notes were the bug this covers: the bridge shells out to ffmpeg and
  # whisper-cli, dev-boxer installed neither, and the failure surfaced only as
  # "Could not transcribe that voice note" the first time someone sent one.
  def test_install_voice_notes_runs_the_bridge_installer_when_absent
    respond("test -f /home/dev/.local/share/whisper-cpp/build/bin/whisper-cli", success: false)
    mod = build_matron

    mod.send(:install_voice_notes)

    # Shellwords-escaped inside the `su - dev -c` wrapper, so `=` and spaces
    # arrive backslashed.
    assert_recorded(%r{WHISPER_MODEL\\=small.*setup/install-whisper\.sh})
  end

  def test_install_voice_notes_passes_the_configured_model
    respond("test -f /home/dev/.local/share/whisper-cpp/build/bin/whisper-cli", success: false)
    mod = build_matron({ "bridge" => { "voice_notes" => { "model" => "medium" } } })

    mod.send(:install_voice_notes)

    assert_recorded(/WHISPER_MODEL\\=medium/)
  end

  # Idempotent re-runs must not rebuild whisper.cpp or re-download the model.
  def test_install_voice_notes_skips_when_binary_and_model_present
    respond_default(success: true)
    mod = build_matron

    mod.send(:install_voice_notes)

    refute_recorded(/install-whisper\.sh/)
  end

  # A binary from an earlier run plus a missing model (interrupted download)
  # must still converge, not report "already installed".
  def test_install_voice_notes_reinstalls_when_model_missing
    respond("test -f /home/dev/.local/share/whisper-cpp/models/ggml-small.bin", success: false)
    mod = build_matron

    mod.send(:install_voice_notes)

    assert_recorded(/install-whisper\.sh/)
  end

  def test_install_voice_notes_can_be_disabled
    respond_default(success: false)
    mod = build_matron({ "bridge" => { "voice_notes" => { "enabled" => false } } })

    mod.send(:install_voice_notes)

    refute_recorded(/install-whisper\.sh/)
  end

  # Opting out must not leave `WHISPER_MODEL_PATH=` (empty) in .env pointing
  # the bridge at a model nothing installed.
  def test_bridge_env_vars_omits_whisper_line_when_voice_notes_disabled
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "voice_notes" => { "enabled" => false } } },
                         secrets_path: File.join(dir, "secrets.yml"))

      assert_equal "", mod.send(:bridge_env_vars, "/t")["WHISPER_MODEL_LINE"]
    end
  end

  # Voice notes are a nice-to-have; a whisper build that OOMs or times out on
  # a small box must not take the whole chat stack down with it.
  def test_install_voice_notes_failure_warns_instead_of_aborting_setup
    respond_default(success: false)
    mod = build_matron

    mod.send(:install_voice_notes)

    assert_match(/Whisper install failed/, @log_io.string)
    assert_match(%r{setup/install-whisper\.sh}, @log_io.string)
  end

  # The recovery command is only useful if it reinstates the *configured*
  # model. The installer defaults to small while .env points at whatever was
  # configured, so a bare re-run would leave the bridge reading a model path
  # nothing wrote — voice notes still broken, with setup reporting success.
  def test_install_voice_notes_failure_warning_names_the_configured_model
    respond_default(success: false)
    mod = build_matron({ "bridge" => { "voice_notes" => { "model" => "medium" } } })

    mod.send(:install_voice_notes)

    assert_match(%r{WHISPER_MODEL=medium bash \S*/setup/install-whisper\.sh}, @log_io.string)
  end

  def test_bridge_env_vars_points_the_bridge_at_the_installed_model
    Dir.mktmpdir do |dir|
      mod = build_matron({ "bridge" => { "voice_notes" => { "model" => "medium" } } },
                         secrets_path: File.join(dir, "secrets.yml"))

      assert_equal "WHISPER_MODEL_PATH=/home/dev/.local/share/whisper-cpp/models/ggml-medium.bin",
                   mod.send(:bridge_env_vars, "/t")["WHISPER_MODEL_LINE"]
    end
  end

  # A box whose journal transcribes voice notes has no use for a local
  # whisper.cpp build (sources plus a model of hundreds of MB), so opting out
  # must also clear one an earlier run left behind.
  def test_remove_voice_notes_deletes_the_install_when_disabled
    respond("test -d /home/dev/.local/share/whisper-cpp", success: true)
    mod = build_matron({ "bridge" => { "voice_notes" => { "enabled" => false } } })

    mod.send(:remove_voice_notes)

    # Shellwords-escaped inside the `su - dev -c` wrapper: spaces arrive
    # backslashed, so this is `rm -rf <dir>` run as the dev user.
    assert_recorded(%r{\Asu - dev -c rm\\ -rf\\ /home/dev/\.local/share/whisper-cpp\z})
    assert_match(/Removed local whisper\.cpp/, @log_io.string)
  end

  # Re-runs on an already-clean box must not touch the filesystem.
  def test_remove_voice_notes_is_a_noop_when_dir_missing
    respond("test -d /home/dev/.local/share/whisper-cpp", success: false)
    mod = build_matron({ "bridge" => { "voice_notes" => { "enabled" => false } } })

    mod.send(:remove_voice_notes)

    refute_recorded(/rm\\? -rf/)
    refute_match(/Removed local whisper/, @log_io.string)
    assert_match(/No local whisper\.cpp to remove/, @log_io.string)
  end

  # Clearing the old install is housekeeping. A tree the dev user cannot
  # delete (say, root-owned files from an installer run under sudo) must cost
  # only the disk space, never the bridge .env and units that follow.
  def test_remove_voice_notes_warns_and_continues_when_rm_fails
    respond("test -d /home/dev/.local/share/whisper-cpp", success: true)
    respond("su - dev -c rm\\ -rf\\ /home/dev/.local/share/whisper-cpp", success: false,
            stderr: "rm: cannot remove: Permission denied")
    mod = build_matron({ "bridge" => { "voice_notes" => { "enabled" => false } } })

    mod.send(:remove_voice_notes)

    assert_match(%r{Could not remove /home/dev/\.local/share/whisper-cpp}, @log_io.string)
    refute_match(/Removed local whisper/, @log_io.string)
  end

  # The two voice-note steps only work as a pair if run calls both, in order.
  def test_run_removes_voice_notes_right_after_installing_them
    mod = build_matron
    calls = []
    enrollment = Object.new
    enrollment.define_singleton_method(:resolve!) { "/t" }
    enrollment.define_singleton_method(:ensure_readable_by_user!) { |_| nil }
    mod.define_singleton_method(:enrollment) { enrollment }
    %i[install_journal ensure_journal_user install_bridge install_voice_notes
       remove_voice_notes write_bridge_env write_mcp_config install_systemd_units].each do |step|
      mod.define_singleton_method(step) { |*| calls << step }
    end

    mod.run

    assert_includes calls.each_cons(4).to_a,
                    %i[install_bridge install_voice_notes remove_voice_notes write_bridge_env]
  end

  # Voice notes on means the install step owns that directory; removal must
  # not even look at it.
  def test_remove_voice_notes_never_runs_when_enabled
    respond_default(success: true)
    mod = build_matron

    mod.send(:remove_voice_notes)

    refute_recorded(/rm\\? -rf/)
    refute_recorded(/test -d/)
  end

  def test_bridge_env_template_renders_whisper_model_line
    template = File.read(File.join(TEMPLATES_DIR, "matron-bridge.env"))
    assert_includes template, "{{WHISPER_MODEL_LINE}}"
  end

  def test_systemd_units_are_matron_named
    Dir.mktmpdir do |dir|
      respond_default(success: true)
      mod = build_matron({}, secrets_path: File.join(dir, "secrets.yml"))
      mod.stub(:bridge_dir, dir) do
        mod.stub(:unit_dir, dir) do
          mod.send(:install_systemd_units)
        end
      end

      assert File.exist?(File.join(dir, "matron-bridge.service"))
      assert File.exist?(File.join(dir, "matron-viewer.service"))
      assert_includes File.read(File.join(dir, "matron-bridge.service")), "/home/dev/matron-bridge/index.js"
      # The bridge reconnects on its own; ordering it after network-online
      # would add the DHCP wait (~2.5 s) to every dev-VM wake.
      assert_includes File.read(File.join(dir, "matron-bridge.service")), "After=network.target\n"
      refute_match(/^(After|Wants)=.*network-online/, File.read(File.join(dir, "matron-bridge.service")))
      assert_includes File.read(File.join(dir, "matron-viewer.service")), "viewer/start.js"
      assert_recorded(/systemctl restart matron-bridge/)
      assert_recorded(/systemctl restart matron-viewer/)
    end
  end
end
