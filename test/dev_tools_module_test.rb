require_relative "test_helper"
require_relative "../lib/dev_boxer/modules/05_dev_tools"

class DevToolsModuleTest < Minitest::Test
  def test_skips_github_auth_when_no_token_in_secrets
    recorded = []
    shell = DevBoxer::Shell.new(runner: ->(cmd, _opts = {}) {
      recorded << cmd
      [true, "", ""]
    })
    output = StringIO.new
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash("user" => { "name" => "dev" }),
      log: DevBoxer::Log.new(io: output, color: false),
      shell: shell,
    )

    mod.send(:configure_github_auth_for_user)

    refute(recorded.any? { |c| c.include?("gh auth login") },
           "should not call gh auth login when no token configured")
    assert_includes output.string, "No github.token in secrets.yml"
  end

  def test_uses_pat_to_configure_gh_for_dev_user
    recorded = []
    shell = DevBoxer::Shell.new(runner: ->(cmd, opts = {}) {
      recorded << [cmd, opts]
      success = !cmd.include?("gh auth status")
      [success, "", ""]
    })
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash(
        "user"   => { "name" => "dev" },
        "github" => { "token" => "ghp_secret123" },
      ),
      log: DevBoxer::Log.new(io: StringIO.new, color: false),
      shell: shell,
    )

    mod.send(:configure_github_auth_for_user)

    # Shellwords.escape backslash-escapes spaces in the inner command, so the
    # recorded outer cmd looks like `su - dev -c gh\ auth\ login\ --with-token...`.
    # Match on substrings that don't contain spaces.
    login_call = recorded.find { |(cmd, _)| cmd.include?("--with-token") }
    refute_nil login_call, "should call gh auth login --with-token"
    cmd, opts = login_call
    assert_match(/su - dev -c/, cmd)
    assert_equal "ghp_secret123", opts[:stdin], "token must be piped via stdin, not on the command line"
    refute_includes cmd, "ghp_secret123", "token must never appear on the command line"

    setup_call = recorded.find { |(cmd, _)| cmd.include?("setup-git") }
    refute_nil setup_call, "should call gh auth setup-git after login"
    assert_match(/su - dev -c/, setup_call.first)
  end

  def test_skips_login_when_dev_user_already_authenticated
    recorded = []
    shell = DevBoxer::Shell.new(runner: ->(cmd, _opts = {}) {
      recorded << cmd
      [true, "", ""] # gh auth status returns success → already auth'd
    })
    output = StringIO.new
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash(
        "user"   => { "name" => "dev" },
        "github" => { "token" => "ghp_secret123" },
      ),
      log: DevBoxer::Log.new(io: output, color: false),
      shell: shell,
    )

    mod.send(:configure_github_auth_for_user)

    refute(recorded.any? { |c| c.include?("gh auth login") },
           "should not re-login when gh auth status already succeeds")
    assert_includes output.string, "GitHub CLI already authenticated"
  end

  # `version_output` is what `gh --version` prints before the apt install,
  # `version_after` what it prints once the install has run.
  def gh_install_run(version_output:, gh_present: true, version_after: "gh version 2.101.0 (2026-09-15)\n")
    recorded = []
    installed = false
    shell = DevBoxer::Shell.new(runner: ->(cmd, _opts = {}) {
      recorded << cmd
      installed = true if cmd.include?("apt-get install")
      next [gh_present || installed, "", ""] if cmd.start_with?("command -v gh")
      next [true, installed ? version_after : version_output, ""] if cmd == "gh --version"
      next [true, "amd64\n", ""] if cmd.include?("dpkg --print-architecture")
      [true, "", ""]
    })
    shell.define_singleton_method(:write_file) { |path, _content, **| recorded << "write_file #{path}" }
    output = StringIO.new
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash("user" => { "name" => "dev" }),
      log: DevBoxer::Log.new(io: output, color: false),
      shell: shell,
    )
    mod.send(:install_github_cli)
    [recorded, output.string]
  end

  def test_skips_gh_install_when_version_supports_attach
    recorded, output = gh_install_run(version_output: "gh version 2.99.0 (2026-09-01)\n")

    refute(recorded.any? { |c| c.include?("apt-get install") }, "should not reinstall a current gh")
    assert_includes output, "GitHub CLI 2.99.0 already installed"
  end

  def test_upgrades_gh_older_than_attach_support
    recorded, output = gh_install_run(version_output: "gh version 2.97.0 (2026-07-31)\n")

    assert(recorded.any? { |c| c.include?("apt-get update") }, "should refresh apt before upgrading")
    assert(recorded.any? { |c| c.include?("apt-get install") && c.include?("gh") }, "should upgrade gh")
    assert_includes output, "Upgrading GitHub CLI 2.97.0"
  end

  def test_installs_gh_when_absent
    recorded, output = gh_install_run(version_output: "", gh_present: false)

    assert(recorded.any? { |c| c.include?("apt-get install") && c.include?("gh") }, "should install gh")
    assert_includes output, "Installing GitHub CLI"
  end

  def test_fails_when_an_older_gh_still_wins_on_path_after_upgrade
    error = assert_raises(DevBoxer::Shell::Error) do
      gh_install_run(
        version_output: "gh version 2.97.0 (2026-07-31)\n",
        version_after: "gh version 2.97.0 (2026-07-31)\n",
      )
    end

    assert_includes error.message, "gh on PATH is 2.97.0 after install"
  end

  # The bridge extracts video key frames with ffmpeg whether or not this box
  # transcribes voice notes, so ffmpeg must not depend on the whisper step.
  def test_base_packages_include_ffmpeg
    recorded = []
    shell = DevBoxer::Shell.new(runner: ->(cmd, _opts = {}) {
      recorded << cmd
      [true, "", ""]
    })
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash("user" => { "name" => "dev" }),
      log: DevBoxer::Log.new(io: StringIO.new, color: false),
      shell: shell,
    )

    mod.send(:install_base_packages)

    assert(recorded.any? { |c| c.include?("apt-get install") && c.split.include?("ffmpeg") },
           "should apt-install ffmpeg with the base packages\nrecorded:\n#{recorded.join("\n")}")
  end

  # Agent pairing prints its QR code with qrencode.
  def test_base_packages_include_qrencode
    assert_includes DevBoxer::Modules::DevTools::BASE_PACKAGES, "qrencode"
  end

  # after_install is what `node --version` reports once apt has run.
  def node_install_commands(installed_version, after_install: "v26.15.0")
    recorded = []
    apt_ran = false
    shell = DevBoxer::Shell.new(runner: ->(cmd, _opts = {}) {
      recorded << cmd
      apt_ran = true if cmd.include?("apt-get install")
      if cmd.include?("command -v node")
        [!installed_version.nil?, "", ""]
      elsif cmd == "node --version"
        [true, "#{apt_ran ? after_install : installed_version}\n", ""]
      else
        [true, "", ""]
      end
    })
    mod = DevBoxer::Modules::DevTools.new(
      config: DevBoxer::Config.from_hash("user" => { "name" => "dev" }),
      log: DevBoxer::Log.new(io: StringIO.new, color: false),
      shell: shell,
    )
    mod.send(:install_node)
    recorded
  end

  def test_installs_node_26_from_nodesource_on_a_fresh_box
    recorded = node_install_commands(nil)
    assert_includes recorded, "curl -fsSL https://deb.nodesource.com/setup_26.x | bash -"
    assert(recorded.any? { |c| c.include?("apt-get install") && c.include?("nodejs") })
  end

  def test_moves_a_node_22_box_to_node_26
    recorded = node_install_commands("v22.23.4")
    assert_includes recorded, "curl -fsSL https://deb.nodesource.com/setup_26.x | bash -"
    assert(recorded.any? { |c| c.include?("apt-get install") && c.include?("nodejs") })
  end

  def test_a_node_26_box_takes_a_newer_26_release
    recorded = node_install_commands("v26.15.0", after_install: "v26.15.1")
    refute(recorded.any? { |c| c.include?("nodesource") })
    assert_includes recorded, "apt-get update -qq"
    assert_includes recorded, "NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --only-upgrade nodejs"
    assert_includes recorded, "systemctl restart matron-viewer"
    refute_includes recorded, "systemctl restart matron-bridge"
  end

  def test_a_node_26_box_on_the_newest_release_is_left_running
    recorded = node_install_commands("v26.15.1", after_install: "v26.15.1")
    refute(recorded.any? { |c| c.include?("nodesource") })
    assert_includes recorded, "NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --only-upgrade nodejs"
    refute(recorded.any? { |c| c.include?("systemctl restart") })
  end

  def test_a_version_containing_26_elsewhere_is_not_node_26
    recorded = node_install_commands("v22.26.0")
    assert_includes recorded, "curl -fsSL https://deb.nodesource.com/setup_26.x | bash -"
  end

  def test_fails_when_the_install_leaves_another_major
    error = assert_raises(DevBoxer::Shell::Error) do
      node_install_commands("v22.23.4", after_install: "v22.23.4")
    end
    assert_includes error.message, "expected Node.js 26"
  end
end
