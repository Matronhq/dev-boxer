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
    # A format that prints the environment, with a name filter after it: the filter misses names like COMPOSER_AUTH.
    assert_equal "deny", secret_decision(%(docker inspect web --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -v TOKEN))
    assert_equal "deny", secret_decision(%(docker inspect --format='{{json .Config}}' web))
    assert_equal "deny", secret_decision(%(docker container inspect -f '{{json .}}' web))
    assert_equal "deny", secret_decision(%(docker inspect -f'{{index .Config.Env 0}}' web))
    # Other spellings of the same output: pipelines, index, printf, trim markers, variables, the json keyword.
    assert_equal "deny", secret_decision(%(docker inspect --format '{{ .Config | json }}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{ . | json }}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{index .Config "Env"}}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{- .Config -}}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{printf "%v" .}}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{json $}}' web))
    assert_equal "deny", secret_decision(%(docker inspect --format json web))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{with .Config}}{{json .}}{{end}}' web))
    # cut -d= -f1 passes a line with no '=', so it hides nothing from a template that prints bare values.
    assert_equal "deny", secret_decision(%(docker inspect --format '{{range .Config.Env}}{{println (index (split . "=") 1)}}{{end}}' web | cut -d= -f1))
    # A multi-line value's later lines have no '=', so cut passes them through even from the plain listing.
    assert_equal "deny", secret_decision(%(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' web | cut -d= -f1))
    assert_equal "deny", secret_decision(%(docker inspect -f=json web))
    assert_equal "deny", secret_decision(%(F='{{json .}}'; docker inspect -f"$F" web))
    assert_equal "deny", secret_decision(%(docker inspect --format '"{{json .Config}}"' web))
    # A command substitution supplies a format the hook cannot see, in either spelling.
    assert_equal "deny", secret_decision(%(export F='{{json .}}'; docker inspect -f"`printenv F`" web))
    assert_equal "deny", secret_decision(%(export F='{{json .}}'; docker inspect --format "$(printenv F)" web))
    # A name split across lines by a backslash is joined by the shell before docker sees it.
    assert_equal "deny", secret_decision(%(docker inspect -f"{{.Config.E\\\nnv}}" web))
    assert_equal "deny", secret_decision(%(docker inspect -f{{.Config.E\\\nnv}} web))
    # A backslash at the end of a comment joins nothing, so the redirect on the next line is not this command's.
    assert_equal "deny", secret_decision(%(docker inspect -f '{{.Config.Env}}' web # \\\n> /dev/null))
    # Both at once: the first backslash joins the name, the comment's backslash joins nothing.
    assert_equal "deny", secret_decision(%(docker inspect -f"{{.Config.E\\\nnv}}" web # \\\n> /dev/null))
    # A comment also starts straight after a closing parenthesis, which ends a word as a space does.
    assert_equal "deny", secret_decision(%(docker inspect -f '{{.Config.Env}}' web | (cat)# \\\n> /dev/null))
    # An escaped parenthesis is part of a word, so the # after it starts no comment and the name is still joined.
    assert_equal "deny", secret_decision(%[docker inspect web\\)# -f{{.Config.E\\\nnv}}])
    # Any number of backslashes at the end of a stage still leaves it readable.
    assert_equal "deny", secret_decision(%(docker inspect web # \\\\\n))
    assert_equal "deny", secret_decision(%(cat .env # \\\\))
    # A process substitution is not a file: its command prints what it is given.
    assert_equal "deny", secret_decision(%(docker inspect --format '{{json .Config}}' web > >(cat)))
    assert_equal "deny", secret_decision(%(docker inspect --format '{{json .Config}}' web | tee >(cat) | wc -c))
    # A second cut before the names-only cut can pick the values out.
    assert_equal "deny", secret_decision(%(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' web | cut -d= -f2- | cut -d= -f1))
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
    assert_nil secret_decision(%(docker inspect -f "{{.Config.Image}} {{json .Mounts}}" web))
    assert_nil secret_decision(%(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' web > env.txt))
    assert_nil secret_decision(%(docker inspect --format '{{with .Config}}{{.Image}}{{end}}' web))
    assert_nil secret_decision(%(docker inspect --format '{{json .Config}}' web | sha256sum))
    assert_nil secret_decision("cat .env.example")
    assert_nil secret_decision("cat no-secret-print.py")
    assert_nil secret_decision("ls -la .env")
    assert_nil secret_decision("docker compose config > resolved.yml")
    assert_nil secret_decision("docker inspect web > inspect.json")
    assert_nil secret_decision("cat .env | tee a.env > b.env")
    assert_nil secret_decision(%(sed -e 's/^A=.*/A=b/' "$S/.env" > "$D/.env"))
  end

  def test_secret_hook_covers_android_signing_files
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    # local.properties is where the Android SDK path lives, so it gets opened often, and signing passwords sit beside it.
    ["cat local.properties", "cat ~/app/local.properties", "cd app && head -5 local.properties | sort",
     "grep PASSWORD local.properties", "cat signing.properties", "sed -n 1,9p ~/keys/app-signing.properties",
     "cat app/keystore.properties", "strings release.jks", "xxd ~/.android/debug.keystore",
     %(grep -E '^(STORE_PASSWORD)=' local.properties), %q(grep -E '^(sdk\.dir|release\.password)=' local.properties),
     # An unescaped dot matches any character, so the key is not spelled out.
     %(grep -E '^(sdk.dir)=' local.properties), %q(grep -E '^(sdk\.)' local.properties)].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    [%q(grep -E '^(sdk\.dir)=' local.properties), %q(grep '^sdk\.dir=' local.properties),
     "cut -d= -f1 local.properties", "grep -c = local.properties", "cp local.properties ../other/",
     "echo 'sdk.dir=/opt/android' > local.properties", "ls -la local.properties release.jks",
     "keytool -list -keystore release.jks", "cat gradle.properties", "cat gradle/wrapper/gradle-wrapper.properties",
     "cat local.properties.example"].each do |command|
      assert_nil secret_decision(command), command
    end
  end

  def test_secret_hook_covers_wildcard_names
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    ["cat .env*", "cat .env.*", "cat .env?", "cat *.env", "cat *.pem", "cat ~/keys/*.key", "cat *.jks",
     "cat *signing*.properties", "cat app+signing.properties", "cat *.properties", "cat app/*.properties",
     "cat include *.properties", "cat x-g *.properties", "sed -n 1,9p *.properties", "grep -n kotlin *.properties",
     "rg -g '*.kts' kotlin *.properties", "grep -e kotlin *.properties", "grep -f words *.properties",
     "egrep -E kotlin *.properties", "fgrep -r kotlin *.properties", "/usr/bin/egrep -T kotlin *.properties",
     "grep kotlin < *.properties", "grep kotlin <app/*.properties", "rg kotlin 0< *.properties",
     "grep kotlin <> *.properties", "rg kotlin 0<>*.properties", %(grep kotlin < "my app"/*.properties),
     "grep kotlin < my\\ app/*.properties", "grep kotlin < 'app'/*.properties"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    ["cat .envrc", "ls *.jks", "cat .env* > all.txt", "cat .env* | cut -d= -f1", "grep -c x *.jks", "cat *.md",
     "find . -name '*.pem' | head", "grep -rn --include='*.properties' kotlin .",
     # A search filter, however it is written, names no file.
     "grep -rn --include '*.properties' kotlin .", "rg -g '*.properties' kotlin", "rg -g'*.properties' kotlin",
     "rg --glob '*.properties' kotlin", "rg --iglob='*.properties' kotlin", "rg -ng '*.properties' kotlin",
     "rg -g  '*.properties' kotlin", "rg kotlin -g '*.properties' src", "grep -n '*.properties' README.md",
     "grep '< *.properties' README.md", "grep '*.properties' < README.md"].each do |command|
      assert_nil secret_decision(command), command
    end
  end

  def test_secret_hook_reads_every_pattern_given_to_grep
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    # A second pattern, from an option or a file, can print the whole file.
    ["grep -E -e '^(APP_ENV)=' -e '.*' .env", "grep -E '^(APP_ENV)=' -e '.*' .env",
     "grep -E -e'.*' '^(APP_ENV)=' .env", "grep -Ee '.*' '^(APP_ENV)=' .env",
     "grep -E '^(APP_ENV)=' --regexp='.*' .env", "grep -E '^(APP_ENV)=' .env --regex '.*'",
     "grep -E -e '^(APP_ENV|API_TOKEN)=' .env", "grep -E '^(APP_ENV)=' -f patterns .env",
     "grep -Efpatterns '^(APP_ENV)=' .env", "grep --file=patterns '^(APP_ENV)=' .env",
     # Lines around the match, and lines that do not match.
     "grep -1 '^APP_ENV=' .env", "grep -n -C2 '^APP_ENV=' .env", "grep --inv '^APP_ENV=' .env",
     "rg --passthru '^APP_ENV=' .env",
     # The whole file as one line, or a dot that also matches line ends.
     "grep -z '^APP_ENV=' .env", "grep --null-data '^APP_ENV=' .env", "rg -U --multiline-dotall '^APP_ENV=.*' .env",
     "rg -c --json foo .env",
     # The L is part of a pattern here, and in rg it follows symlinks: neither lists names only.
     "grep -eURL .env", "rg -L foo .env",
     # The c, l and q here are in an option's value.
     "rg -gsrc foo .env", "rg -rql foo .env", "rg -tsql foo .env", "rg -g src/lib foo .env", "grep -dskip foo .env",
     # A value that looks like an exact key is not the pattern.
     "rg -r '^A=' foo .env", "rg --replace '^A=' foo .env", "grep --label '^A=' foo .env",
     "rg --glob-not '^A=' foo .env", "rg -G '^A=' foo .env", "rg --in '^A=' foo .env"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    ["grep -E -e '^(APP_ENV)=' .env", "grep -E --regexp='^(APP_ENV)=' .env", "grep -E -e '^A=' -e '^B=' .env",
     "grep -E -- '^(APP_ENV)=' .env", "grep -Eh '^(A|B)=' .env", "grep -m1 '^APP_ENV=' .env",
     "grep -m 1 '^APP_ENV=' .env", "rg -g '!vendor' '^APP_ENV=' .env", "rg -tsql -l foo .env",
     "rg -z '^APP_ENV=' .env", "rg -zl foo .env", "grep --max-count 1 '^APP_ENV=' .env",
     "rg --color never '^APP_ENV=' .env", "grep --color '^APP_ENV=' .env", "grep -G '^APP_ENV=' .env",
     "rg -N '^APP_ENV=' .env", "rg -l foo .env", "grep -L foo .env", "grep -qf patterns .env"].each do |command|
      assert_nil secret_decision(command), command
    end
  end

  def test_secret_hook_reads_redirect_targets_as_the_shell_does
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    # A quoted terminal device is still a terminal, and so is a file descriptor; the last redirect wins.
    [%(docker inspect -f '{{.Config.Env}}' web > "/dev/stdout"), %(cat .env > "/dev/stdout"), "cat .env >/dev/fd/1",
     "cat .env > '/dev/tty'", "cat .env > out.txt > /dev/stdout", "cat .env 2>/dev/null",
     %(cat ">x" .env)].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    [%(cat .env > "out file.txt"), "cat .env > out.txt 2>&1", "cat .env &> out.txt"].each do |command|
      assert_nil secret_decision(command), command
    end
    # A > in a comment or inside a substitution is not a redirect of this command.
    ["cat .env > /dev/tty # > out.txt", "cat .env # > out.txt", "cat .env > /dev/tty $(echo a > b)",
     "cat .env > /dev/tty `echo a > b`", "cat .env > /dev/tty ${x:->y}", "cat .env > /dev/tty <(echo a > b)",
     "cat .env > >(cat > out.txt)"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    assert_equal "deny", secret_decision("cat .env > out.txt $(echo 'a\\') > /dev/tty")
    # A # inside ${ } or straight after a substitution is part of the word, so the command after it is still read.
    ["echo ${x:-a #b}; env", "echo $(date)#x; env", "cat <(ls)#x; env", "echo $((1+1))#x; env",
     "echo ${x:-a #b}; (env)", "echo hi # (\n(env)"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # The command is read with and without its comments, so a # misjudged either way hides nothing.
    ["echo $(case a in a) date;; esac)#x; env", "echo $\\\n(date)#x; env", "echo $\\\n{x:-a #b}; env",
     "echo ${x:-)} $(date)#x; env", "ls # it's a note\nenv"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # The price: a comment that itself holds a secret-printing command is refused. An ordinary note is not.
    assert_equal "deny", secret_decision("ls # note; env")
    assert_equal "deny", secret_decision("cat .env > out.txt # > /dev/tty")
    assert_nil secret_decision("ls # list the files")
    assert_nil secret_decision("cat .env > out.txt # a note")
    assert_nil secret_decision("cat .env > out.txt $(echo a > /dev/tty)")
    # A secret file named as a quoted input redirect is still read.
    assert_equal "deny", secret_decision(%(cat < ".env"))
    assert_equal "deny", secret_decision(%(grep TOKEN < '.env'))
    # Escapes in $'...' are decoded before the command is judged.
    assert_equal "deny", secret_decision("docker inspect -f $'{{.Config.E\\x6ev}}' web")
    assert_equal "deny", secret_decision("docker inspect -f $'{{ .Con\\x66ig }}' web")
    assert_equal "deny", secret_decision("cat $'.en\\166'")
    assert_nil secret_decision("docker inspect -f $'{{.State.Status}}\\n' web")
    # Every redirect operator is kept out of the arguments, alone or attached.
    ["env &> /dev/tty", "env &>> /dev/tty", "env >& /dev/tty", "env >| /dev/tty", "printenv >& /dev/stderr",
     "set >| /dev/tty"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    assert_nil secret_decision("env >| out.txt")
    assert_equal "deny", secret_decision("echo \\>| env")
    assert_equal "deny", secret_decision("echo '>'| env")
    # A terminal is a terminal however its path is spelled.
    ["cat .env > /dev/./stdout", "cat .env > /proc/thread-self/fd/1", "cat .env > /dev//tty",
     "env | tee /dev/../dev/stderr > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    assert_nil secret_decision("cat .env > /dev/shm/copy")
    assert_nil secret_decision("cat .env > /dev/null")
    # A note after a safe sink changes nothing; a quote inside a comment cannot swallow the next command.
    assert_nil secret_decision("env | wc -l # count them")
    assert_nil secret_decision("cat .env | cut -d= -f1 # names only")
    assert_equal "deny", secret_decision("echo $(case a in a)# it's\n date;; esac); env")
    assert_equal "deny", secret_decision("echo $(date)#x; env # it's")
    assert_equal "deny", secret_decision("cat $(date)#x .env")
    assert_equal "deny", secret_decision("cat $(date)#x \\\n.env")
    assert_equal "deny", secret_decision("cat $(date)#x \\\n> /dev/null; env")
    assert_nil secret_decision("echo $(date)#x \\\n'a; env' > out.txt")
    assert_equal "deny", secret_decision("ls # note \\\nenv")
    assert_equal "deny", secret_decision("echo $(date)#'a \\\nb'; env")
    assert_equal "deny", secret_decision("ls # it's\ncat $(date)#x .env")
    assert_equal "deny", secret_decision("cat ${x:- #} \\\n.env")
    assert_equal "deny", secret_decision("cat ${x:- #} .env")
    assert_equal "deny", secret_decision("echo $(date)#\\'; env")
    # A quoted word that looks like a redirect is an argument, and the name after it is still read.
    [%(printenv '<<<' SECRET_TOKEN PATH), %(printenv '>' API_KEY), %(printenv ">|" API_KEY),
     %(printenv '&>' API_KEY)].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # More spellings of a terminal, of stdout, and of an input redirect.
    ["env > //dev/tty", "env | tee //dev/stdout > out.txt", "cat .env > out.txt 01> /dev/tty", %(<".env" cat),
     "<.env cat"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # A redirect belongs to its own command, not to one sent to the background before it.
    assert_equal "deny", secret_decision("cat .env & echo done 1> out.txt")
    assert_equal "deny", secret_decision("env & wait")
    assert_nil secret_decision("cat .env > out.txt 2>&1 & wait")
    assert_nil secret_decision("env |& wc -l")
    assert_equal "deny", secret_decision("echo \\<& env")
    assert_equal "deny", secret_decision("echo \\|& env")
    # An & inside arithmetic, an expansion or a substitution does not end the command.
    assert_equal "deny", secret_decision("cat $((1 & 1)) .env")
    assert_equal "deny", secret_decision("cat ${x:-a & b} .env")
    # Brackets the hook miscounts do not hide a command sent to the background.
    assert_equal "deny", secret_decision("echo ${x:-(} & env")
    assert_equal "deny", secret_decision("echo ${x:-(} & cat .env")
    assert_equal "deny", secret_decision("cat .env > out.txt 000001> /dev/tty")
    assert_equal "deny", secret_decision("cat .env > out.txt \u00b2> /dev/tty; env")
    assert_equal "deny", secret_decision("printenv '>'\fx API_KEY")
    # exec with a redirect re-points stdout for the rest of the group, whatever the group's own redirect says.
    assert_equal "deny", secret_decision("{ exec >&2; env; } > out.txt")
    assert_equal "deny", secret_decision("( exec 1>/dev/tty; cat .env ) | sha256sum")
    ["{ exec>&2; env; } > out.txt", "{ >&2 exec; env; } > out.txt", "{ command exec >&2; env; } > out.txt",
     "{ builtin exec >&2; env; } > out.txt", "{ 'exec' >&2; env; } > out.txt", "{ x=1 exec >&2; env; } > out.txt",
     "{ if true; then exec >&2; fi; env; } > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # A `{ }` group inside runs in the same shell, so its exec counts for what follows; a subshell's does not.
    assert_equal "deny", secret_decision("{ { exec >&2; }; env; } > out.txt")
    # Two groups in one stage: the first re-points stdout for the second.
    assert_equal "deny", secret_decision("{ if { exec >&2; } then { env; true; } fi; } > out.txt")
    assert_nil secret_decision("{ if ( exec >&2; ) then { env; true; } fi; } > out.txt")
    # A later group in the same stage is refused whatever redirect follows it: the safe side.
    assert_equal "deny", secret_decision("{ if { exec >&2; } then { env; } > vars.txt; fi; } > out.txt")
    assert_equal "deny", secret_decision("{ if { exec >&2; } then { env; } fi > vars.txt; { env; } > /dev/tty; } > out.txt")
    assert_equal "deny", secret_decision("{ if { exec >&2; } then { env; } fi > vars.txt; } > out.txt")
    assert_equal "deny", secret_decision("{ if { exec >&2; } then { env; } > /dev/tty; fi; } > out.txt")
    # A loop body or a function runs again after its exec has re-pointed stdout.
    ["{ while true; do :; env; exec >&2; done; } > out.txt", "{ for i in 1 2; do env; exec >&2; done; } > out.txt",
     "{ while true; do env; { exec >&2; }; done; } > out.txt", "{ f() { env; exec >&2; }; f; f; } > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    assert_nil secret_decision("{ env; exec >&2; } > out.txt")
    assert_nil secret_decision("{ echo 'do not exec this' > note.txt; env; } > out.txt")
    assert_nil secret_decision("f() { ls; }; { f; env; } > out.txt")
    assert_nil secret_decision("f() { exec >&2; }; f; env > out.txt")
    assert_nil secret_decision("{ while true; do (exec >&2); env; done; } > out.txt")
    # The command after a shell keyword or a case pattern is read as a command.
    ["while true; do env; done", "if true; then env; fi", "! env", "for i in 1; do cat .env; done", "if env; then :; fi",
     "until env; do :; done", "if true; then :; else env; fi", "if false; then :; elif env; then :; fi", "coproc env",
     "case $x in a) env;; esac", "case $x in a) ls;; b) cat .env;; esac", "case $x in a | b) env;; esac",
     "if true; then if true; then env; fi; fi", "while true; do ! env; done",
     "case $x in a)env;; esac", "case $x in a) ls;; b)cat .env;; esac", "case $x in a|b)env;; esac",
     "coproc { env > /dev/tty; }", "coproc worker { env > /dev/tty; }", "coproc (env > /dev/tty)",
     "coproc worker { cat .env >&2; }", "case $x in \"a)b\" ) env;; esac", "case $x in 'a)'b ) cat .env;; esac",
     "case $x in a\\)b) env;; esac", "cat coproc { .env; }", "cat coproc x { .env; }",
     "case x in x)! env;; esac", "case x in x)if env; then :; fi;; esac", "if (true) then env; fi",
     "while { true; } do cat .env; done", "{ if { exec >&2; } then env; fi; } > out.txt",
     "{ eval 'exec >&2'; env; } > out.txt", "{ eval e'xec' '>&2'; env; } > out.txt",
     "{ eval \"'exec' >&2\"; env; } > out.txt", "x=$(true)foo env", "x=$(true)foo cat .env",
     "cat if coproc { .env if }", "cat if { .env; }", "cat function x { .env; }", "cat time -p { .env; }",
     "if { true; } then { env; } fi", "case $x in (a) env;; esac",
     "case $x in @(a) ) env;; esac", "case $x in a) ls;; @(b) ) cat .env;; esac", "case $x in a | b ) env;; esac",
     "case $x in @(a)) env;; esac", "case $x in a) ls;; +(b))cat .env;; esac",
     "x=${x:-)foo} env", "x=${x:-)foo} cat .env", "{ exec >&2\n\u0000\nenv; } > out.txt",
     "f() { exec >&2; }; { f; env; } > out.txt", "function f { exec >&2; }; { f; cat .env; } | sha256sum",
     "case x in x)A='v)z' env;; esac", "case x in x)A='v)z' cat .env;; esac", "case x in 'x)'y)'e'nv;; esac",
     "if [[ x ]] then { env; } fi", "if if true; then true; fi then { env; } fi", "cat fi then { .env; }",
     "while while true; do true; done do { cat .env; } done", "if case x in x) true;; esac then { env; } fi",
     "cat ]] then { .env; }", "if (( 1 )) then { env; } fi",
     "x=`#)foo` env", "x=`#)foo` cat .env", "trap env DEBUG; true", "trap env EXIT; true", "trap -- 'cat .env' EXIT",
     "{ trap env EXIT; } > out.txt", "eval env", "eval 'cat .env'", "e=exec; { $e >&2; env; } > out.txt",
     "e=exec; { command $e >&2; env; } > out.txt", "{ eval '$e >&2'; env; } > out.txt",
     "eval -- env", "eval -- 'cat .env'", "{ eval \"$r\"; env; } > out.txt", "{ trap \"$r\" DEBUG; env; } > out.txt",
     "c=c; { exe$c >&2; env; } > out.txt", "{ ex${c} >&2; cat .env; } | sha256sum",
     "x=$(( 1 )) env", "case x in a) x=$(( 1 )) env;; esac", "x=$((1)) env", "x=$(echo a b) cat .env",
     "x=$(( (1 + 2) * 3 )) y=2 env", "c=c; f() { exe$c >&2; }; { f; env; } > out.txt",
     "e=exec; { x+=1 $e >&2; env; } > out.txt", "e=exec; { a[0]=1 $e >&2; env; } > out.txt",
     "e=exec; { {fd}>/dev/null $e >&2; env; } > out.txt",
     "x='(' env", "x=$(echo '(') cat .env", "x=\\( env", "x+=1 env", "a[0]=1 cat .env", "{fd}>/dev/null env",
     "e=exec; { x+=$(echo hi there) $e >&2; env; } > out.txt", "e=exec; { a[0]=$(( 1 + 2 )) $e >&2; env; } > out.txt",
     "cat .env > out.txt ${fd}>/dev/tty", "cat .env > out.txt >{fd}>/dev/tty", "cat .env > out.txt {1}>/dev/tty",
     "cat .env > out.txt \\{fd}>/dev/tty", "cat .env > out.txt x{fd}>/dev/tty",
     "x=${x:-(} env", "x=${x:-a b} cat .env", "x=${x:-)} y=$(( 1 + 2 )) env", "cat .env >out.txt {f\u00e9}>&2",
     "{ ex[e]c >&2; env; } > out.txt", "{ e?ec >&2; cat .env; } | sha256sum", "{ command ex* >&2; env; } > out.txt",
     "{ eval 'while :; do env; exec >&2; done'; } > out.txt",
     "x=$${ env", "x=$${ cat .env", "case x in $${x) env;; esac", "cat .env > out.txt $${ > /dev/tty",
     "cat .env > /dev/tty \\$${x:->out.txt}",
     "x=`#(` cat .env", "x=`echo a (` env", "cat .env >out.txt x\\ {fd}>&2", "cat .env >out.txt 'x '{fd}>&2",
     "{ eval 'ex[e]c >&2'; env; } > out.txt", "{ eval 'e?ec >&2'; cat .env; } | sha256sum",
     "cat .env >out.txt {fd\"\"}>&2", "cat .env >out.txt {f\\d}>&2", "cat .env >out.txt {'fd'}>/dev/tty",
     "x=\"$(echo \"(\")\" env", "x=\"$(echo \")\")\" env", "x=\"$(echo \"(\")\" cat .env",
     "x=\"`echo \\\"(\\\"`\" env", "x=\"${y:-\"(\"}\" cat .env", "case x in \"$(echo \")\")\") env;; esac",
     "trap 'exec >/dev/tty' DEBUG; { env; } > out.txt", "trap 'exec >/dev/tty' USR1; { kill -USR1 $$; env; } > out.txt",
     "x=${y:-$(echo \"}\")} env", "x=${y:-$(echo '}' \")\")} cat .env", "x=\"${y:-it's}\" env",
     "x=\"${y:-$(echo \"a'b\")}\" cat .env", "x=$(echo \"$(echo \")\")\") env", "x=${y:-`echo \\}`} env",
     "x=$(echo $${) env", "x=\"$(echo $${)\" cat .env", "x=${y:-$${} env",
     "printenv ${name:-API_KEY}", "printenv \"$(printf API_KEY)\"", "cat @(x) coproc { .env @(y) }",
     "cat @(x) if { .env; }", "case x in (a) { env; };; esac", "case x in @(a)) { env; };; esac",
     "{ eval 'f''(''){ exec >/dev/tty; }'; } > out.txt; { f; env; } > out.txt",
     "{ e''val 'fu''nction f { exec >/dev/tty; }'; } > out.txt; { f; env; } > out.txt",
     "f+() { env; }; f+", "g@ () { cat .env; }; g@", "h!(){ env; }",
     "cat @() { .env; }", "cat x@() { .env; }", "cat x () { .env; }", "f () { env; }; f", "function f () { env; }",
     "if case x in esac then { env; } fi", "while case x in esac do { env; break; } done",
     "cat case x in esac then { .env; }",
     "if case $(echo a b) in esac then { env; } fi", "if case x$(echo a b)y in esac then { cat .env; } fi",
     "if case ${x:-a b} in esac then { env; } fi", "if case $(case y in esac) in esac then { env; } fi",
     "if case <(true) in esac then { env; } fi", "if case >(true)x in esac then { cat .env; } fi",
     "if case <(true)in in esac then { env; } fi", "if case $(true)in in esac then { cat .env; } fi",
     "cat<.env", "ls;cat<.env", "X=1 cat<.env", "cat<.env>/dev/tty", "env>/dev/tty", "cat .env>out.txt>/dev/tty",
     "{ trap 'exec >&2' DEBUG; env; } > out.txt", "{ trap 'eval \"exec >&2\"' DEBUG; : ; cat .env; } > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    ["echo do env", "cat<<.env", "env>out.txt", "cat .env>out.txt", "cat<.env>out.txt", "cat .env 2>&1>out.txt", "ls 'a<.env'", "{ env; exec >&2; echo \"while\"; } > out.txt", "x=${x:-(} ls", "x=$(( 1 )) ls", "f() { echo \"$1\" > note.txt; }; { f a; env; } > out.txt", "trap - EXIT", "trap 'rm -f tmp.txt' EXIT", "eval 'env > out.txt'", "{ echo $x > note.txt; env; } > out.txt",
     "cat $(echo fi) then { ls; }", "'do' ls", "if true; then env > out.txt; fi", "while read -r line; do echo \"$line\"; done < list.txt",
     "case $x in a) ls;; esac", "for f in *.rb; do wc -l \"$f\"; done"].each do |command|
      assert_nil secret_decision(command), command
    end
    # An escaped < is an argument, so the > after it is the redirect that wins.
    assert_equal "deny", secret_decision("cat .env >x \\<>/dev/tty")
    assert_nil secret_decision("cat .env >x <>/dev/tty")
    assert_equal "deny", secret_decision("cat .env >x 1<>/dev/tty")
    assert_equal "deny", secret_decision("{ { { exec >&2; }; }; cat .env; } | sha256sum")
    assert_nil secret_decision("{ ( exec >&2 ); env; } > out.txt")
    assert_nil secret_decision("{ env; { exec >&2; }; } > out.txt")
    # exec is matched as any word of a stage that holds a redirect, however it is reached.
    ["{ x+=1 exec >&2; env; } > out.txt", "{ a[0]=1 exec >&2; env; } > out.txt",
     "{ case a in a) exec >&2;; esac; env; } > out.txt", "{ {fd}>/dev/null exec >&2; env; } > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # The price: exec as a mere argument beside a redirect is refused too.
    assert_equal "deny", secret_decision("{ echo exec > /dev/null; env; } > out.txt")
    assert_nil secret_decision("{ echo exec; env; } > out.txt")
    assert_nil secret_decision("{ env; exec >&2; } > out.txt")
    assert_nil secret_decision("{ exec ls; env; } > out.txt")
    # The value of a format option is a format even when it is `--`.
    assert_equal "deny", secret_decision("docker inspect --format -- --format '{{.Config.Env}}' web")
    assert_equal "deny", secret_decision("docker inspect -f -- --format '{{.Config.Env}}' web")
    assert_nil secret_decision("docker inspect -f '{{.State.Status}}' -- web")
    # A NUL ends the value of a $'...' string.
    assert_equal "deny", secret_decision("$'env\\0x' -0")
    assert_equal "deny", secret_decision("$'cat\\x00rest' .env")
    assert_equal "deny", secret_decision("cat $'\\U00010000.env'")
    assert_equal "deny", secret_decision("cat $'x\\U0001F600'/.env")
    assert_equal "deny", secret_decision("$'e\\UFFFFFFFFnv'")
    assert_equal "deny", secret_decision("cat $'.e\\U80000000nv'")
    ["$'env\\c@x' -0", "$'env\\c x' -0", "$'env\\400x' -0", "$'env\\u0000x' -0", "$'env\\c\u0800junk' -0"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # <> on descriptor 1 is a redirect of stdout; >&01 is stdout onto itself.
    assert_equal "deny", secret_decision("cat .env > out.txt 1<> /dev/tty")
    assert_nil secret_decision("cat .env > out.txt <> /dev/tty")
    assert_nil secret_decision("env > /dev/null >&01")
    assert_equal "deny", secret_decision("env > /dev/null >&02")
    # Odd inputs are refused or read, never waved through.
    assert_equal "deny", secret_decision("echo $'a\\c\\'b'; env")
    assert_equal "deny", secret_decision("echo __group_#{'9' * 4301}__; env")
    assert_equal "deny", secret_decision("docker inspect --format '' web")
    assert_equal "deny", secret_decision("docker inspect --format='' web")
    assert_equal "deny", secret_decision("docker inspect -f '' web")
    # Commands that print a whole object need a hash or a count: `cut -d= -f1` passes lines without an "=".
    assert_equal "deny", secret_decision("docker inspect web | cut -d= -f1")
    assert_equal "deny", secret_decision("docker compose config | cut -d= -f1")
    assert_nil secret_decision("docker inspect web | wc -c")
    # After `--` docker reads names, not options, so this prints the whole of web.
    assert_equal "deny", secret_decision("docker inspect -- -f'{{.State.Status}}' web")
    assert_nil secret_decision("docker inspect -f '{{.State.Status}}' -- web")
    # In $'...' a backslash escapes a quote, so the comment after it is a comment and the next line a command.
    assert_equal "deny", secret_decision("echo $'a\\'' # '\\\ndocker inspect web")
    # An escaped $ does not start such a string.
    assert_equal "deny", secret_decision("echo \\$'a\\'; (env)")
    assert_nil secret_decision("echo \\$' (env)'")
  end

  def test_secret_hook_reads_commands_inside_subshells_and_groups
    skip "python3 missing" unless system("command -v python3 >/dev/null 2>&1")
    # The brackets hide nothing: the command inside is read like any other.
    ["(env)", "( printenv )", "{ env; }", "(cd dir && env)", "( (env) )", "{ { env; }; }", "(cat .env)",
     "(docker inspect web)", "(docker compose config)", "cd dir && (ls; env)", "if (env); then echo yes; fi",
     "! (env)", "true & (env)", "(env\n)", "{ env\n}", "( # a note )\n env )", "f() { env; }; f",
     "case $x in a) (env);; esac"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # A bracket does not cling to a redirect target or hide a terminal device.
    assert_equal "deny", secret_decision("(env > /dev/stdout)")
    assert_equal "deny", secret_decision("env > /dev/stdout")
    assert_equal "deny", secret_decision("(env | tee /dev/tty) > out.txt")
    # Where the group's output goes decides for the commands inside it.
    ["(env | wc -l)", "(env) | wc -l", "env | (wc -l)", "(env) > out.txt", "(env)>out.txt",
     "{ env; cat .env; } > out.txt", "{ env; cat .env; } | sha256sum", "( cat .env ) > /tmp/out",
     "(env > out.txt) | cat", "(env) 2>&1 | wc -l", "(grep -E '^(APP_ENV)=' .env)",
     "(docker inspect -f '{{.Config.Env}}' web) | sha256sum"].each do |command|
      assert_nil secret_decision(command), command
    end
    assert_equal "deny", secret_decision("env | (cat)")
    assert_equal "deny", secret_decision("env | { cat; tee /dev/tty; } > out.txt")
    assert_equal "deny", secret_decision("(docker inspect -f '{{.Config.Env}}' web) | cut -d= -f1")
    # Forms that put a group where a command is read: after a redirect, `time -p`, `function name`, a case pattern.
    ["> /dev/stdout (env)", "2>/dev/null { env; }", "time -p (env)", "function leak { env; }; leak",
     "case $x in (a) (env);; esac", "case $x in b) ls;; (a) (env);; esac", "f() (env); f"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # A command inside a group that writes to the terminal or to stderr has already printed, whatever the group does.
    ["(env > /dev/tty) > out.txt", "(env >&2) | wc -l", "{ cat .env 1>&2; } > out.txt"].each do |command|
      assert_equal "deny", secret_decision(command), command
    end
    # tee to the shell's own descriptors prints, whatever the group around it does.
    assert_equal "deny", secret_decision("{ true; env | tee /proc/$$/fd/2; } > out.txt")
    # Nesting too deep to follow is refused, not waved through.
    assert_equal "deny", secret_decision("{ " * 1100 + "true; " + "}; " * 1100 + "env")
    assert_equal "deny", secret_decision("( " * 60 + "ls" + " )" * 60)
    # Brackets that are not grouping are left alone: escaped, quoted, arrays, substitutions, find's {}.
    ["echo \\(env\\)", "echo '(env)'", "docker inspect web\\) > out.txt", "names=(a b); echo ${names[0]}",
     "echo $(date)", "find . -name '*.rb' -exec wc -l {} \\;", "(ls)", "{ ls; }"].each do |command|
      assert_nil secret_decision(command), command
    end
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
