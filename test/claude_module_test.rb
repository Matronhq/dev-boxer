require_relative "test_helper"
require_relative "support/module_test_case"
require "json"
require "open3"
require "tmpdir"
require_relative "../lib/dev_boxer/modules/07_claude"

class ClaudeModuleTest < DevBoxer::Testing::ModuleTestCase
  HOOK = File.join(TEMPLATES_DIR, "claude-hooks", "partial-clone-guard.py")
  SECRET_HOOK = File.join(TEMPLATES_DIR, "claude-hooks", "no-secret-print.py")
  VOLUME_HOOK = File.join(TEMPLATES_DIR, "claude-hooks", "no-docker-volume-delete.py")
  # Run fixtures and the hook against the temp repos only, even when the
  # suite itself runs inside a git hook.
  CLEAN_GIT_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_CONFIG]
                  .to_h { |k| [k, nil] }.freeze

  def test_settings_gain_each_guard_hook_once_and_keep_everything_else
    Dir.mktmpdir do |home|
      FileUtils.mkdir_p("#{home}/.claude")
      File.write("#{home}/.claude/settings.json", JSON.generate(
        "cleanupPeriodDays" => 7,
        "model" => "opus",
        "hooks" => { "PreToolUse" => [{ "matcher" => ".*", "hooks" => [{ "type" => "command", "command" => "other-hook" }] }] },
      ))
      mod = build_module(DevBoxer::Modules::Claude, { "user" => { "name" => "alice" } })

      mod.stub(:home_dir, home) do
        mod.send(:install_guard_hooks)
        mod.send(:write_settings)
        mod.send(:write_settings)
      end

      settings = JSON.parse(File.read("#{home}/.claude/settings.json"))
      assert_equal "opus", settings["model"]
      commands = settings["hooks"]["PreToolUse"].flat_map { |e| e["hooks"].map { |h| h["command"] } }
      assert_equal [
        "other-hook",
        "python3 #{home}/.claude/hooks/partial-clone-guard.py",
        "python3 #{home}/.claude/hooks/no-secret-print.py",
        "python3 #{home}/.claude/hooks/no-docker-volume-delete.py",
      ], commands
      assert File.executable?("#{home}/.claude/hooks/partial-clone-guard.py")
      assert File.executable?("#{home}/.claude/hooks/no-secret-print.py")
      assert File.executable?("#{home}/.claude/hooks/no-docker-volume-delete.py")
      assert_includes @log_io.string, "already configured"
    end
  end

  def test_guard_denies_history_searches_in_a_partial_clone
    skip "python3 or git missing" unless system("command -v python3 git >/dev/null 2>&1")
    Dir.mktmpdir do |dir|
      partial = git_repo(dir, "partial", partial: true)
      full = git_repo(dir, "full", partial: false)

      assert_equal "deny", decision("git log -S needle -- src", partial)
      assert_equal "deny", decision("cd #{partial} && git log --oneline -G needle", dir)
      assert_equal "deny", decision("git -C #{partial} blame README.md", dir)
      assert_equal "deny", decision("git status && git log --stat origin/master | head", partial)
      assert_equal "deny", decision("git log -S needle -n 1", partial)
      assert_equal "deny", decision("git log -p -3 -n 500", partial)
      assert_equal "deny", decision("git log -U3", partial)
      assert_equal "deny", decision("git log --unified=3", partial)
      assert_equal "deny", decision("git log a#b -S needle", partial)
      assert_equal "deny", decision(%(git log --grep " #1" -S needle), partial)
      assert_equal "deny", decision(%(git log --grep ' #1' -p), partial)
      assert_equal "deny", decision("/usr/bin/git -c core.pager=cat log -S needle", partial)
      assert_equal "deny", decision("git --git-dir=#{partial}/.git log -S needle", dir)
      assert_includes reason("git log -S needle", partial), "git grep"

      assert_nil decision("git log -p -3", partial)
      assert_nil decision("git log -p -n 500 -3", partial)
      assert_nil decision("git log --oneline # -S needle", partial)
      assert_nil decision("git log -n 20 --stat", partial)
      assert_nil decision("git log --oneline -50", partial)
      assert_nil decision("git grep -n needle origin/master", partial)
      assert_nil decision("echo 'git log -S needle'", partial)
      assert_nil decision("git log -S needle -- src", full)
    end
  end

  def test_guard_reads_every_way_git_marks_a_partial_clone
    skip "python3 or git missing" unless system("command -v python3 git >/dev/null 2>&1")
    Dir.mktmpdir do |dir|
      yes = git_repo(dir, "yes", partial: false)
      git(yes, "config", "remote.up.stream.promisor", "yes")
      assert_includes reason("git log -S needle", yes), "remote.up.stream.promisor"

      extension = git_repo(dir, "extension", partial: true)
      git(extension, "config", "core.repositoryformatversion", "1")
      git(extension, "config", "extensions.partialclone", "origin")
      assert_includes reason("git log -S needle", extension), "git config --unset extensions.partialclone"

      # Following the hook's own instructions turns the guard off.
      git(extension, "config", "--unset", "remote.origin.partialclonefilter")
      git(extension, "config", "--unset", "remote.origin.promisor")
      git(extension, "config", "--unset", "extensions.partialclone")
      assert_nil decision("git log -S needle", extension)
    end
  end

  def test_secret_hook_blocks_printing_secrets_and_allows_the_safe_forms
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    # A prefix pattern is the classic slip: ^(COMPOSE) also matches COMPOSER_GITHUB_TOKEN.
    assert_equal "deny", secret_decision(%(grep -E "^(COMPOSE|SITE_BASE)" .docker/.env))
    assert_equal "deny", secret_decision("cat .env.local")
    assert_equal "deny", secret_decision("head -5 ~/app/.env")
    assert_equal "deny", secret_decision("awk -F= '{print $2}' .env")
    assert_equal "deny", secret_decision("cat ~/.composer/auth.json")
    assert_equal "deny", secret_decision(%(grep -E '^(GITHUB_TOKEN)=' .env))
    assert_equal "deny", secret_decision("env")
    assert_equal "deny", secret_decision("sudo -n env")
    assert_equal "deny", secret_decision("env | sort")
    assert_equal "deny", secret_decision("printenv API_KEY")
    assert_equal "deny", secret_decision("docker compose config")
    assert_equal "deny", secret_decision("docker inspect web")
    assert_includes secret_reason("cat .env"), "cut -d= -f1"
    # Ways round a looser check: more fields, wrapper options, quoted ">", loose or inverted patterns,
    # a sink before the reader, a tee on the way, option-only printenv.
    assert_equal "deny", secret_decision("cat .env | cut -d= -f1,2")
    assert_equal "deny", secret_decision("env -u LANG cat .env")
    assert_equal "deny", secret_decision("sudo -u alice cat /home/alice/.env")
    assert_equal "deny", secret_decision("grep '>' .env")
    assert_equal "deny", secret_decision("grep -E '^APP_ENV=|.*' .env")
    assert_equal "deny", secret_decision("grep 'APP_ENV=' .env")
    assert_equal "deny", secret_decision("grep -v '^APP_ENV=' .env")
    assert_equal "deny", secret_decision("grep -A1 '^APP_ENV=' .env")
    assert_equal "deny", secret_decision("printf x | wc -c | cat .env")
    assert_equal "deny", secret_decision("cat .env | tee /dev/stderr | wc -c")
    assert_equal "deny", secret_decision("printenv --null")
    assert_equal "deny", secret_decision("xargs cat .env")
    assert_equal "deny", secret_decision("printf '%s\\n' /dev/null | xargs cat .env")
    assert_equal "deny", secret_decision("xargs -i cat .env")
    assert_equal "deny", secret_decision("xargs --replace cat .env")
    assert_equal "deny", secret_decision("xargs -I {} cat .env")
    assert_equal "deny", secret_decision("cat .env | tee /dev/stderr > copy")
    assert_equal "deny", secret_decision("sudo --user alice cat .env")
    assert_equal "deny", secret_decision("env --unset LANG cat .env")
    assert_equal "deny", secret_decision("timeout --signal KILL 5 cat .env")

    assert_nil secret_decision(%(grep -E '^(COMPOSE_PROJECT_NAME|SITE_BASE_HOST)=' .docker/.env))
    assert_nil secret_decision(%(grep -c '^APP_ENV=' .env))
    assert_nil secret_decision("cut -d= -f1 .env.local")
    assert_nil secret_decision("cat .env.local | cut -d= -f1")
    assert_nil secret_decision("set -a && . .docker/.env && set +a && docker compose ps")
    assert_nil secret_decision(%(sed -e 's/^A=.*/A=b/' a/.env > b/.env))
    assert_nil secret_decision("sed -i 's/a/b/' .env")
    assert_nil secret_decision("env | cut -d= -f1")
    assert_nil secret_decision("env FOO=1 node script.js")
    assert_nil secret_decision("docker compose config --services")
    assert_nil secret_decision(%(docker inspect -f "{{.State.Status}}" web))
    assert_nil secret_decision("cat .env.example")
    assert_nil secret_decision("cat no-secret-print.py")
    assert_nil secret_decision("ls -la .env")
    assert_nil secret_decision("docker compose config > resolved.yml")
    assert_nil secret_decision("docker inspect web > inspect.json")
    assert_nil secret_decision("cat .env | tee a.env > b.env")
    assert_nil secret_decision(%(sed -e 's/^A=.*/A=b/' "$S/.env" > "$D/.env"))
  end

  def test_volume_guard_denies_deleting_docker_volumes
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    assert_equal "deny", volume_decision("docker volume prune -f")
    assert_equal "deny", volume_decision("docker volume rm app_db")
    assert_equal "deny", volume_decision("docker volume remove app_db")
    assert_equal "deny", volume_decision("docker system prune -a --volumes")
    assert_equal "deny", volume_decision("docker compose -f ci.yml down -v")
    assert_equal "deny", volume_decision("docker compose down --volumes --remove-orphans")
    assert_equal "deny", volume_decision("docker-compose down -tv 5")
    assert_equal "deny", volume_decision("docker rm -fv web")
    assert_equal "deny", volume_decision("cd app && docker volume prune")

    assert_nil volume_decision("docker compose down")
    assert_nil volume_decision("docker compose down --remove-orphans")
    assert_nil volume_decision("docker image prune -a")
    assert_nil volume_decision("docker builder prune -f")
    assert_nil volume_decision("docker system prune -a")
    assert_nil volume_decision("docker volume ls")
    assert_nil volume_decision("docker rm -f web")
    assert_nil volume_decision("docker compose down && docker ps -v")
    assert_equal "deny", volume_decision("git commit -F - <<'EOF'\nBlock docker volume prune\nEOF\ngit push")
    assert_equal "deny", volume_decision(%(git commit -m "$(cat <<'EOF'\nBlock docker volume prune\nEOF\n)"))
    assert_nil volume_decision("docker compose down 2>&1 | tail -5")
    # Fails closed: text that names a delete is refused unless it comes from a heredoc or file.
    assert_equal "deny", volume_decision("git commit -m 'Block docker volume prune'")
    assert_equal "deny", volume_decision("git status; bash <<'EOF'\ndocker volume prune -f\nEOF")
    assert_equal "deny", volume_decision("cat <<'EOF' | bash\ndocker volume prune -f\nEOF")
    assert_equal "deny", volume_decision("if true; then docker volume prune -f; fi")
    assert_equal "deny", volume_decision("echo $(docker volume prune -f)")
    assert_equal "deny", volume_decision(%(echo "$(docker volume prune -f)"))
    assert_equal "deny", volume_decision("echo `docker volume rm x`")
    assert_equal "deny", volume_decision("sudo -u root docker volume prune")
    assert_equal "deny", volume_decision("timeout -s KILL 5 docker volume prune -f")
    assert_equal "deny", volume_decision(%(bash -lc "docker volume prune -f"))
    assert_equal "deny", volume_decision(">/dev/null docker volume prune -f")
    assert_equal "deny", volume_decision("docker system prune -af --volumes=true")
    assert_nil volume_decision("docker system prune -af --volumes=false")
    assert_equal "deny", volume_decision(%(docker --context "my ctx" volume prune -f))
    assert_equal "deny", volume_decision(%(docker --context my\\ ctx volume prune -f))
    assert_equal "deny", volume_decision(%(docker --context "$(echo a; echo b)" volume prune -f))
    assert_equal "deny", volume_decision(%(docker compose -p "${APP:-x}" down -v))
    assert_equal "deny", volume_decision("docker -c x>/dev/null volume prune -f")
    assert_equal "deny", volume_decision("docker compose -f a.yml 2>err down --volumes")
    assert_equal "deny", volume_decision(%(git status "<<'EOF'"\ndocker volume prune -f\nEOF))
    assert_equal "deny", volume_decision("git status '<<\"EOF\"'\ndocker volume prune -f\nEOF")
    assert_equal "deny", volume_decision("docker compose >/tmp/log down -v")
    assert_equal "deny", volume_decision("docker-compose >/tmp/log down -v")
    assert_equal "deny", volume_decision("docker >/tmp/log volume prune -f")
    assert_equal "deny", volume_decision(%(gh pr create --body "$(cat <<'EOF'\nNever run docker volume prune\nEOF\n)"))
    assert_equal "deny", volume_decision("docker vol\\\nume prune -f")
    assert_equal "deny", volume_decision("docker compose -f ';' down -v")
    assert_equal "deny", volume_decision(%(docker compose -f "a|b" down -v))
    assert_equal "deny", volume_decision(%(docker compose -f "a\\;b" down -v))
    assert_equal "deny", volume_decision("docker compose -f a\\;b down -v")
    assert_equal "deny", volume_decision(%(bash -c 'docker vol\\ume prune -f'))
    assert_equal "deny", volume_decision(%(bash -lc 'dock\\er compose down --vol\\umes'))
    assert_equal "deny", volume_decision(%(bash -c 'docker "volume" prune -f'))
    assert_equal "deny", volume_decision(%(bash -c 'cd /app; docker volume rm x'))
    assert_equal "deny", volume_decision(%(git status "a\\" <<'EOF'"\ndocker volume prune -f\nEOF))
    assert_equal "deny", volume_decision(%(git commit -m "it's done" -F - <<'EOF'\nNever run docker volume prune\nEOF))
    assert_equal "deny", volume_decision(%(git commit -m "Title" -m "$(cat <<'EOF'\nNever run docker volume prune\nEOF\n)"))
    assert_equal "deny", volume_decision(%(printf '%s\\n' "\ngit status <<'EOF'\n"\ndocker volume prune -f\nEOF))
    assert_equal "deny", volume_decision(%(echo 'a\\' ; docker volume prune -f ; echo 'b'))
    assert_equal "deny", volume_decision(%(bash -c 'x\\';docker volume rm v))
    assert_equal "deny", volume_decision(%(cd /app\ngit commit -F - <<'EOF'\nNever run docker volume prune\nEOF))
    assert_equal "deny", volume_decision(%(TODAY="$(date +%F)"\ngit commit -F - <<'EOF'\nNever run docker volume prune\nEOF))
    assert_equal "deny", volume_decision(%(x="$(echo "a b")" && git commit -F - <<'EOF'\nNever run docker volume prune\nEOF))
    assert_equal "deny", volume_decision(%(x="$(date)\ngit status <<'EOF'\n"\ndocker volume prune -f\nEOF))
    # No heredoc exemption: messages naming a delete go in a file.
    assert_equal "deny", volume_decision(%Q{git commit -m "$(cat <<'EOF'\n$(echo ")")\nEOF\n)" ; x="\ngit status <<'EOF'\n"\ndocker volume prune -f\nEOF})
    assert_nil volume_decision(%(git commit -F - <<'EOF'\nFix a typo in the docker docs\nEOF))
    assert_nil volume_decision("git commit -F /tmp/message.txt")
    assert_equal "deny", volume_decision(%q{docker $'volume' prune -f})
    assert_equal "deny", volume_decision(%q{docker $'vol\x75me' $'\160rune' -f})
    assert_equal "deny", volume_decision(%q{docker $"volume" prune -f})
    assert_equal "deny", volume_decision(%q{docker compose -f $'a;b' down -v})
    assert_nil volume_decision(%q{printf $'%s\n' done})
    assert_equal "deny", volume_decision(%q{docker $'vol\u75me' $'pr\U75ne' -f})
    assert_equal "deny", volume_decision(%q{docker $'volume\0junk' $'prune\x00x' -f})
    assert_equal "deny", volume_decision(%q{docker $'volume\c@junk' prune -f})
    assert_equal "deny", volume_decision(%q{echo "$'" ; docker vol\ume prune -f ; echo "'"})
    assert_equal "deny", volume_decision(%q{echo "$'" ; docker compose -f a\;b down -v ; echo "'"})
    assert_nil volume_decision(%q{docker $'vol\0165me' prune -f})
    assert_equal "deny", volume_decision(%q{docker $'vol\x{75}me' prune -f})
    assert_equal "deny", volume_decision(%q{bash -c "docker \$'vol\\x75me' prune -f"})
    assert_equal "deny", volume_decision(%q{bash -c "bash -c \"docker \\\$'vol\\\\x75me' prune -f\""})
    assert_equal "deny", volume_decision(%q{bash -c "docker compose down \$'-\\x76'"})
    assert_nil volume_decision(%q{docker volume ls --format $'\\x76' ; echo prune})
    assert_equal "deny", volume_decision(%q{docker compose down $'\\x2dv'})
    # Escapes are also removed everywhere (backticks, unquoted heredocs,
    # substitutions inside quotes): failing closed, so this harmless form is refused.
    assert_equal "deny", volume_decision(%q{docker compose down $'\\\\x2dv'})
    assert_equal "deny", volume_decision(%q{echo "$(bash -c "docker \$'vol\\x75me' prune -f")"})
    assert_equal "deny", volume_decision("bash <<EOF\ndocker \\$'vol\\\\x75me' prune -f\nEOF")
    assert_equal "deny", volume_decision("# it's fine\nbash -c \"docker \\$'vol\\\\x75me' prune -f\"")
    assert_equal "deny", volume_decision(%q{echo `bash -c "docker \\$'vol\\\\x75me' prune -f"`})
    assert_equal "deny", volume_decision(%q{docker $'vo\UFFFFFFFFlume' prune -f})
    assert_equal "deny", volume_decision("docker $'volume\\cࠀjunk' prune -f")
    assert_equal "deny", volume_decision(%q{docker $'volume\x{}junk' prune -f})
    assert_equal "deny", volume_decision(%q{docker $'vo\x7flume' prune -f})
    assert_equal "deny", volume_decision(%Q{git commit -F - <<'EOF'\nit's fixed\nEOF\ndocker compose -f ';' down -v})
    assert_equal "deny", volume_decision(%Q{cat <<'EOF'\nsay "hi\nEOF\ndocker compose -f "a;b" down --volumes})
    assert_nil volume_decision("docker run --rm -v data:/data alpine ls")
    assert_nil volume_decision("rm -v notes.txt")
    assert_equal "deny", volume_decision("bash <<EOF\ndocker volume prune -f\nEOF")
    assert_equal "deny", volume_decision("bash <<'EOF'\ndocker volume prune -f\nEOF")
    assert_equal "deny", volume_decision("git commit -F - <<'EOF'\nmsg\nEOF\ndocker volume rm x")
    assert_equal "deny", volume_decision("cat <<'EOF' > msg && docker volume prune -f\nmsg\nEOF")
    assert_equal "deny", volume_decision("docker volume \\\n  prune -f")
    assert_equal "deny", volume_decision("docker --context box-a volume prune -f")
    assert_equal "deny", volume_decision("docker -H ssh://alice@box-b --debug volume rm app_db")
    assert_equal "deny", volume_decision(%(docker "volume" 'prune'))
    assert_equal "deny", volume_decision("docker compose -p app rm -fsv")
    assert_equal "deny", volume_decision("sudo docker volume prune")
    assert_equal "deny", volume_decision(%(bash -c "docker volume prune -f"))
  end

  private

  def volume_decision(command)
    input = JSON.generate("tool_name" => "Bash", "tool_input" => { "command" => command })
    out, status = Open3.capture2("python3", VOLUME_HOOK, stdin_data: input)
    assert status.success?
    out.strip.empty? ? nil : JSON.parse(out)["hookSpecificOutput"]["permissionDecision"]
  end

  def run_secret_hook(command)
    input = JSON.generate("tool_name" => "Bash", "tool_input" => { "command" => command })
    out, status = Open3.capture2("python3", SECRET_HOOK, stdin_data: input)
    assert status.success?
    out.strip.empty? ? nil : JSON.parse(out)["hookSpecificOutput"]
  end

  def secret_decision(command) = run_secret_hook(command)&.fetch("permissionDecision")
  def secret_reason(command) = run_secret_hook(command).fetch("permissionDecisionReason")

  def git_repo(dir, name, partial:)
    path = File.join(dir, name)
    system(CLEAN_GIT_ENV, "git", "init", "-q", path, exception: true)
    if partial
      git(path, "config", "remote.origin.promisor", "true")
      git(path, "config", "remote.origin.partialclonefilter", "blob:none")
    end
    path
  end

  def git(path, *args) = system(CLEAN_GIT_ENV, "git", "-C", path, *args, exception: true)

  def run_hook(command, cwd)
    input = JSON.generate("tool_name" => "Bash", "cwd" => cwd, "tool_input" => { "command" => command })
    out, status = Open3.capture2(CLEAN_GIT_ENV, "python3", HOOK, stdin_data: input)
    assert status.success?
    out.strip.empty? ? nil : JSON.parse(out)["hookSpecificOutput"]
  end

  def decision(command, cwd) = run_hook(command, cwd)&.fetch("permissionDecision")
  def reason(command, cwd) = run_hook(command, cwd).fetch("permissionDecisionReason")
end
