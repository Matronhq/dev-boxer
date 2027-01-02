require "shellwords"

module DevBoxer
  module Modules
    class DevTools < ModuleBase
      module_name  "dev-tools"
      module_order 5

      # Node.js major installed from NodeSource. 26 is the Active LTS line
      # (supported until April 2029). A box on another major is moved to this
      # one: the NodeSource setup script swaps the apt source and apt-get
      # install upgrades the package.
      NODE_MAJOR = 26

      BASE_PACKAGES = %w[
        git build-essential make cmake htop jq unzip wget curl tree ffmpeg
        qrencode
      ].freeze

      def run
        section "Development tools"
        install_base_packages
        install_node
        install_python
        return ok "Matron prerequisites installed" if config.setup&.profile == "starter"
        install_uv
        install_github_cli
        configure_github_auth_for_user
        ok "Development tools setup complete"
      end

      private

      def username = config.user.name

      def install_base_packages
        info "Installing base development packages"
        shell.apt_install(*BASE_PACKAGES)
        ok "Base packages installed"
      end

      def install_node
        if shell.command_exists?("node")
          current = shell.sh!("node --version").strip
          return upgrade_node_within_major(current) if current.start_with?("v#{NODE_MAJOR}.")
        end
        info "Installing Node.js #{NODE_MAJOR} LTS"
        shell.sh!("curl -fsSL https://deb.nodesource.com/setup_#{NODE_MAJOR}.x | bash -")
        shell.apt_install("nodejs")
        # The pipe above has no pipefail: a failed download feeds bash an
        # empty script and still exits 0, and apt then reinstalls the old
        # major. Check what actually got installed.
        installed = shell.sh!("node --version").strip
        unless installed.start_with?("v#{NODE_MAJOR}.")
          raise Shell::Error, "expected Node.js #{NODE_MAJOR} after install, found #{installed}"
        end
        ok "Node.js #{installed} installed"
      end

      # A box already on NODE_MAJOR still takes that line's newer releases
      # (security fixes land as patch releases). Unattended upgrades may not
      # cover the NodeSource source, so refresh it here and upgrade only the
      # installed package; apt leaves it alone when nothing newer is out.
      def upgrade_node_within_major(current)
        shell.apt_update
        # NEEDRESTART_SUSPEND: Ubuntu's needrestart apt hook would otherwise
        # restart every service running the replaced node binary, the bridge
        # included, cutting its live sessions.
        shell.sh!("NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --only-upgrade nodejs")
        installed = shell.sh!("node --version").strip
        if installed == current
          skip "Node.js #{current} is the newest #{NODE_MAJOR}.x release"
          return
        end
        unless installed.start_with?("v#{NODE_MAJOR}.")
          raise Shell::Error, "expected Node.js #{NODE_MAJOR} after upgrade, found #{installed}"
        end
        ok "Node.js upgraded from #{current} to #{installed}"
        # The file viewer holds no sessions, so it can move to the new binary
        # now. The bridge keeps running the old one until its next restart.
        shell.systemctl(:restart, "matron-viewer") if shell.service_active?("matron-viewer")
        warn "The Matron bridge still runs Node.js #{current} until it restarts"
      end

      def install_python
        unless shell.command_exists?("python3")
          shell.apt_install("python3")
        end
        shell.apt_install("python3-pip", "python3-venv")
        ok "Python 3 + pip ready"
      end

      def install_uv
        if shell.sh("su - #{username} -c 'command -v uv'")
          skip "uv already installed"
          return
        end
        info "Installing uv"
        shell.run_as_user(username, "curl -LsSf https://astral.sh/uv/install.sh | sh")
        ok "uv installed"
      end

      # `gh --attach` (image and video upload on issues, PRs and comments)
      # arrived in 2.99.0. An older gh is upgraded rather than skipped.
      MIN_GH_VERSION = "2.99.0"

      def install_github_cli
        installed = installed_gh_version
        if installed && installed >= Gem::Version.new(MIN_GH_VERSION)
          skip "GitHub CLI #{installed} already installed"
          return
        end
        if installed
          info "Upgrading GitHub CLI #{installed} (need #{MIN_GH_VERSION} or later)"
        else
          info "Installing GitHub CLI"
        end
        shell.sh!(
          "curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg " \
          "| dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg"
        )
        shell.sh!("chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg")

        arch = shell.sh!("dpkg --print-architecture").strip
        repo = "deb [arch=#{arch} signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] " \
               "https://cli.github.com/packages stable main\n"
        shell.write_file("/etc/apt/sources.list.d/github-cli.list", repo)

        shell.apt_update
        shell.apt_install("gh")

        # A gh earlier on PATH than the apt one (e.g. /usr/local/bin/gh) is
        # untouched by the install and would still be the one that runs.
        resolved = installed_gh_version
        unless resolved && resolved >= Gem::Version.new(MIN_GH_VERSION)
          raise Shell::Error, "gh on PATH is #{resolved || 'missing'} after install; " \
                              "need #{MIN_GH_VERSION} or later (check `command -v gh`)"
        end
        ok "GitHub CLI #{resolved} installed"
      end

      # The installed gh version, or nil when gh is absent.
      def installed_gh_version
        return nil unless shell.command_exists?("gh")
        version = shell.sh!("gh --version")[/\Agh version (\d+\.\d+\.\d+)/, 1]
        raise Shell::Error, "could not read a version from `gh --version`" unless version
        Gem::Version.new(version)
      end

      # Configure `gh` + git's credential helper for the dev user using the PAT
      # the operator pasted into the wizard. This avoids the mid-setup pause in
      # 08_matron that would otherwise trigger an interactive
      # `gh auth login --web` because the dev user has no GitHub credentials
      # of its own. With this configured, all subsequent `git clone` calls as
      # the dev user against private repos in the PAT's scope just work.
      def configure_github_auth_for_user
        token = config.github&.token
        if token.to_s.empty?
          info "No github.token in secrets.yml; private clones as #{username} will prompt via `gh auth login --web` if needed"
          return
        end

        if shell.sh("su - #{Shellwords.escape(username)} -c 'gh auth status --hostname github.com >/dev/null 2>&1'")
          skip "GitHub CLI already authenticated for #{username}"
          return
        end

        info "Configuring GitHub CLI auth for #{username} from secrets.yml"
        # Pass the token via stdin so it never appears on the command line
        # (and so shell-special characters in tokens can't break the call).
        shell.sh!(
          "su - #{Shellwords.escape(username)} -c 'gh auth login --with-token --hostname github.com'",
          stdin: token,
        )
        shell.run_as_user(username, "gh auth setup-git --hostname github.com")
        ok "GitHub CLI authenticated for #{username}"
      end
    end
  end
end
