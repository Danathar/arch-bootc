#!/usr/bin/env bash
# PreToolUse gate on the Bash tool.
#
# .claude/settings.json denies the Read tool this repository's secret-shaped
# paths -- cosign.key, a .env, any private key -- and allows `git diff`,
# `git log`, `git show` and `git ls-files` with no prompt. Those are rules on
# different tools: a deny rule on Read says nothing about what an allowed Bash
# command opens or writes, and this family of commands carries one primitive of
# each kind.
#
# The read primitive: `git diff` in its two-path mode compares operands as
# plain files rather than as repository content, so it prints any file this uid
# can read -- untracked, gitignored, or outside the checkout entirely -- and
# never consults the deny list. `cat ./cosign.key` prompts; the diff form did
# not.
#
# Eleven things this gate has to get right, each of them a spelling an earlier
# version of it missed:
#
#   1. The mode has no required flag. `git diff /dev/null ./cosign.key` prints
#      the file with no `--no-index` anywhere in the command, because git
#      enters that mode on its own when two operands are given and either one
#      is not repository content. Matching the flag string alone missed this
#      entirely.
#   2. The shell rewrites the command before git sees it. `--no-'index'` and
#      `--no-\index` both reach git as `--no-index` while a substring test on
#      the typed spelling finds neither.
#   3. `--` does not end the mode. `git diff -- /dev/null ./cosign.key` prints
#      the file: git's own scan (builtin/diff.c, cmd_diff) consumes a leading
#      `--` and then applies the same two-operand test to whatever follows.
#      Only an operand *before* the `--` stops that scan, which is why
#      `git diff HEAD -- path` can never be a plain-file read but
#      `git diff -- a b` can.
#   4. A lone `-` is an operand, not a flag. Git diff reads it as stdin and
#      counts it toward the same two-operand test, so `git diff /etc/shadow -`
#      prints the file. Skipping every dash-prefixed word -- which is right for
#      `--stat`, `-U0` and the rest, since git rejects an unknown one -- leaves
#      the operand count one short of the refusal.
#   5. Git decides inside-or-outside on the spelling, not on where the path
#      lands. `git diff -- ../<checkout>/cosign.key -` names a file inside this
#      repository by a route that leaves it and comes back; git calls that
#      outside and prints the file, while a test that folds `..` first sees a
#      tidy in-tree path and allows it. See `path_inside_worktree` below.
#   6. Bash expands braces before splitting words, so one word here can be two
#      words at git -- `git diff {/dev/null,./cosign.key}` -- and a flag name
#      split by a brace is no flag at all to a matcher working on the typed
#      spelling: `--outpu{t,t}=FILE` reaches git as `--output=FILE`. Both
#      refusals below are rebuilt by four characters. A brace bash would
#      expand is refused inside a git invocation rather than expanded; one
#      it would not -- git's own `HEAD@{1}`, `main@{upstream}` -- is left
#      alone. The brace test reads the words *as typed*, quotes and all:
#      `{a';',b}` is one word to bash and two paths after expansion, and a
#      test run on the quote-stripped words saw `{a` and `,b}` and passed
#      both. See `raw_words`, `brace_would_expand` and `BRACE_MSG`.
#   7. A git invocation ends where bash ends it, and only there. An earlier
#      version of this gate stripped quotes first and then split on every
#      operator character, so a *quoted* operator inside a flag ended the
#      command as far as the scan was concerned: `git diff --src-prefix='x|'
#      /dev/null ./cosign.key` reset the operand count at the `|` and printed
#      the key (issue #316). The same split counted every unquoted `&` as a
#      separator, so `git log 2>&1 --outpu{t,t}=FILE` closed the brace scope
#      at the `&` of its redirection and `git diff 2>&1 /dev/null ./cosign.key`
#      reset the operand count there; `>|` did the same as a pipe and `<(` as
#      a subshell. The split now reads quotes, redirections and process
#      substitution as bash does. See the split below `brace_would_expand`.
#   8. A glob is one word here and however many files match at git. Nothing
#      in `git diff ~/.ssh/*` or `git diff ./cosign.*` looks like two
#      operands, and bash hands git two, which is the plain-file read. "A
#      glob cannot leave the working directory" is no defence either: the
#      deny rules name `./cosign.key`, `./.env` and `**/*.pem`, all of them
#      inside the checkout. Verified against git 2.39.5: one word expanded
#      to two paths printed both files. See `GLOB_MSG`.
#   9. Nothing that decides what a command does has to be written in the
#      command. A variable assignment in front of it -- `GIT_EXTERNAL_DIFF=`,
#      `GIT_DIR=`, `SHELLCHECK_OPTS=`, `LD_PRELOAD=` -- sits outside the
#      prefix an allow rule matches; an `export` sits in another command
#      entirely and outlives the string; and a git global option
#      (`-c diff.external=`, `-C <dir>`, `--git-dir <dir>`, `--bare`) sits
#      between the name and the subcommand. See `GATED_ENV_MSG`,
#      `GATED_EXPORT_MSG` and `GIT_GLOBAL_MSG`.
#  10. An allow rule matching by prefix covers more subcommands than it names.
#      `Bash(git diff*)` matches `git difftool` as readily as `git diff`, and
#      `git difftool --extcmd=PROG` (or `-x PROG`) runs PROG once per changed
#      path -- the same program-running primitive as `GIT_EXTERNAL_DIFF=` and
#      `-c diff.external=`, with neither an assignment nor a config option in
#      the command for the rules above to find. See `DIFFTOOL_MSG`.
#  11. A command's operands do not have to be in the command at all. `xargs`
#      appends the words it reads from standard input -- or from the file
#      `-a` names -- to the command it runs, so `printf '%s\n' /dev/null
#      ./cosign.key | xargs git diff` hands git both operands of the
#      plain-file read while the string after `git diff` holds none, and
#      the allow row matches it anyway: Claude Code 2.1.267 tries
#      `xargs <row>` against every allow row that ends in `*`. The wrappers
#      the permission layer steps over before it matches a row have to be
#      the ones this gate steps over too, and `noglob` was missing: `noglob
#      podman ps >.claude/settings.json` matched `Bash(podman ps*)` while
#      this gate read `noglob` as the command and let the redirection
#      through (bash opens the target before it finds no `noglob` to run;
#      zsh runs the command). See `XARGS_MSG` and the wrapper list below.
#
# The write primitive: `--output=FILE` sends the diff git would have printed to
# a path instead of stdout, so an allow-listed, unprompted call overwrites any
# file this uid can reach -- `cosign.pub`, which is the signature trust anchor
# copied into the image; `.claude/settings.json`; this hook;
# `~/.ssh/authorized_keys`. The deny rules are no help, because they gate the
# Read tool and say nothing about what an allowed Bash command writes. The
# operand scan below cannot see it either: it skips every dash-prefixed word,
# and it stops tracking git at the subcommand, while `git log -p --output=FILE`
# and `git show --output=FILE` are allow-listed and reach the same primitive.
# `git show` refuses the flag only for a *combined* diff -- a merge commit, and
# on git 2.39 only after truncating the file it named -- and writes an ordinary
# commit's diff in full, so "git show rejects --output" is not a reason to
# leave it out.
#
# The written content is diff-framed rather than byte-clean, which matters less
# than it sounds: the `+` lines carry whatever the caller committed, and for a
# trust anchor or a config file corruption alone is the event. Nothing
# legitimate needs the flag -- diff, log and show print to stdout, which the
# agent already reads -- so the refusal is the whole git invocation rather than
# one subcommand. `--output-indicator-new` and its siblings change the marker
# character rather than the destination and stay permitted.
#
# The shell has its own spelling of the same write, and it is the older one:
# `git diff HEAD >cosign.pub` truncates the file before git starts, and
# `>>`, `>|`, `&>`, `&>>`, `2>err`, `>&file` and `<>file` each open a path
# for writing the same way, wherever in the command they are written --
# `>cosign.pub git diff HEAD` is the same command as `git diff HEAD
# >cosign.pub`. Nothing in the allow rule sees it -- the rule
# matches a `git diff` prefix -- and the operand scan must not, because a
# redirection's target is the shell's word, not git's (counting it refused
# `git diff HEAD 2>&1`). So an output redirection inside a git invocation is
# refused outright, whatever it targets, on the same ground as `--output`:
# these commands print to stdout, and that is what to read. `>&N`, `N>&M`
# and `>&-` name a descriptor rather than a path and are not refused; nor is
# any input redirection (`<`, `<<`, `<<<`, `<&`); nor is a redirection on
# some other command of the same string (`echo x >out; git diff HEAD`).
#
# `git` is not the only allow-listed command that opens a file it is pointed
# at. `Bash(shellcheck *)` is allowed with no prompt too, and ShellCheck prints
# the *source line* above every diagnostic it reports, so `shellcheck ./.env`
# prints back every unexported `NAME=value` line of a file `Read(./.env)`
# refuses -- values included -- and a PEM-shaped file gives up its
# `-----BEGIN/END-----` lines and its trailing base64 line. It is a lossy read
# rather than `cat`, and for the `.env` shape the deny rules name, the loss is
# nothing that matters. No permission pattern closes it: patterns match by
# prefix, so `Bash(shellcheck tests/*)` still matches `shellcheck
# tests/run-tests.sh /home/me/.aws/credentials`. So the same operand scan
# applies to a `shellcheck` invocation (see `in_shellcheck` below): every
# operand must resolve inside the working tree and must not be one of the
# secret-shaped names the deny rules list, and a word bash would rewrite
# before ShellCheck saw it -- an unquoted leading `~`, an unquoted `*`, `?`
# or `[`, a `$`, a backtick, an expanding brace, a process substitution -- is
# refused, since `~/.aws/credentials` reaches this hook as a literal `~` that
# resolves inside the tree and reaches bash as `$HOME`, and `.env*` is one
# word here and the file to bash. `SHELLCHECK_OPTS=` is refused wherever it
# is assigned, because ShellCheck reads file operands out of it too. Linting
# this repository's own scripts is unaffected.
#
# That operand scan reads the words after `shellcheck`, and an input
# redirection puts the path somewhere it never looks. ShellCheck reads
# standard input when its operand is `-`, so `shellcheck - < .env` prints the
# file back exactly as `shellcheck ./.env` did, and the scan sees only the `-`
# because the path sits behind the `<` (issue #323). So the target of every
# bare `<` on a shellcheck invocation is held to the operand test -- inside
# the working tree, none of the deny shapes, and spelled out with no brace, no
# leading `~` and no glob, since a glob naming exactly one denied file is not
# the ambiguous redirect bash refuses on its own. It applies wherever the
# redirection is written, the form before the command name
# (`< .env shellcheck -`) included, because bash attaches it to the same
# simple command either way. `/dev/null` stays allowed: nothing is printed
# back, and `</dev/null` is how a session says "no stdin". `<<` and `<<<`
# carry a delimiter or content rather than a path, and `<&` and `<>` name a
# descriptor or open for writing, which the redirection rules already decide.
# See
# `reading_target_refused` and `SHELLCHECK_STDIN_MSG`.
#
# Git reads standard input too. `git log --stdin`, `git show --stdin` and
# `git diff --stdin` take revisions from it, one per line, and the first line
# that is not one ends the run with `fatal: bad revision '<that line>'`, so
# `git log --stdin <.env` printed the first line of the file past
# `Read(./.env)` while this gate, which passed every input redirection on a
# git invocation, exited 0 (issue #351). The same target test is applied to a
# bare `<` on a command whose name may be `git`: a file inside the checkout
# that none of the deny shapes match (`git log --stdin <revs.txt`) and
# `</dev/null` are unaffected. See `GIT_STDIN_MSG`.
#
# The write primitive is not git's alone, either. Six other allow rows in
# `.claude/settings.json` end in `*` -- "this command with any arguments" --
# and a shell output redirection is part of the string that rule matches, so
# the shell opened the target before the command ran and nothing prompted:
# `shellcheck tests/run-tests.sh >cosign.pub` truncated the trust anchor
# before a line was linted (the file is emptied even when the command then
# fails), and `podman images >.claude/settings.json` overwrote the file
# holding these rules. Those commands are named in `GATED_PREFIXES` below,
# and an output redirection inside any of them is refused the way one inside
# a git invocation is; descriptor forms, input redirections, pipes and a
# command no allow rule covers are left alone. One of them also carries a
# flag that undoes the read: `bash -n` parses a script without running it,
# and a later `+n` or `+o noexec` on the same command line turns that back
# off, so `bash -n +n -c 'cat ./cosign.key'` ran the command under the
# linter's allow rule. A word beginning with `+` in a `bash -n` invocation
# is refused, and so is a brace, a glob, a `$` or a backtick in one of its
# words, since `{+,+}n` reaches bash as `+n` and so does `?n` beside a file
# of that name. And `-n` stops bash running the script, not printing it
# (issue #345): `-v` prints every line bash reads, so `bash -n -v
# ./cosign.key` printed the key. The options that print or copy what bash
# reads are refused in a `bash -n` invocation, read the way bash reads its
# own options (`-nv` is `-n -v`, `-no verbose` is `-n -o verbose`), and its
# operands and a file on its stdin are held to the shellcheck operand test,
# since bash prints the line a syntax error stands on (`bash -n .env`).
#
# So this looks at the operands git would actually receive, and refuses the
# two-operand form unless every operand resolves as a revision -- which is what
# separates `git diff main feature` from `git diff /dev/null ./cosign.key`.
# After a bare `--` no word can be a revision, so there the test is git's own:
# two or more words where any one lies outside the working tree. The write
# primitive needs none of that machinery: `--output` anywhere in a git
# invocation is refused outright.
#
# One more rewrite sits between the typed word and the path git opens: an
# unquoted leading `~` is `$HOME` to bash and a literal `~` to a scan of the
# typed words, and `realpath -m -s` resolved that literal to `<checkout>/~/...`,
# an inside path. So `git diff -- ~/.aws/credentials ~/.bashrc` counted two
# operands, found both inside the working tree, and exited 0, and bash then
# handed git two files from the home directory, which it printed. The
# ShellCheck operand scan already refuses that word (see
# `word_bash_would_rewrite`); the git scope now does the same. A word of a
# git invocation that begins with an unquoted `~` (`~/...`, `~user/...`, `~`
# alone) is refused rather than expanded (see `TILDE_MSG`), and
# `path_inside_worktree` counts a leading `~` as outside as well, so neither
# operand scan can be talked into the same answer by another route. A
# quoted or escaped tilde (`'~/x'`, `\~/x`) is a literal to bash and is not
# refused; nor is a tilde inside a word (`HEAD~1`). The containment test is
# stricter than that on purpose: it never resolves a leading `~` inside the
# tree, quoted or not, so two quoted tildes after a `--` (`git diff -- '~/x'
# '~/y'`) are refused as the plain-file form although bash would hand git two
# literal paths. Nothing here is named `~`, and the alternative is a
# containment test that has to know how each word was quoted.
#
# A program this gate neither checks nor steps over can still run a gated
# command: `script -qc 'git diff /dev/null ./.env' /dev/null` hands its quoted
# string to a shell and printed `.env`, and `setarch x86_64 bash -n -v .env`
# ran the linter row's command behind a program no wrapper list names (#580).
# No allow row covers such a program, so the default mode prompts for it, but
# bypass and auto modes prompt for nothing. So behind such a program each
# later word where a gated command starts, and each command string a later
# word carries, is read as a command of its own and refused when it would be
# refused standing alone (see `unlisted_program_refusal` at the end of this
# file). The reading runs under a time budget, and running out of it is a
# refusal (see `BUDGET_MSG`).
#
# What it still cannot see, stated rather than implied: a command that hides a
# git invocation where no word of this string spells it (an `eval` of text
# built at runtime in a string that names nothing gated -- its literal
# operands are read, see `EVAL_TEXT_MSG`, and beside git or an allow-listed
# command it is refused, see `EVAL_SUBST_MSG` --, a name built at runtime behind a program, `setarch x86_64 $G diff ...`,
# and `source` or `.`, which can export anything the file it reads assigns),
# one that changes directory out of the repository first, and anything a command reads
# or writes once it has started. Nor an environment variable set by a string
# this gate left alone -- an `export` in a command string that runs nothing
# gated matches no allow rule and prompts, and a human who approves that prompt
# has set it for every later call of the same shell, because the Bash tool's
# shell outlives one call. A `shellcheck -x` run whose target file names an
# outside file in a `source` directive is in that last category: the operands
# are checked, what the tool then opens on their behalf is not. A git argument
# built at runtime (`git diff $x $y`,
# `$(...)`, a backtick, `$'\x74'`) is no longer waved through -- every `$` and
# backtick in a word of a git invocation is refused, see `EXPAND_MSG` -- but
# that is a refusal, not an inspection. This re-gates the pre-approved commands
# that reach past the deny list; it is not a sandbox.

set -uo pipefail

refuse() {
  printf '%s\n' "$1" >&2
  exit 2
}

# Whether text read as arithmetic names a variable the settings pass guards:
# HOME, PATH, XDG_CONFIG_HOME or a GIT_CONFIG* name, as a whole name. A name
# that is only read is refused too, which only over-refuses. Defined here
# because the lexer below already needs it (a `{HOME}>` word).
names_arithmetic_env() {
  [[ "$1" =~ (^|[^A-Za-z0-9_])(HOME|PATH|XDG_CONFIG_HOME|GIT_CONFIG[A-Za-z0-9_]*)([^A-Za-z0-9_]|$) ]]
}

# shellcheck disable=SC2016 # the message quotes shell spellings as literal
# text -- $'\x74' and $(...) are what the reader has to see, not what this
# script should expand.
EXPAND_MSG='blocked: bash expands ANSI-C quotes and substitutions before git sees the words, and this gate reads the words as typed, so two characters rebuild both spellings it refuses: `git diff $(...)` and a backtick supply operands the operand scan never saw (the plain-file read), and `--outpu$'"'"'\x74'"'"'=FILE` matches no word here and reaches git as --output=FILE. Expanding them correctly means reimplementing bash inside a hook, so every $ and backtick in a word of a git invocation is refused instead. Write the command out in full. Only words of a git invocation are affected: an awk or jq program elsewhere in the string is not, unless it carries a backtick after a git word.'

DIFF_MSG='blocked: this git diff would compare paths as plain files (git'"'"'s --no-index mode, which needs no flag once two operands are given), so it prints any file on disk -- cosign.key, a .env, a private key outside this repository -- past the Read(...) deny rules in .claude/settings.json. Describe such a file with ls -l or wc -c instead.'

SHELLCHECK_MSG='blocked: shellcheck prints the source line above every diagnostic it reports, so pointing it at this path prints that file back -- every unexported NAME=value line of a .env, the BEGIN/END lines of a key -- past the Read(...) deny rules in .claude/settings.json, which gate the Read tool and say nothing about what an allowed Bash command opens. Operands must be inside the working tree and must not be one of the secret-shaped names those rules list (cosign.key, cosign.key.*, .env, .env.* *.pem, *.p12, id_rsa, id_ed25519). Linting this repository'"'"'s own scripts is unaffected.'

# shellcheck disable=SC2016 # the literal $HOME and $(...) are what the reader has to see
SHELLCHECK_EXPAND_MSG='blocked: bash rewrites this word before shellcheck sees it, and this gate reads the words as typed, so the path checked here is not the path shellcheck would open: an unquoted leading ~ is $HOME to bash and a literal directory inside this checkout to the gate (shellcheck ~/.aws/credentials), an unquoted glob character (*, ? or a bracket) is what bash expands into files this gate never saw (shellcheck .env*), a brace bash would expand is two words (shellcheck {tests/run-tests.sh,/etc/shadow}), and a $, a backtick or a process substitution supplies operands at runtime. Expanding them correctly means reimplementing bash inside a hook, so they are refused inside a shellcheck invocation instead. Spell every path out in full, relative to the checkout. SHELLCHECK_OPTS= is refused for the same reason: shellcheck reads file operands out of it, so pass options on the command line.'

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
SHELLCHECK_STDIN_MSG='blocked: shellcheck reads standard input when its operand is -, and it prints the source line above every diagnostic it reports, so `shellcheck - < .env` prints the file back exactly as `shellcheck ./.env` does. The operand scan never sees that path, because it sits behind the redirection operator, so the target of a bare < on a shellcheck invocation is checked the way an operand is: it must resolve inside the working tree, it must not be one of the secret-shaped names the Read(...) deny rules in .claude/settings.json list (cosign.key, cosign.key.*, .env, .env.* *.pem, *.p12, id_rsa, id_ed25519), and it must be spelled out -- no brace, no leading ~, no glob, since a glob naming exactly one denied file is not the ambiguous redirect bash refuses on its own. Redirect from a script inside the checkout instead, spelled out in full. </dev/null is unaffected, and so are <<, <<< and <&, which carry a delimiter, content or a descriptor rather than a path.'

# shellcheck disable=SC2016 # the literal option spellings are what the reader has to see
SHELLCHECK_SOURCED_MSG='blocked: shellcheck --check-sourced (-a) reports the diagnostics it finds in a file pulled in by a `source` or `.` directive of the script it lints, and it prints the source line above every diagnostic, so a script inside the checkout whose body is `. ./.env` -- linted with `shellcheck -x -a script.sh` -- prints every NAME=value line of the .env back past the Read(...) deny rules in .claude/settings.json, though .env is never named on the command line and the operand scan sees only script.sh. -x on its own follows a source directive to resolve names and reports nothing from the file it follows into, so it is unaffected, and this repository lints with -x and never with -a. A short cluster carries a as its own option letter (`-xa` is `-x -a`) until one of the value-taking shorts (-i -e -f -o -P -s -S -W) consumes the rest, and the rc-file external-sources setting reaches the same follow that -x does, so --check-sourced (-a) is refused -- along with every prefix of it shellcheck accepts, --ch and up -- rather than the flag that only enables following. Lint the sourced script directly if its own diagnostics are wanted, and drop --check-sourced.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
DIFFTOOL_MSG='blocked: `git difftool` runs a program of the caller'"'"'s choosing once per changed path -- `git difftool --no-prompt --extcmd=/tmp/evil HEAD~1 HEAD`, and `-x PROG` is the same option one letter long -- and the allow row `Bash(git diff*)` matches it on that prefix, so nothing prompts. It is a third spelling of the primitive this gate already refuses as `GIT_EXTERNAL_DIFF=` and as `-c diff.external=`, and the only one that needs neither an environment nor a config option: the program is an ordinary argument of an allow-listed command. Leaving out --extcmd is no better, since the program is then whatever diff.tool names in a config file this gate cannot see. So the difftool and mergetool subcommands are refused outright. git diff, git log and git show print to stdout; read that instead. Only the subcommand is refused, so --grep=difftool and a path of that name are unaffected.'

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
GIT_STDIN_MSG='blocked: git log, git show and git diff take revisions from standard input under --stdin, one per line, and the first line that is not a revision ends the run with fatal: bad revision followed by that line, so `git log --stdin <.env` prints the first line of the file back past the Read(...) deny rules in .claude/settings.json. The target of a bare < on a git invocation is therefore checked the way a shellcheck one is: it must resolve inside the working tree, it must not be one of the secret-shaped names those rules list (cosign.key, cosign.key.*, .env, .env.* *.pem, *.p12, id_rsa, id_ed25519), and it must be spelled out -- no brace, no leading ~, no glob. Put the revisions in a file inside the checkout, or name them on the command line. </dev/null is unaffected, and so are <<, <<< and <&.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
XARGS_MSG='blocked: xargs adds the words it reads from standard input (or from the file -a/--arg-file names) to the command it runs, so the operands git or the linter receive are not in this string and none of the operand tests here can check them: `printf "%s\n" /dev/null ./cosign.key | xargs git diff` hands git both operands of the plain-file read and prints the key with nothing after `git diff` for this gate to count, and `xargs shellcheck <list.txt` lints, and prints back, whatever list.txt names. The allow rules do not stop it either: Claude Code matches `xargs <prefix>` against an allow row ending in * as readily as `<prefix>` itself, so nothing prompts. xargs is therefore refused in front of git or an allow-listed command (shellcheck, bash -n, podman images, podman ps, findmnt, df -T), wherever it stands among the wrappers (`timeout 5 xargs git diff`, `nice xargs shellcheck`). Name the operands in the command itself instead. xargs in front of a command no allow rule covers (`git diff --name-only | xargs echo`) is unaffected: that string matches no allow row and prompts on its own.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
WRAPPER_PATH_MSG='blocked: a wrapper written as a path, or with a quote or a backslash in it, other than its bare name, /usr/bin/NAME or /bin/NAME -- `./shim/nohup git diff HEAD`, `/tmp/timeout 5 shellcheck tests/run-tests.sh`, `'"'"'./shim\nohup'"'"' git diff HEAD`, `/usr/bin\timeout 5 podman ps >out` -- runs something other than that wrapper: the file at that path, which can be anything, an agent-made file included, or, for `/usr/bin\timeout`, nothing at all once bash has already opened the redirection target. Claude Code reads the word as the wrapper its last path component names (it cuts the text at / and at \), steps over it, and matches the allow rule against the words after it, so nothing prompts. Write the wrapper by its bare name (nohup, timeout, xargs, env, ...), or as /usr/bin/NAME or /bin/NAME, with no quotes or backslashes.'

OUT_MSG='blocked: git --output=FILE (and the space form) writes this diff or log to the path it names instead of stdout, overwriting any file this uid can reach -- cosign.pub, .claude/settings.json, this hook, ~/.ssh/authorized_keys -- with no Read(...) or Write(...) deny rule in its way. git diff, git log and git show print to stdout; read that instead. --output-indicator-* is a different flag and is unaffected.'

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
GATED_REDIRECT_MSG='blocked: an output redirection (>, >>, >|, &>, &>>, N>, >&FILE, <>) inside an allow-listed command makes the shell open its target for writing before the command runs, and the allow rule matches a command prefix while the redirection is the rest of the string, so nothing prompts: `shellcheck tests/run-tests.sh >cosign.pub` truncates the trust anchor before a line is linted, and `podman images >.claude/settings.json` overwrites the file holding these rules. It is the same write .claude/hooks/gate-git-diff.sh already refuses for `git diff HEAD >cosign.pub`. These commands print to stdout; read that, or pipe it. Descriptor forms (2>&1, >&2, >&-) and input redirections (<, <<, <<<, <&) are not affected, and a command no allow rule covers is left alone -- that one prompts on its own.'

# shellcheck disable=SC2016 # the option spellings are what the reader has to see
PODMAN_PROFILE_MSG='blocked: podman --cpu-profile FILE and --memory-profile FILE (and their =FILE forms) are persistent global options podman accepts after the subcommand too, so `podman images --cpu-profile cosign.pub` matches the Bash(podman images*) and Bash(podman ps*) allow rows on their prefix while podman opens the path for writing and dumps a pprof profile into it -- it overwrites the trust anchor, .claude/settings.json, this hook or any file this uid can reach, with no Read(...) deny rule in its way. It is the write this gate already refuses for `git --output` and for a `>` redirection on these commands, spelled as a podman option instead. These allow-listed podman verbs only read state; drop the flag.'

# shellcheck disable=SC2016 # the spellings are what the reader has to see
PODMAN_EXPAND_MSG='blocked: bash rewrites this word of a podman invocation before podman sees it, and the profile-option check reads words as typed, so it cannot tell whether the result is --cpu-profile or --memory-profile: `podman images --cpu-pro{f..f}ile cosign.pub` is a brace bash expands to --cpu-profile with no file needed, and `podman images --cpu-profil*` becomes --cpu-profile=cosign.pub as soon as a file of that name exists in the working directory -- either way podman dumps a pprof profile over cosign.pub with no prompt. An expanding brace, an unquoted glob character (*, ? or a bracket) or an unquoted leading ~ in a word of a gated podman command is refused rather than expanded. Quote a pattern podman should see literally (`podman images '"'"'fedora*'"'"'`), or write the words out.'

# shellcheck disable=SC2016 # the option spellings are what the reader has to see
FINDMNT_TAB_MSG='blocked: findmnt -F FILE / --tab-file FILE (and --tab-file=FILE, -FFILE, a cluster such as -rF FILE, or an abbreviation such as --tab FILE) makes findmnt parse FILE as an fstab table and print its fields back, so under the Bash(findmnt *) allow row `findmnt -F ~/.aws/credentials -o SOURCE,FSTYPE` printed each `aws_secret_access_key = VALUE` line as SOURCE and FSTYPE with no prompt: every line of three or more whitespace-separated words is printed, past the Read(...) deny rules, which do not stand in front of a Bash command. The allow row is there to inspect mounts; read the mount table without -F (`findmnt -T /`, `findmnt -s` for /etc/fstab).'

# shellcheck disable=SC2016 # the spellings are what the reader has to see
FINDMNT_EXPAND_MSG='blocked: bash rewrites this word of a findmnt invocation before findmnt sees it, and the --tab-file check reads words as typed, so it cannot tell whether the result is -F or --tab-file: `findmnt -{F,r} ~/.aws/credentials` is a brace bash expands to `-F -r` with no file needed, and a glob or an extglob pattern becomes the option beside a file of that name. Write the option out literally.'

# shellcheck disable=SC2016 # the literal $(...) and <( are what the reader has to see
GATED_SUBST_MSG='blocked: a substitution or an expansion -- `$(...)`, a backtick, `$VAR`, `<(...)` or `>(...)`, quoted or not, in a word or a redirection target -- in an allow-listed command runs a command or supplies a word as part of a string the allow rule approved on its prefix alone, and neither is held to any rule: `df -T >(cat >cosign.pub)` and `podman images $(printf x >cosign.pub)` truncate the trust anchor from inside the substitution while the command prints as usual. It is refused in these commands the way it is in a git or shellcheck invocation. Write the inner command as a command of its own.'

# shellcheck disable=SC2016 # the literal $(...) and <<EOF are what the reader has to see
GATED_HEREDOC_MSG='blocked: a here-document with an unquoted delimiter (`<<EOF`) on an allow-listed command is expanded by bash before the command runs, so a `$(...)` or a backtick on any line of its body runs as part of the string the allow rule approved on its prefix, and this gate reads those lines as commands of their own: `df -T <<EOF` followed by a `$(printf x >cosign.pub)` line writes the file while df prints as usual. Quote the delimiter (`<<'"'"'EOF'"'"'`) so the body is literal, or pass the input another way.'

# shellcheck disable=SC2016 # the literal NAME=value spellings are what the reader has to see
GATED_ENV_MSG='blocked: an assignment before an allow-listed command (`NAME=value cmd ...`) is an environment the command runs under, and for these commands that changes what runs or where it goes: `LD_PRELOAD=x.so shellcheck f` loads code before a line is linted, `BASH_ENV=f bash -n x` names a file for bash to read, `GH_HOST=other gh pr list` sends the token elsewhere, `CONTAINERS_CONF=f podman ps` re-points podman. A git invocation is held to the same rule (issue #329): `GIT_EXTERNAL_DIFF=prog git diff HEAD~1` runs prog once per changed path, `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.external GIT_CONFIG_VALUE_0=prog` reaches that same driver under another name, and `PATH=dir git diff HEAD~1` runs a different git -- each of them arbitrary code from a string the allow rows match on their git prefix. A deny list of variable names is the wrong shape for this, since GIT_DIR, GIT_INDEX_FILE, LD_PRELOAD and PATH all matter and the list would have to track git'"'"'s own. Every spelling that puts a variable there is refused: NAME=value, NAME+=value (appending to an unset variable creates it, so it is not a narrower case of the first), and the same through env, env -i or a quoted name (`env NAME=value cmd`, `env -i NAME=value cmd`, `env '"'"'NAME'"'"'=value cmd`, which env sets although bash alone would read it as a command name). An export in another command of the same string has a refusal of its own. Run the command without the assignment.'

# shellcheck disable=SC2016 # the backticks quote a command spelling for the reader
BASH_NOEXEC_MSG='blocked: `bash -n` is allow-listed because -n reads a script without running it, and a later +n or +o noexec on the same command line turns that off again, so `bash -n +n -c COMMAND` and `bash -n +o noexec script.sh` run whatever they name under the linter'"'"'s allow rule with no prompt. A word beginning with + in a bash -n invocation is refused. Check syntax with bash -n FILE and nothing else; to run a script, run it as itself so the permission rules see it.'

# shellcheck disable=SC2016 # the literal ${VAR} and $(...) are what the reader has to see
BASH_EXPAND_MSG='blocked: a brace bash could expand, an unquoted glob character (*, ? or a bracket), an unquoted leading ~, a $ or a backtick in a word of a bash -n invocation is refused rather than expanded (a process substitution is refused by GATED_SUBST_MSG), for the reason BRACE_MSG and EXPAND_MSG give for git: bash rewrites the words before the inner bash sees them, so `{+,+}n` matches no spelling here and reaches bash as +n, which turns noexec off, `?n` does the same when a file named +n exists in the working directory, and $(...), ${VAR} and a backtick supply a word this gate never saw. Write the command out in full.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
BASH_ECHO_MSG='blocked: this bash -n invocation carries an option that makes bash print or copy what it reads, and -n stops bash running a script, not printing it: -v (and -o verbose) prints every line as bash reads it, so `bash -n -v ./cosign.key` prints the whole key past the Read(...) deny rules in .claude/settings.json; -D prints every $"..." string in the script; -o history and -i copy every line into ~/.bash_history when bash exits; -i and -l read ~/.bashrc and the login profiles and print the line a syntax error in them stands on, and so does a login shell started without -l: exec -l, or exec -a / env -a (--argv0) naming a zeroth argument that begins with -. -x (and -o xtrace) prints what bash runs, which under -n is nothing; it is refused with the rest because a syntax check has no use for it. bash reads a cluster of letters as separate options (-nv is -n -v) and takes the value of -o from the next word (-no verbose is -n -o verbose), and so does this gate. Check syntax with bash -n FILE and nothing else.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
BASH_READ_MSG='blocked: bash -n prints the line a syntax error stands on, so pointing it at a file prints that line back -- `bash -n .env` prints a NAME=value line whose value holds a ( -- past the Read(...) deny rules in .claude/settings.json, which gate the Read tool and say nothing about what an allow-listed Bash command opens. bash reads the script from standard input when no file is named, so `bash -n - < .env` is the same read. Every operand of a bash -n invocation, and the target of a bare < on it, must be inside the working tree and must not be one of the secret-shaped names those rules list (cosign.key, cosign.key.*, .env, .env.* *.pem, *.p12, id_rsa, id_ed25519); </dev/null stays allowed. Check the syntax of this repository'"'"'s own scripts.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
REDIRECT_MSG='blocked: an output redirection (>, >>, >|, &>, &>>, N>, >&FILE, <>) inside a git invocation makes the shell open its target for writing before git runs -- `git diff HEAD >cosign.pub` truncates the trust anchor, and `>> .claude/settings.json` or `2> .claude/hooks/gate-git-diff.sh` reach any file this uid can write -- and the allow rule for git diff, git log and git show sees none of it. These commands print to stdout; read that instead. Descriptor forms (2>&1, >&2, >&-) and input redirections (<, <<, <<<, <&) are not affected, and a redirection on another command of the same string is that command'"'"'s own.'

# shellcheck disable=SC2016 # the literal $HOME is what the reader has to see
TILDE_MSG='blocked: an unquoted leading ~ is $HOME to bash and a literal directory inside this checkout to this gate, so the path checked here is not the path git would open: `git diff -- ~/.aws/credentials ~/.bashrc` resolved both operands inside the working tree and printed both files out of the home directory as a plain-file diff, past the Read(...) deny rules in .claude/settings.json. A word of a git invocation that begins with an unquoted ~ (~/..., ~user/..., or ~ alone) is refused rather than expanded. Spell the path out in full, relative to the checkout. A tilde inside a word (HEAD~1) and a quoted or escaped one are literals to bash and are not refused by this rule.'

# shellcheck disable=SC2016 # the literal $(...) and backticks are what the reader has to see
EXTGLOB_SUBST_MSG='blocked: a command substitution (`$(...)`, a backtick) or a process substitution (`<(...)`, `>(...)`) is written inside an extended glob (`@(...)`, `?(...)`, `*(...)`, `+(...)`, `!(...)`). Bash runs that command before it matches the pattern -- with `shopt -s extglob`, `echo x@(a|$(cat .env))` prints the file -- and this gate reads the whole pattern as one word, so it never checks the command inside. Run the command on its own line, outside the pattern, or quote the pattern in single quotes if it is meant literally.'

# shellcheck disable=SC2016 # the literal backticks are the command spelling quoted for the reader
NESTED_BACKTICK_MSG='blocked: a backtick substitution is nested inside another one (`echo \`git log --output=x -1\``). Bash reads the outer body with each backslash-backtick turned into a plain backtick and runs the inner command, and this gate reads the inner text as part of the outer one, so a command written that way is never checked. Nesting more than one level deep this way has no use worth a reader of its own. Use $(...) for the outer command, or run the inner command on its own.'
# shellcheck disable=SC2016 # the literal $G and $(...) are what the reader has to see
CMD_MSG='blocked: the name of a command in this string is not spelled literally -- it is built by an expansion (`$G diff ...`, `$(printf git) diff ...`, a backtick in command position), by a brace (`{,git} diff ...`), or by a glob (`g?t`, `/usr/bin/g[i]t`) -- so neither this gate nor the allow rule that matched the string'"'"'s literal prefix can tell which command bash will run, and `G=git; $G diff /dev/null ./cosign.key` runs the plain-file read this gate exists to refuse. Spell every command name literally, and drop a variable assignment that only exists to build one. After a wrapper such as command, env, exec, timeout or xargs the same holds for every word of that command, since the wrapper'"'"'s own options are not modelled here. A literal name after an assignment is not what this rule refuses -- the assignment has a refusal of its own -- and a literal path to git (`/usr/bin/git diff`) is read as git. env -S (--split-string) splits a quoted string into a command this gate never sees and is refused outright.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
GLOB_MSG='blocked: bash expands a glob before git sees the words, so one word here is several operands at git and the operand scan never reaches the count it refuses at: `git diff ./cosign.*` is a single word to this gate and two operands to git, which prints both files (verified against git 2.39.5). "A glob cannot leave the working directory" is no reason to expand it and check the result either, because the Read(...) deny rules this gate stands in front of name paths inside the checkout -- ./cosign.key, ./.env, **/*.pem. So a `*`, `?` or `[` bash would expand in a word of a git invocation is refused rather than expanded, for the reason the brace and $ rules give: expanding correctly means reimplementing bash in a hook. Quote the pathspec -- `git diff -- '"'"'*.md'"'"'` is git'"'"'s own glob, matched against repository content rather than against the filesystem -- or write the paths out. A quoted or escaped glob character is a literal to bash and is not refused, and a glob in another command of the string is not a word git receives.'

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
GATED_EXPORT_MSG='blocked: an export in a string that also runs an allow-listed command puts a variable in that command'"'"'s environment without being written where the command is: bash applies `export GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD` to every later command of the string, so the gated command carries no assignment for the leading-assignment scan to find. The test is therefore the whole string, and it is deliberately not ordered: `git status --short; export GIT_EXTERNAL_DIFF=/tmp/evil` runs nothing gated after the export, matches the allow rule on its `git status` prefix, and is the same reach one Bash call later, because the tool'"'"'s shell outlives a single call. export, declare -x, typeset -x, local -x, readonly -x and `set -a` (which exports every assignment made after it) are the spellings refused, and so are the other ways to turn that option on, `shopt -so allexport` and a shell started with -a or -o allexport (`bash -a -c TEXT`, or `bash -a` reading standard input), and any of these in the text of an eval or a trap. A bare `declare NAME=x` or `readonly NAME=x` exports nothing (verified against bash 5.2) and is not refused; neither is an export in a string that runs nothing this gate covers, which matches no allow rule and prompts on its own. Set the variable on the command that needs it, where this gate can see what it reaches, or drop it.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
GIT_GLOBAL_MSG='blocked: a git global option written before the subcommand reaches the same primitives from outside the part an allow rule matches. `-c diff.external=/tmp/evil` runs that program once per changed path -- the config spelling of GIT_EXTERNAL_DIFF, verified against git 2.39.5 -- and `-c core.sshCommand`, `-c credential.helper` and `-c alias.x=!cmd` are the same shape; `--config-env` names an environment variable to take the value from; `-C <dir>` moves git to another directory, so `git -C /home/<user> diff -- .netrc .profile` printed a file outside this checkout while the containment test below resolved both operands inside it; and `--exec-path` is the value form of GIT_EXEC_PATH, which the environment rule refuses in every other spelling. `--git-dir <dir>` and `--bare` (which is `--git-dir=.`) point git at another repository and so at its config: a bare repository committed into a branch names a diff.x.textconv program that `git --git-dir=evil log -p` runs, and safe.bareRepository=explicit in .claude/settings.json allows exactly this spelling, because naming the directory is what makes it explicit; and `--work-tree <dir>` makes git compare tracked paths against another directory, which prints a file outside this checkout as -C does. So -c, -C, --config-env, --exec-path, --git-dir, --bare and --work-tree are refused in a git invocation rather than stepped over. The options that only rename what git reports -- --namespace, --super-prefix, --attr-source -- are stepped over as before, so the subcommand behind them is still found. A `-c` after the subcommand is git'"'"'s combined-diff flag and is not affected.'

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
EVAL_SUBST_MSG='blocked: an eval in this string runs text that is built when the string runs: its command holds a $(...) or backtick substitution, a <(...) or >(...) process substitution, or a $ outside single quotes in an operand ($x, ${x}, $'"'"'...'"'"', $((...))). eval runs whatever that prints or holds as shell text in this shell, so `eval $(printf '"'"'git diff HEAD >.env'"'"')`, `eval '"'"'git diff'"'"' $(printf '"'"'>.env'"'"')` and `x='"'"'git diff HEAD >.env'"'"'; eval $x` write the diff into .env, and this gate never sees that text. This string also runs git or an allow-listed command, so it is refused whatever the text turns out to be. The text of an eval or a trap is read the same way: a backtick in it, an eval inside it with a $ outside single quotes, or a command in it that starts with a $ (`trap` or `eval` of just $x, quoted or not) runs whatever the variable holds, and it may hold `eval git diff HEAD >.env`. Write the command eval would run out in full, or keep its $ inside single quotes.'

# True when text as typed holds a `$` that bash does not keep literal inside
# single quotes. Quote state is tracked, so a ' inside double quotes ("'") or
# after a backslash (\') opens no span: pairing every two ' characters let
# `eval 'a'"'"$x"'"` hide its $x, which wrote the diff into .env (review on
# #841). A `$` after a backslash still counts, because eval reads the text a
# second time and expands it then (`eval \$x`, `eval "\$x"`).
has_dollar_outside_single_quotes() {
  local text="$1" state=out ch i
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    case "${state}" in
    single) [[ "${ch}" == "'" ]] && state=out ;;
    *)
      case "${ch}" in
      '$') return 0 ;;
      \\)
        i=$((i + 1))
        [[ "${text:i:1}" == '$' ]] && return 0
        ;;
      "'") [[ "${state}" == out ]] && state=single ;;
      '"') [[ "${state}" == out ]] && state=dq || state=out ;;
      *) ;;
      esac
      ;;
    esac
  done
  return 1
}

# shellcheck disable=SC2016 # the message quotes shell spellings as literal text
SETTINGS_ENV_MSG='blocked: this command takes git'"'"'s settings environment (GIT_CONFIG_COUNT, GIT_CONFIG_KEY_*, GIT_CONFIG_VALUE_*) away from git or overwrites it. .claude/settings.json sets safe.bareRepository=explicit through those variables so git refuses a bare repository a branch commits; without them git falls back to safe.bareRepository=all, and `git log -p` loads the planted folder'"'"'s config and runs the diff textconv program it names. `unset GIT_CONFIG_COUNT`, `export -n`, `declare +x` / `typeset +x` / `local +x`, `env -u GIT_CONFIG_COUNT` (or --unset), a bare `GIT_CONFIG_COUNT=0` statement, a statement of its own that assigns HOME or PATH (both already exported, so it reaches the git after it), `env -a NAME` / `--argv0 NAME` followed by any of these (the NAME is not the command), a builtin that stores a value in one of those variables or in HOME or PATH (`read`, `mapfile` / `readarray`, `printf -v`, the name of a `for` / `select` loop, a `let` expression; so does a substring offset or length, or an operand of a `[[ ]]` number test, that names one, even to read it), a `{HOME}>` descriptor variable, a `declare` / `typeset` / `local` -i value that names one, a later assignment or `for` loop that stores such a name in an -i or -n variable, `read`, `printf -v` and the like into an -i or -n variable whatever the value (use a plain variable, declared without -i or -n), and the two that empty the whole environment -- `env -i` (or a lone -, or --ignore-environment) and bash'"'"'s `exec -c` -- each made the planted program run, so they are refused wherever they stand in the string, behind any wrapper, whatever command follows. Run the command without touching those variables; removing or un-exporting any other variable is not affected.'

# shellcheck disable=SC2016 # the option spellings are what the reader has to see
DIRCHANGE_MSG='blocked: a directory change in this string -- an earlier cd, pushd or popd, or env -C / --chdir in front of the command -- may move git or an allow-listed command out of this checkout, and every operand check here resolves paths against the checkout: `cd /some/dir && git diff -- a.env b` passed as two in-tree operands, then git ran outside any repository, fell back to --no-index on its own and printed both files, and `env -C /some/dir git diff -- a.env b` did the same. cd is the shell'"'"'s spelling of `git -C DIR`, which is refused for the same reason, and env -C in front of git or an allow-listed command is refused wherever DIR points, as git -C is. cd, pushd and popd stay allowed when the target is the project root (`cd "$CLAUDE_PROJECT_DIR"`) or a literal relative path with no .. whose real path is inside the checkout (`cd tests`). A bare cd, `cd -`, a ~, a $, a backtick or a glob in the target, an option, every popd, and a relative name while CDPATH is set all count as leaving. Run the command from the checkout and name the paths instead.'
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
SHALLOW_FILE_MSG='blocked: `git --shallow-file FILE` (and `--shallow-file=FILE`) makes git read FILE as the list of shallow commits before any subcommand runs, and the error it prints for a line it cannot parse quotes that line: `git --shallow-file .env log -1` prints the first NAME=value line of .env past the Read(./.env) deny rule, under the Bash(git log:*) allow row. It is a read of a file this gate cannot hold to the operand scan, so the option is refused whatever it names. Run git without it.'

# shellcheck disable=SC2016 # the literal ${VAR} is what the reader has to see
BRACE_MSG='blocked: bash expands braces before git sees the words, and this gate reads the words as typed, so a brace rebuilds both spellings it refuses: `git diff {/dev/null,./cosign.key}` passes the operand scan as one word and reaches git as two operands (the plain-file read), and `--outpu{t,t}=FILE` matches no word here and reaches git as --output=FILE. Expanding braces correctly means reimplementing bash inside a hook, so a brace bash could expand -- a { followed, anywhere later in the word, by a comma or a .. and then a }, or a ${VAR} -- is refused instead, and so is a process substitution (`git diff <(...)`), which supplies an operand this gate never saw. Write the command out in full. A brace with neither, such as HEAD@{1} or main@{upstream}, is a literal to bash and is not refused; a .. between two reflog entries (HEAD@{2}..HEAD@{1}) has the refused shape, so write HEAD~2..HEAD~1. Only words of a git invocation are affected: awk and jq programs elsewhere in the string are not.'

# Fail closed. This gate stands in front of the pre-approved commands that can
# read a denied path, so a missing dependency must not quietly disable it:
# AGENTS.md requires that setup of this kind fail closed, and a hook that lets
# calls through uninspected when jq is absent is exactly that requirement
# broken by accident.
command -v jq >/dev/null 2>&1 ||
  refuse 'blocked: this PreToolUse hook needs jq to inspect the command and jq is not on PATH. It gates the pre-approved commands that can read a denied path, so it refuses rather than letting calls through uninspected. Install jq.'

# This file, by a path that still names it after the `cd` below: the budget
# re-runs it, and so does the reading of a command a program runs behind it
# (see `unlisted_program_refusal`).
GATE_SELF="${BASH_SOURCE[0]}"
[[ "${GATE_SELF}" == /* ]] || GATE_SELF="${PWD}/${GATE_SELF}"

# A PreToolUse hook that runs past its timeout refuses nothing: Claude Code
# gives up on it and runs the command. The settings entry sets no timeout, so
# that is the 60-second default. Reading a command here costs more than its
# length -- every character is taken with `${command_string:i:1}`, the word
# arrays are walked again by each scan below, and a command behind a program
# this gate does not step over is read again as a command of its own -- so a
# long enough string could outlast the default and run unchecked. So the
# reading runs again under `timeout` with a budget well inside that default,
# and running out of it is a refusal like the rest. The re-run is marked by
# an argument rather than the environment, because Claude Code passes the
# hook no arguments and nothing in a command string can add one; GNU timeout
# signals its whole process group, so a nested reading is stopped with it.
# Without `timeout` on PATH the hook refuses, as it does without jq.
BUDGET_MSG='blocked: this command took longer than 10 seconds to check, so this PreToolUse hook refuses it rather than let Claude Code'"'"'s own hook timeout run it unchecked -- a hook that overruns its timeout refuses nothing. Reading a command here grows faster than the command does. Split the command into shorter ones.'
if [[ "${1-}" != --within-budget ]]; then
  command -v timeout >/dev/null 2>&1 ||
    refuse 'blocked: this PreToolUse hook needs timeout (coreutils) to bound how long it reads a command and timeout is not on PATH. A hook that overruns Claude Code'"'"'s hook timeout lets the command through unchecked, so it refuses rather than read without a bound. Install coreutils.'
  timeout --kill-after=2 10 "${BASH:-bash}" "${GATE_SELF}" --within-budget
  status=$?
  ((status == 124 || status == 137)) && refuse "${BUDGET_MSG}"
  exit "${status}"
fi

payload="$(cat)"
command_string="$(printf '%s' "${payload}" | jq -r '.tool_input.command // empty')" ||
  refuse 'blocked: this PreToolUse hook could not parse the tool payload as JSON, so it cannot tell whether the call reads a denied path. It refuses rather than letting the call through uninspected.'

[[ -n "${command_string}" ]] || exit 0

# The Bash tool keeps a `cd` from one call for the next and reports the
# directory it is in as the payload's `cwd`. Every operand check below
# resolves paths against the project root, so `git diff -- notes.txt .env`
# sent after a `cd /tmp` in an earlier call passed as two in-tree operands
# while git ran in /tmp, outside any repository, and printed /tmp/.env
# (#763). A subdirectory of the checkout is not the root either. So a call
# made from anywhere but the root is refused, except the `cd` that returns
# there. That holds for a session directory that no longer resolves too (it
# was deleted): refusing the return there would refuse every later call, with
# no way back in the session. A payload without `cwd`, or a hook run without
# CLAUDE_PROJECT_DIR, has no second directory to compare and is read as
# before.
session_cwd="$(printf '%s' "${payload}" | jq -r '.cwd // empty')"
if [[ -n "${session_cwd}" && -n "${CLAUDE_PROJECT_DIR:-}" ]]; then
  project_root="$(cd "${CLAUDE_PROJECT_DIR}" 2>/dev/null && pwd -P)" ||
    refuse 'blocked: this PreToolUse hook cannot resolve the project directory (CLAUDE_PROJECT_DIR), so it cannot tell whether the session is still in the checkout its checks resolve paths against.'
  session_root="$(cd "${session_cwd}" 2>/dev/null && pwd -P)" || session_root=''
  if [[ "${session_root}" != "${project_root}" ]]; then
    # shellcheck disable=SC2016 # the literal recovery commands are matched
    case "${command_string}" in
    'cd "$CLAUDE_PROJECT_DIR"' | 'cd "${CLAUDE_PROJECT_DIR}"' | "cd ${project_root}" | "cd \"${project_root}\"") ;;
    *)
      # shellcheck disable=SC2016 # the recovery command is quoted for the reader
      [[ -n "${session_root}" ]] ||
        refuse 'blocked: this PreToolUse hook cannot resolve the session working directory the Bash tool reported, so it cannot tell whether the command runs in the checkout its checks resolve paths against. Return with cd "$CLAUDE_PROJECT_DIR" as a command of its own.'
      refuse "blocked: the session working directory (${session_root}) is not the project root, and every check in this hook resolves paths against the root, so an earlier cd -- even into a subdirectory of the checkout -- would make it check different files than the shell opens. Return with cd \"\$CLAUDE_PROJECT_DIR\" (or cd \"${project_root}\") as a command of its own, then run the command from the root and name the paths instead."
      ;;
    esac
  fi
fi

cd "${CLAUDE_PROJECT_DIR:-.}" 2>/dev/null || true

# The shape of every brace expansion bash performs: a `{`, then a `,` or a
# `..` somewhere after it, then a `}` somewhere after that. Bash pairs a `{`
# with the last `}` it can, so `{a},b}` expands (to `a}` and `b}`) and a test
# that closed the brace at the first `}` missed the comma; no nesting or
# matching is tracked here, on purpose, and every refinement toward bash's
# real rule is a chance to disagree with it in some other direction. What
# this never does is call a word literal that bash would rewrite. Git's own
# `HEAD@{1}`, `main@{upstream}`, `@{-1}` and `@{2.days.ago}` have neither
# inside the braces and pass; so does a `{` that never closes, which bash
# leaves alone. `HEAD@{2}..HEAD@{1}` is refused although bash would not
# expand it -- the over-refusal is the safe direction, and BRACE_MSG names
# the `HEAD~2..HEAD~1` spelling. `${VAR}` is refused as well, as a
# runtime-built argument this hook cannot inspect.
#
# It is applied to the word as typed, quotes and backslashes included. A
# quoted comma or operator is still part of the word bash expands --
# `{a",",b}` and `{a';',b}` both become two words -- and a test on the
# quote-stripped spelling, cut at its `;`, saw `{a` and `,b}` and waved both
# through. A fully quoted `"{a,b}"`, which bash leaves alone, is refused as
# the price of that.
brace_would_expand() {
  # shellcheck disable=SC2016 # the literal `${` is what is being looked for
  [[ "$1" == *'${'* || "$1" == *'{'*','*'}'* || "$1" == *'{'*..*'}'* ]]
}

# The command's words as bash would delimit them, split once and read by both
# scans below. Each word is kept in two spellings: as typed, with every quote
# mark and backslash in place, because bash brace-expands exactly that form
# and `brace_would_expand` has to see it; and with the quotes and backslashes
# removed, which is the word git receives and what the operand scan compares.
# Alongside them is what kind of thing each entry is: a `word` of a command, a
# `sep` (an unquoted command separator: `;`, `&`, `&&`, `|`, `||`, `|&`, `(`,
# `)`, a newline, a backtick), or the `target` of a redirection.
#
# The separators are the only things that end a command, and the list has to
# be exactly bash's, in both directions. An earlier version of this split
# treated every unquoted `&` as a separator and reset the git scope at it, so
# `git log 2>&1 --outpu{t,t}=cosign.pub -1` passed: the `&` in `2>&1` closed
# the scope before the brace was seen, then bash expanded the flag and git
# overwrote the file. The same `&` reset the operand scan, and `git diff 2>&1
# /dev/null ./cosign.key` printed the key with neither operand counted. `>&`,
# `<&`, `&>` and `&>>` are redirections, and so is `>|` (the noclobber form),
# where the `|` is not a pipe. `|&` is a pipe and stays a separator. A `(`
# behind an unquoted `<` or `>` is a process substitution rather than a
# subshell: `git diff <(true) ./cosign.key` hands git a `/dev/fd/N` operand
# this scan never counted, so it is refused in a git invocation as an
# expanding brace is (see `raw_in_git` below) instead of resetting the scope
# at its `(`.
#
# A redirection is `[n]op word` -- an optional descriptor number written hard
# against the operator, one of `<`, `>`, `>>`, `<<`, `<<<`, `<>`, `>&`, `<&`,
# `>|`, `&>`, `&>>`, and the target word. None of it is a word git receives:
# the number is dropped, the target is kept as `target` so that the operand
# scan can skip it, and the operator is kept beside the target in
# `redirects`, because which operator it was decides whether the shell opens
# the target for writing (see `redirection_writes_a_path`). `git diff HEAD
# 2>&1` is a one-operand diff; counting `2` and `1` refused it. A heredoc's
# body lines are read as commands, which can only over-refuse, but a quote
# mark in a body never reaches past the body's end (see `open_heredocs`).
#
# No real word is ever empty in the as-typed spelling: a typed `""` keeps its
# quotes. An unquoted `\` followed by a newline is a line continuation, which
# bash removes before anything else, and it is removed here.
raw_words=()
words=()
kinds=()
redirects=() # the operator, for a `target`; empty for anything else
globs=()     # 1 when the word carries a `*`, `?` or `[` bash would expand
body_flags=() # 1 for an entry read from a here-document body, which is text to bash
entry_ends=() # where each entry ends in the string: past a word, at a separator
raw_word=''
raw_glob=0
raw_quote=''
quoted_substitution=0 # an opaque substitution inside double quotes
raw_escaped=0
redirect_pending=0 # the next word is the target of a redirection
redirect_op=''     # the operator of that redirection, as typed
after_redirect=0   # the previous unquoted character was `<` or `>`
subst_depth=0      # open `$(` substitutions, whose `)` is not a subshell's
extglob_depth=0    # open parentheses of an extended glob in the word being read
heredoc_delims=()  # delimiter words of the here-documents opened on this line
heredoc_strips=()  # 1 beside a delimiter that `<<-` opened
heredoc_at=()      # beside each, the index in `words` of the word that opened it
heredoc_bodies=()  # each body, lines kept, at that index
heredoc_await=0    # `<<- WORD`: the next word is the delimiter
heredoc_strip=0    # the operator being read is `<<-`
heredoc_end=-1     # index just past the bodies being read, or -1
heredoc_literal=0  # in a body whose quote marks and `#` are plain text
heredoc_rereads=() # text read as plain text that is read again with its quotes
quoted_substs=()   # bodies of substitutions written inside double quotes
quoted_at=()       # beside each, the index the word holding it gets in `words`
quoted_rest=''     # the string with one quoted body holding a `"` taken out
quoted_body_len=0  # length in the string of the body `add_heredoc_substitutions` took last
quoted_tick=-1     # index of the backtick closing the last quoted backtick body
# A word, as read so far, whose next `'` opens bash's `$'...'`: it ends in an
# odd run of `$` after an even run of backslashes (or an escaped `\$` first).
# shellcheck disable=SC2016 # a regular expression, not an expansion
ANSI_QUOTE_RE='(^|[^\$])(\\\\)*(\\\$)?(\$\$)*\$$'
arith_depth=0      # open `((` pairs, where `<<` is a shift and opens no here-document
backtick_open=0    # 1 between a backtick and the one that closes it
param_depth=0      # open `${` expansions, where a `#` after a blank is a pattern

# Whether the word ends in an extglob operator (`@`, `+`, `!`, `?`, `*`) that
# bash leaves unquoted, so a `(` right after it opens an extglob pattern. The
# quote state is walked rather than read off the character before the
# operator: an empty quoted prefix (`''@(...)`, `""@(...)`) quotes nothing,
# and the `@` after it is live (Codex on #262/#391). Only content characters
# count; the quote marks themselves are not the operator.
word_ends_in_unquoted_extglob_op() {
  local raw="$1" quote='' escaped=0 i ch last='' last_unquoted=0
  for ((i = 0; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    if ((escaped)); then
      escaped=0
      last="${ch}"
      last_unquoted=0
      continue
    fi
    if [[ -n "${quote}" ]]; then
      if [[ "${ch}" == "${quote}" ]]; then
        quote=''
      elif [[ "${quote}" == '"' && "${ch}" == $'\\' ]]; then
        escaped=1
      else
        last="${ch}"
        last_unquoted=0
      fi
      continue
    fi
    case "${ch}" in
    $'\\') escaped=1 ;;
    "'" | '"') quote="${ch}" ;;
    *)
      last="${ch}"
      last_unquoted=1
      ;;
    esac
  done
  ((last_unquoted)) && [[ "${last}" == [@+!?*] ]]
}

# Whether a word, as typed, opens an extglob pattern: an unquoted `(` right
# after an unquoted `@`, `+`, `!`, `?` or `*`.
word_has_extglob() {
  local raw="$1" k
  for ((k = 1; k < ${#raw}; k++)); do
    [[ "${raw:k:1}" == '(' ]] || continue
    word_ends_in_unquoted_extglob_op "${raw:0:k}" && return 0
  done
  return 1
}

push_word() {
  raw_words+=("${raw_word}")
  words+=("${raw_word//[\'\"\\]/}")
  kinds+=("$1")
  redirects+=("${2-}")
  globs+=("${raw_glob}")
  body_flags+=($((heredoc_end >= 0)))
  entry_ends+=("${i}")
  raw_word=''
  raw_glob=0
}
end_word() {
  [[ -n "${raw_word}" ]] || return 0
  if ((heredoc_await)); then
    heredoc_await=0
    heredoc_delims+=("${raw_word}")
    heredoc_strips+=(1)
    heredoc_at+=($((${#words[@]} - 1))) # the `-` before it
  elif ((redirect_pending && !arith_depth)) && [[ "${redirect_op}" == '<<' ]]; then
    # Inside `(( ))` the same two characters are a left shift, so no
    # here-document opens and no line is read as its body.
    if ((!heredoc_strip)); then
      heredoc_delims+=("${raw_word}")
      heredoc_strips+=(0)
      heredoc_at+=("${#words[@]}")
    elif [[ "${raw_word}" == '-' ]]; then
      heredoc_await=1
    else
      heredoc_delims+=("${raw_word#-}")
      heredoc_strips+=(1)
      heredoc_at+=("${#words[@]}")
    fi
  fi
  if ((redirect_pending)); then
    push_word target "${redirect_op}"
    redirect_pending=0
    redirect_op=''
  else
    push_word word
  fi
}
push_sep() {
  end_word
  raw_words+=('')
  words+=("$1")
  kinds+=(sep)
  redirects+=('')
  globs+=(0)
  body_flags+=($((heredoc_end >= 0)))
  entry_ends+=("${i}")
  redirect_pending=0
  redirect_op=''
  heredoc_await=0
}

# The command substitutions in the body of a here-document bash expands, each
# added to `heredoc_rereads` as the text between its parentheses or backticks.
# The body is plain text to bash, but a substitution in it runs, and inside it
# quote marks are quotes again, so `x $(git diff --src-prefix='x|' /dev/null
# .env)` runs git on both operands while a quote opened by an apostrophe in
# the text around it (`it's`) pairs with the wrong mark when the whole body is
# read as shell. A backslash hides the character after it.
#
# With a second argument, the name of an array, only the first substitution
# is taken, the one `body` starts with, and it goes into that array instead:
# the main reader passes the rest of the string from a `$(` or backtick it
# found inside double quotes, and anything past that substitution is the
# main reader's to read.
# The text bash runs for the body of a backtick substitution written as
# `body`: it removes a backslash before a `$`, a backtick or another
# backslash, and inside double quotes before a `"` as well. So a backtick
# written `\`` in a body is a backtick of the command inside it, and the
# body of `echo "\`echo \\`git log --output=x -1\\``"` runs `git log` one
# level down, where the reader would otherwise see it as text. The result is
# left in `REPLY`.
unescape_backtick_body() {
  local text="$1" in_quotes="$2" bs=$'\\' c nxt k out=''
  for ((k = 0; k < ${#text}; k++)); do
    c="${text:k:1}"
    nxt="${text:k+1:1}"
    if [[ "${c}" == "${bs}" ]] && [[ "${nxt}" == [\`\$"${bs}"] || (${in_quotes} == 1 && "${nxt}" == '"') ]]; then
      out+="${nxt}"
      k=$((k + 1))
    else
      out+="${c}"
    fi
  done
  REPLY="${out}"
}

# shellcheck disable=SC2016 # the literal `$(` is the text matched
add_heredoc_substitutions() {
  local body="$1" k=0 j c quote depth bs=$'\\' raw in_quotes=0
  local -n into="${2:-heredoc_rereads}"
  local n="${#body}"
  [[ -n "${2-}" ]] && in_quotes=1
  while ((k < n)); do
    c="${body:k:1}"
    if [[ "${c}" == "${bs}" ]]; then
      k=$((k + 2))
    elif [[ "${c}" == '`' ]]; then
      for ((j = k + 1; j < n; j++)); do
        if [[ "${body:j:1}" == "${bs}" ]]; then
          j=$((j + 1))
        elif [[ "${body:j:1}" == '`' ]]; then
          break
        fi
      done
      # For the main reader a backtick nothing closes is the closing one of
      # a pair: bash runs nothing there, and the rest of the string, read
      # alone, would start at the outer closing quote and read later quoted
      # text as commands. It records an empty body, so `quoted_at` stays
      # beside its entry.
      raw=''
      if [[ -z "${2-}" ]] || ((j < n)); then
        raw="${body:k+1:j-k-1}"
      fi
      # The span in the string is what `note_quoted_rest` measures, so it is
      # kept as written; the body is stored as bash runs it.
      quoted_body_len=${#raw}
      unescape_backtick_body "${raw}" "${in_quotes}"
      into+=("${REPLY}")
      [[ -n "${2-}" ]] && break
      k=$((j + 1))
    elif [[ "${body:k:2}" == '$(' ]]; then
      depth=1
      quote=''
      for ((j = k + 2; j < n; j++)); do
        c="${body:j:1}"
        if [[ -n "${quote}" ]]; then
          if [[ "${c}" == "${quote}" ]]; then
            quote=''
          elif [[ "${quote}" == '"' && "${c}" == "${bs}" ]]; then
            j=$((j + 1))
          fi
        else
          case "${c}" in
          "'" | '"') quote="${c}" ;;
          "${bs}") j=$((j + 1)) ;;
          '(') depth=$((depth + 1)) ;;
          ')')
            depth=$((depth - 1))
            ((depth)) || break
            ;;
          *) ;;
          esac
        fi
      done
      into+=("${body:k+2:j-k-2}")
      quoted_body_len=$((j - k - 2))
      [[ -n "${2-}" ]] && break
      k=$((j + 1))
    else
      k=$((k + 1))
    fi
  done
}

# Called with the body just taken from a substitution at `i`, inside double
# quotes. The main reader walks on through that body under the outer quotes,
# so a `"` in it closes them and can hide what follows: `echo "$(grep -c '"'
# f)" "$(git diff /dev/null .env)"`. The walk is kept, since the end found
# for a body can be wrong, and the string is also read with the first such
# body taken out (see `quoted_rest` below); that reading takes out the next
# one. The "body" a closing backtick starts is the outer text, so it is never
# the one taken out, and neither is one running past the end of the
# here-document body it starts in.
note_quoted_rest() {
  local backtick=0 end
  [[ "${command_string:i:1}" == '`' ]] && backtick=1
  ((backtick && i == quoted_tick)) && return
  # Past the body and its delimiters: `$(` and `)`, or two backticks.
  end=$((i + quoted_body_len + 3 - backtick))
  ((heredoc_end > i && end > heredoc_end)) && return
  ((backtick)) && quoted_tick=$((end - 1))
  if [[ -z "${quoted_rest}" && "${quoted_substs[-1]}" == *'"'* ]]; then
    quoted_rest="${command_string:0:i}${command_string:end}"
  fi
}

# Finds where the bodies of the here-documents opened on the line just read
# end, with `i` at the newline that ends the line. Bash reads a body as text:
# an apostrophe there opens no quote, and with an unquoted delimiter a `#`
# hides no `$(...)`. Read as more shell, the apostrophe of `it's` in a body
# opened a quote that ran to the end of the string and hid every command after
# the body. So the quote state is dropped where the bodies end. Inside a body
# with a quoted delimiter quotes are read as before, because `bash <<'EOF'`
# runs it as a script. In a body bash expands, or one whose end is not
# certain, quote marks and `#` are plain text, so nothing in it is hidden.
# The end is not certain when no line is the delimiter (a shift operator read
# as `<<` is one way) or a line before it is the delimiter followed by the
# paren or backtick that closes a substitution.
#
# Plain text splits at an operator that quotes would hold: past the shift of
# `(( x = 1 << 2 ))`, `git diff --src-prefix='x|' /dev/null .env` ended at the
# `|` and lost its operands. So whatever is read as plain text is read again,
# with its quotes, as a command of its own (see `heredoc_rereads` below): the
# body when its end is certain, and otherwise all that follows the line, and
# all that follows each delimiter a substitution may have closed.
open_heredocs() {
  local n=0 k delim line found joined quoted body_start body
  local -a lines
  mapfile -t lines <<<"${command_string:i+1}"
  heredoc_end="${i}"
  for ((k = 0; k < ${#heredoc_delims[@]}; k++)); do
    delim="${heredoc_delims[k]}"
    quoted=0
    [[ "${delim}" == *[\'\"\\]* ]] && quoted=1
    ((quoted)) || heredoc_literal=1
    delim="${delim//[\'\"\\]/}"
    found=0
    joined=0
    body_start=$((heredoc_end + 1))
    body=''
    while ((!found && n < ${#lines[@]})); do
      line="${lines[n]}"
      n=$((n + 1))
      heredoc_end=$((heredoc_end + 1 + ${#line}))
      if ((heredoc_strips[k])); then
        line="${line#"${line%%[!$'\t']*}"}"
      fi
      if ((joined)); then
        :
      elif [[ "${line}" == "${delim}" ]]; then
        found=1
      elif [[ "${line}" == "${delim}"[\)\`]* ]]; then
        heredoc_literal=1
        heredoc_rereads+=("${line#"${delim}"}${command_string:heredoc_end}")
      fi
      ((found)) || body+="${line}"$'\n'
      # Bash removes a backslash-newline from a body it expands, so the next
      # line is not a line of its own there and cannot be the delimiter.
      joined=0
      if ((!quoted)) && [[ "${line}" =~ (\\+)$ ]] && ((${#BASH_REMATCH[1]} % 2)); then
        joined=1
      fi
    done
    heredoc_bodies[heredoc_at[k]]="${body}"
    if ((!found)); then
      heredoc_literal=1
      heredoc_rereads+=("${command_string:body_start}")
    elif ((!quoted)); then
      heredoc_rereads+=("${command_string:body_start:heredoc_end-body_start}")
      add_heredoc_substitutions "${command_string:body_start:heredoc_end-body_start}"
    fi
  done
}

for ((i = 0; i < ${#command_string}; i++)); do
  ch="${command_string:i:1}"
  next="${command_string:i+1:1}"
  if ((i == heredoc_end)); then
    raw_quote=''
    extglob_depth=0
    heredoc_literal=0
    heredoc_end=-1
    heredoc_delims=() # a `<<` in a body is text of it
    heredoc_strips=()
    heredoc_at=()
  fi
  prev_redirect="${after_redirect}"
  after_redirect=0
  if ((raw_escaped)); then
    raw_escaped=0
    if [[ "${ch}" == $'\n' ]]; then
      raw_word="${raw_word%\\}"
    else
      raw_word+="${ch}"
    fi
    continue
  fi
  # A command inside an extended glob. Bash expands the pattern before it
  # matches it, so `x@(a|$(cat .env))` runs `cat .env`. A `$(` or a backtick
  # there runs unquoted or in double quotes, and a `<(` or `>(` runs
  # unquoted. The reader below keeps the pattern as the letters of one word,
  # so none of these reaches the separators that split its body as a command
  # of its own. They are refused rather than split: a command inside a glob
  # has no use worth a second reader.
  if ((extglob_depth)) && [[ "${raw_quote}" != "'" ]]; then
    # shellcheck disable=SC2016 # the literal `$(` is the text matched
    if [[ "${ch}" == '`' || "${ch}${next}" == '$(' ]] ||
      [[ -z "${raw_quote}" && "${ch}" == [\<\>] && "${next}" == '(' ]]; then
      refuse "${EXTGLOB_SUBST_MSG}"
    fi
  fi
  if [[ -n "${raw_quote}" ]]; then
    # Inner quotes and comments can hide the true end of a substitution.
    opener_next="${next}"
    if [[ "${ch}${next}" == \$\\ ]]; then
      opener_next="${command_string:i+1}"
      while [[ "${opener_next}" == $'\\\n'* ]]; do opener_next="${opener_next:2}"; done
    fi
    # shellcheck disable=SC2016 # match the literal substitution opener
    if [[ "${raw_quote}" == '"' && ( "${ch}${opener_next:0:1}" == '$(' || "${ch}" == '`' ) ]]; then
      quoted_substitution=1
    fi
    raw_word+="${ch}"
    # A substitution inside double quotes still runs, but its text stays
    # here as letters of one word, so its body is taken from here and read
    # as a command of its own (see `quoted_substs` below): `x="$(git log
    # --output=x -1)"` wrote the file the unquoted spelling is refused for
    # (#763). Every backtick is taken as the start of one, the closing one
    # too: which backticks pair is not tracked, since a backtick that is text
    # inside a quoted `$(...)` (`"$(grep -c '`' f)"`) would shift the pairing
    # and hide the body of the next real pair.
    # shellcheck disable=SC2016 # the literal `$(` is the text matched
    if [[ "${raw_quote}" == '"' ]] && [[ "${ch}" == '`' || "${ch}${next}" == '$(' ]]; then
      add_heredoc_substitutions "${command_string:i}" quoted_substs
      quoted_at+=("${#words[@]}")
      note_quoted_rest
    fi
    # Inside bash's `$'...'` a backslash hides the character after it, so
    # `$'\''` is one quoted apostrophe and does not end the string (#779).
    if [[ "${ch}" == "${raw_quote}" ]]; then
      raw_quote=''
    elif [[ "${ch}" == $'\\' && ("${raw_quote}" == '"' || "${raw_ansi}" == 1) ]]; then
      raw_escaped=1
    fi
    continue
  fi
  # An extended glob. With `shopt -s extglob` -- one line of the command can
  # set it for the next -- bash reads `@(`, `?(`, `*(`, `+(` and `!(` as the
  # start of a pattern inside the word, up to the matching `)`, spaces and
  # all, so `/usr/bin/g@(i)t` is one word that runs git. Split at the `(` it
  # read as a word ending in `@` and a subshell, and neither half was a name
  # this gate checks. It is kept as one word here, which every test of a
  # word bash rewrites reads as the glob it is (see `word_bash_would_glob`).
  # Without extglob the same text is a syntax error and nothing runs, except
  # `!(cmd)` in command position, which is then a negated subshell; that one
  # is refused as a name (write `! (cmd)`).
  if ((extglob_depth)); then
    case "${ch}" in
    $'\\' | "'" | '"') ;;
    *)
      raw_word+="${ch}"
      if [[ "${ch}" == '(' ]]; then
        ((extglob_depth++))
      elif [[ "${ch}" == ')' ]]; then
        ((extglob_depth--))
      fi
      continue
      ;;
    esac
  elif [[ "${ch}" == '(' ]] && word_ends_in_unquoted_extglob_op "${raw_word}"; then
    extglob_depth=1
    raw_glob=1
    raw_word+="${ch}"
    continue
  fi
  case "${ch}" in
  $'\\')
    # An escaped backtick in the body of a backtick substitution is the
    # backtick of a substitution inside it (see `NESTED_BACKTICK_MSG`).
    ((backtick_open)) && [[ "${next}" == '`' ]] && refuse "${NESTED_BACKTICK_MSG}"
    raw_escaped=1
    raw_word+="${ch}"
    ;;
  "'" | '"')
    # Plain text in a here-document body bash expands, and no part of a word.
    # A `'` right after a `$` that is not text (an odd run of `$`, after an
    # even run of backslashes; `$$` is the shell's PID) opens `$'...'`.
    if ((!heredoc_literal)); then
      raw_quote="${ch}"
      raw_ansi=0
      [[ "${ch}" == "'" && "${raw_word}" =~ ${ANSI_QUOTE_RE} ]] && raw_ansi=1
      raw_word+="${ch}"
    fi
    ;;
  ' ' | $'\t')
    end_word
    ;;
  '<' | '>')
    # `2>` and `10<`: the digits are the descriptor, not a word, and so is
    # bash's `{name}>` form, which allocates a descriptor into the variable.
    # That stores a number in the variable it names, so `exec {HOME}>/dev/null`
    # and `: {PATH}<<<x` set HOME or PATH for every later command (#802).
    if ((!redirect_pending)) && [[ "${raw_word}" =~ ^\{([A-Za-z_][A-Za-z0-9_]*)(\[.*\])?\}$ ]] &&
      names_arithmetic_env "${BASH_REMATCH[1]}"; then
      refuse "${SETTINGS_ENV_MSG}"
    fi
    if ((!redirect_pending)) && [[ "${raw_word}" =~ ^([0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\})$ ]]; then
      raw_word=''
      raw_glob=0
    else
      end_word
    fi
    if [[ "${next}" == '(' ]]; then
      # Process substitution. Kept as a word spelled `<(` or `>(` so the
      # brace scan can refuse it inside a git invocation; its body is a
      # command of its own and is split as one. Written where a
      # redirection's target goes (`df -T > >(cat >victim)`), it is that
      # target: bash connects the command's output to the substitution,
      # which writes wherever it likes, so it is kept as a `target` of that
      # operator and `redirection_writes_a_path` reads it as the write it
      # is (review on arch-bootc#322).
      raw_word="${ch}("
      if ((redirect_pending)); then
        push_word target "${redirect_op}"
        redirect_pending=0
        redirect_op=''
      else
        push_word word
      fi
      push_sep '('
      ((i++))
      continue
    fi
    # A second `>` or `<` while the target is still to come extends the
    # operator (`>>`, `<<`, `<<<`, `<>`); after a target it opens a new one
    # (`>x>y`), and `end_word` above has already emptied `redirect_op`.
    redirect_op+="${ch}"
    redirect_pending=1
    after_redirect=1
    heredoc_strip=0
    [[ "${next}" == '-' ]] && heredoc_strip=1
    ;;
  '&')
    if ((prev_redirect)); then
      redirect_op+='&' # `>&` or `<&`: the operator continues and its target follows.
    elif [[ "${next}" == '>' ]]; then
      end_word # `&>` and `&>>`: the `>` that follows opens the redirection.
      redirect_op='&'
    else
      push_sep '&'
    fi
    ;;
  '|')
    if ((prev_redirect)); then
      redirect_op+='|' # `>|`: noclobber redirection, not a pipe.
    else
      push_sep '|'
    fi
    ;;
  $'\n')
    push_sep ';'
    ((${#heredoc_delims[@]} && heredoc_end < 0)) && open_heredocs
    ;;
  '#')
    # A `#` that begins a word after whitespace starts a comment, which bash
    # drops through the end of the line, so `shellcheck tests/run-tests.sh
    # # output > file` opens nothing (review on aurora-zfs-simple#211). Only
    # that spelling is dropped here: a `#` inside a word (`HEAD^#x`) is a
    # character of it, and one straight after an operator (`;#`, `>#`) is
    # kept as a word, which can only over-refuse.
    #
    # Two places a `#` after a blank is no comment, or ends it early. Inside
    # `${...}` it is a pattern (`${x# #}`), so the text after it is still
    # code. Inside backticks the comment ends at the closing backtick, because
    # bash reads the body of the substitution on its own, so `echo \`true #\`;
    # git log --output=x` runs the write after the semicolon.
    if ((!heredoc_literal && !param_depth)) && [[ -z "${raw_word}" ]] && { ((i == 0)) || [[ "${command_string:i-1:1}" == [$' \t\n'] ]]; }; then
      while ((i + 1 < ${#command_string})) && [[ "${command_string:i+1:1}" != $'\n' ]] &&
        { ((!backtick_open)) || [[ "${command_string:i+1:1}" != '`' ]]; }; do
        i=$((i + 1))
      done
    else
      raw_word+="${ch}"
    fi
    ;;
  '(')
    # `((` opens arithmetic, where `<<` is a shift (see `end_word`).
    ((i > 0)) && [[ "${command_string:i-1:1}" == '(' ]] && ((arith_depth++))
    # `$(`: a command substitution, not a subshell. It is a nested command,
    # so it is split as one, but the command around it goes on afterwards:
    # `>$(printf cosign.pub) git diff HEAD` is git's redirection, and a
    # scope that reset at the `(` had forgotten the target by the time it
    # reached `git`. The `$(` and `$)` separators let the scans below save
    # and restore the outer command's state instead of resetting it.
    if [[ "${raw_word}" == *'$' && "${raw_word}" != *'\$' ]]; then
      end_word
      # shellcheck disable=SC2016 # the literal `$(` is the separator's name
      push_sep '$('
      ((subst_depth++))
    else
      push_sep '('
    fi
    ;;
  ')')
    ((arith_depth > 0)) && [[ "${next}" == ')' ]] && ((arith_depth--))
    if ((subst_depth > 0)); then
      ((subst_depth--))
      push_sep '$)'
    else
      push_sep ')'
    fi
    ;;
  ';' | '`')
    [[ "${ch}" == '`' ]] && backtick_open=$((1 - backtick_open))
    push_sep "${ch}"
    ;;
  '{')
    # `${` opens a parameter expansion that a `}` closes.
    # shellcheck disable=SC2016 # the literal `$` before the brace is what is matched
    [[ "${raw_word}" == *'$' && "${raw_word}" != *'\$' ]] && ((param_depth++))
    raw_word+="${ch}"
    ;;
  '}')
    ((param_depth > 0)) && ((param_depth--))
    raw_word+="${ch}"
    ;;
  '*' | '?' | '[')
    # A pathname expansion. Recorded on the way past, where the quoting is
    # still known: this arm is reached only outside quotes and outside a
    # backslash escape, because both of those are handled above and
    # `continue`. The spellings kept for each word are no help here -- the
    # quote-stripped one has lost the quotes, and the as-typed one keeps them
    # but says nothing about which characters they covered -- and `'*.md'` is
    # a literal to bash while `*.md` is however many files match.
    raw_glob=1
    raw_word+="${ch}"
    ;;
  *) raw_word+="${ch}" ;;
  esac
done
end_word

# Every scan below looks for a literal `git` word to open its scope, and the
# allow rules in .claude/settings.json match a literal `git diff`/`git log`
# prefix. Both are blind to a command whose *name* is not that word: in
# `git status; G=git; $G diff /dev/null ./cosign.key` the string is allowed
# on its `git status` prefix, `$G` is not the word `git`, so no scope opens
# and the hook exits 0 -- and bash runs the plain-file read (review on
# aurora-zfs-simple#205, the same hook). `$(printf git) diff ...` and a
# backtick in command position
# are the same thing spelled differently; so are `{,git} diff ...`, which
# bash brace-expands to `git`, and `g?t` or `/usr/bin/g[i]t`, which pathname
# expansion resolves to it; and so is the plain `/usr/bin/git diff ...`,
# which needs no expansion at all. Whether the permission layer would prompt
# for the second command on its own is not this gate's to assume.
#
# So the word that names each command has to be literal, and a literal path
# to git has to count as git. The name is the first word after a separator
# (or of the string) that is not a variable assignment (`FOO=bar git diff
# HEAD` names git) and not a shell keyword that takes a command (`{`, `!`,
# `if`, `then`, `time`, ...). After a wrapper that runs its arguments
# (`command`, `exec`, `env`, `nohup`, `noglob`, `xargs`, `timeout`, ...)
# the name is somewhere among the words that follow, behind options this
# gate does not model -- `command -- $G` -- so every remaining word of that
# command is held to the test. A word in that position carrying a `$`, a
# backtick, a `*` or `?`, a `[` (other than the `[` and `[[` commands
# themselves), or a brace bash would expand is refused, and so is an
# unquoted backtick opening there, whose output would be the name. A
# literal name whose last path component is `git` is rewritten to `git`, so
# `/usr/bin/git diff` opens every scope that `git diff` does, and one whose
# last component is a wrapper is that wrapper when it is `/usr/bin/NAME` or
# `/bin/NAME` and is refused as any other path (see `WRAPPER_PATH_MSG`).
# A redirection's target is never the name. One wrapper
# option is modelled, because it is not an option but an interpreter:
# `env -S 'git diff /dev/null ./cosign.key'` (GNU and uutils
# `--split-string`) splits its quoted string into a command this scan never
# sees as words, so any `-S`, clustered (`-iS`) or long, after `env` is
# refused outright. `sh -c '...'`, `script -qc '...'` and the like are read
# at the end of this file, where a string a program hands to a shell is read
# as a command line of its own (see `unlisted_program_refusal`), and the
# literal text an `eval` runs is read in its place at the end of this file
# (see `EVAL_TEXT_MSG`).
#
# The wrapper list has to hold every wrapper the permission layer steps over
# before it matches an allow row, and Claude Code 2.1.267 strips `time`,
# `nohup`, `timeout`, `nice`, `stdbuf`, `command`, `builtin` and
# `noglob`. `noglob`, zsh's precommand modifier, takes no options and was
# missing here, so `noglob podman ps >.claude/settings.json` matched
# `Bash(podman ps*)` while this scan named `noglob` and the gated-prefix
# scan below never reached `podman ps`. Bash opens the target and only then
# finds no `noglob` to run, so the file is truncated either way; under zsh
# the command runs too. `xargs` is recorded where it stands as a wrapper
# (`xargs_wrappers`), because stepping over it is not enough: it adds
# operands this string does not hold. See `XARGS_MSG` and
# `check_gated_command`. Its own options are read as well, so that the
# command it runs is known and the words after that command are its
# arguments rather than names (see the xargs option reading below).
#
# The cost is a backtick assignment (`X=\`date\``): the split ends the word
# `X=` at the backtick, and the backtick then opens in command position. The
# `$(...)` spelling of the same assignment is not affected. A glob or a `$`
# in an argument after a wrapper (`timeout 60 find . -name '*.sh'`) is
# refused too; without the wrapper it is not.
# The wrapper options, by wrapper and detached spelling, that take their
# value as the *next* word rather than attached to the option itself. Only
# the detached spelling needs an entry: `-uNAME`, `--unset=NAME` and
# `--chdir=DIR` are one word already, and the dash-prefix test below steps
# over them like any other option. Without this, the value word -- `X` in
# `timeout -s X ...`, `L` in `stdbuf -o L ...`, `5` in `nice -n 5 ...`,
# `UNUSED` in `env -u UNUSED ...` -- was read as the command name: it
# matched no GATED_PREFIXES row and was not `git`, so a leading assignment
# after it stood behind a command that had already been "named" and the
# environment refusal never fired (review on arch-bootc#334).
wrapper_option_takes_value() {
  local wrapper="$1" option="$2"
  case "${wrapper}:${option}" in
  env:-u | env:--unset | env:-C | env:--chdir) return 0 ;;
  nice:-n | nice:--adjustment) return 0 ;;
  timeout:-s | timeout:--signal | timeout:-k | timeout:--kill-after) return 0 ;;
  stdbuf:-i | stdbuf:--input | stdbuf:-o | stdbuf:--output | stdbuf:-e | stdbuf:--error) return 0 ;;
  xargs:-I | xargs:--replace | xargs:-L | xargs:--max-lines | xargs:-n | xargs:--max-args | \
    xargs:-P | xargs:--max-procs | xargs:-s | xargs:--max-chars | xargs:-a | xargs:--arg-file | \
    xargs:-d | xargs:--delimiter | xargs:-E | xargs:--eof) return 0 ;;
  sudo:-u | sudo:--user | sudo:-g | sudo:--group | sudo:-h | sudo:--host | \
    sudo:-p | sudo:--prompt | sudo:-C | sudo:--close-from | sudo:-T | sudo:--command-timeout | \
    sudo:-R | sudo:--chroot) return 0 ;;
  doas:-u | doas:-C) return 0 ;;
  esac
  return 1
}

# The wrappers this scan steps over to find the name, by the name bash would
# run. `time` is here for its path spellings only: the bare word is bash's
# keyword and is read above that, while `/usr/bin/time` is the external
# program, which runs its arguments like any wrapper here, so
# `/usr/bin/time shellcheck tests/run-tests.sh >cosign.pub` is shellcheck's
# redirection (review on #339); its `-p` is an option like any other.
is_wrapper() {
  case "$1" in
  command | builtin | exec | env | nohup | noglob | nice | xargs | timeout | stdbuf | sudo | doas | time) return 0 ;;
  esac
  return 1
}

# Whether a word in a name position is spelled literally: no `$`, backtick,
# `*` or `?`, no extglob pattern (`/usr/bin/g@(i)t` is git once `shopt -s
# extglob` is on), no `[` other than the `[` and `[[` commands themselves,
# and no brace bash would expand.
name_is_literal() {
  local raw="$1" word="$2"
  [[ "${raw}" == *'$'* || "${raw}" == *'`'* || "${raw}" == *'*'* || "${raw}" == *'?'* ]] && return 1
  word_has_extglob "${raw}" && return 1
  brace_would_expand "${raw}" && return 1
  [[ "${raw}" == *'['* && "${word}" != '[' && "${word}" != '[[' ]] && return 1
  return 0
}

# GNU findutils' and uutils' xargs short options, clustered the way getopt
# allows (`-0rn1`). Returns non-zero at a letter it does not know, and at an
# optional-value letter (`-e`, `-i`, `-l`) with no value attached, which the
# two implementations read differently. Sets `xargs_optarg` when a letter
# that takes a value ends the word, so the value is the next word.
xargs_short_options() {
  local cluster="${1#-}" i
  for ((i = 0; i < ${#cluster}; i++)); do
    case "${cluster:i:1}" in
    0 | o | p | r | t | x) ;;
    a | d | E | I | L | n | P | s)
      ((i + 1 < ${#cluster})) || xargs_optarg=1
      return 0
      ;;
    e | i | l)
      ((i + 1 < ${#cluster}))
      return
      ;;
    *) return 1 ;;
    esac
  done
  return 0
}

# Whether a word is one of GNU env's spellings of -C: `-C`, `-CDIR`, a
# cluster such as `-iC`, `--chdir`, `--chdir=DIR`, or any prefix of --chdir
# from --c. Only the letters that take no value (-0, -i, -v) can stand before
# the C in a cluster; after -u, -S or -a the rest of the word is that option's
# value.
is_env_chdir_option() {
  local env_option="${1%%=*}"
  [[ "$1" =~ ^-[0iv]*C ]] || { ((${#env_option} >= 3)) && [[ --chdir == "${env_option}"* ]]; }
}

command_word_pending=1 # the next word of this command may be its name
after_time=0           # the last name-position word was `time`, whose -p may follow
after_wrapper=0        # a wrapper ran: every remaining word may be the name
command_names=()       # 1 at each index that names, or may name, a command
xargs_wrappers=()      # 1 at each index where `xargs` runs the rest of its command
argv0_words=()         # 1 at each exec/env option that sets the zeroth argument
chdir_words=()         # 1 at each env option that changes the directory
exec_names=()          # 1 at each `exec` that stands where a command name does
xargs_state=0          # 1: xargs's own options are being read; 2: after its `--`
xargs_optarg=0         # the next word is the value of an xargs option
xargs_command_idx=-1   # the word xargs runs, once its options are read
wrapper_name=''
# 1 while the previous word was a wrapper option that takes a separate value
# word; that next word is neither a name nor an assignment.
wrapper_value_pending=0
# 1 after `timeout` is recognised, until its own mandatory DURATION operand
# is consumed: `timeout [OPTION] DURATION COMMAND` takes a positional
# argument no dash marks, so the option scan below cannot skip it as an
# option's value, and unconsumed it was read as the command name --
# `timeout -s TERM 60 GIT_EXTERNAL_DIFF=/tmp/evil git diff HEAD` named `60`
# and neither the later `git` nor the assignment ahead of it was checked. No
# other wrapper here has a positional word of its own before its command.
wrapper_positional_pending=0
in_backtick=0
name_stack=() # the outer command's state, while a `$(...)` is being read
function_name_next=0 # `function` was just read: the next word is the definition's name
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  case "${kinds[idx]}" in
  sep)
    function_name_next=0
    # A `$(...)` substitution is a nested command: its own words are held
    # to the rule, and the command around it resumes where it left off, so
    # `>$(printf x) git diff HEAD` still finds its name at `git` and
    # `echo $(date) *.sh` does not read `*.sh` as a name.
    # shellcheck disable=SC2016 # the literal `$(` is the separator's name
    if [[ "${words[idx]}" == '$(' ]]; then
      name_stack+=("${command_word_pending} ${after_wrapper} ${wrapper_value_pending} ${wrapper_positional_pending} ${xargs_state} ${xargs_optarg} ${wrapper_name}")
      command_word_pending=1
      after_wrapper=0
      wrapper_name=''
      wrapper_value_pending=0
      wrapper_positional_pending=0
      xargs_state=0
      xargs_optarg=0
      continue
    fi
    if [[ "${words[idx]}" == '$)' ]] && ((${#name_stack[@]})); then
      read -r command_word_pending after_wrapper wrapper_value_pending wrapper_positional_pending xargs_state xargs_optarg wrapper_name <<<"${name_stack[-1]}"
      unset 'name_stack[-1]'
      continue
    fi
    if [[ "${words[idx]}" == '`' ]]; then
      if ((in_backtick)); then
        # Closing: the command that contained the substitution has its name.
        in_backtick=0
        command_word_pending=0
        after_wrapper=0
        wrapper_name=''
        wrapper_value_pending=0
        wrapper_positional_pending=0
        xargs_state=0
        xargs_optarg=0
        continue
      fi
      ((command_word_pending)) && refuse "${CMD_MSG}"
      in_backtick=1
    fi
    command_word_pending=1
    after_wrapper=0
    after_time=0
    wrapper_name=''
    wrapper_value_pending=0
    wrapper_positional_pending=0
    xargs_state=0
    xargs_optarg=0
    continue
    ;;
  target) continue ;;
  *) ;;
  esac
  ((command_word_pending)) || continue
  raw_word="${raw_words[idx]}"
  word="${words[idx]}"
  # `function NAME { body; }`: the keyword and the name belong to the
  # definition, and the body's first word is where a name stands, as after
  # `NAME() {`. Read as a command called `function`, the header hid every
  # name in the body, so `function f { cd /tmp; }; f; git diff -- x .env`
  # moved the directory unseen while the `f() { cd /tmp; }` spelling was
  # refused.
  if ((function_name_next)); then
    function_name_next=0
    continue
  fi
  if [[ "${raw_word}" == function ]] && ((after_wrapper == 0)); then
    function_name_next=1
    continue
  fi
  # The word right after a wrapper option that takes a separate value
  # (`env -u NAME`, `timeout -s TERM`, `nice -n 5`, `stdbuf -o L`, ...) is
  # that value, not a word of the command the wrapper runs. Consuming only
  # the option itself and not this word left it to fall through to the
  # command-name test below: `env -u UNUSED GIT_EXTERNAL_DIFF=/tmp/evil git
  # diff HEAD~1` read `UNUSED` as the command name, which matched no
  # GATED_PREFIXES row and was not `git`, so neither the later `git` nor
  # the `GIT_EXTERNAL_DIFF=` assignment ahead of it was ever checked
  # (review on arch-bootc#334). `after_wrapper` and `wrapper_name` are left
  # exactly as they were: the word after this one is still the wrapper's
  # own name search, not the wrapper's again.
  if ((wrapper_value_pending)); then
    wrapper_value_pending=0
    continue
  fi
  # `timeout`'s own DURATION, consumed once its dash-prefixed options (if
  # any) are behind it: the first word that is not itself one of those
  # options is it, whatever it looks like (`60`, `0.5`, `2m`).
  if ((wrapper_positional_pending)) && [[ "${word}" != -* ]]; then
    wrapper_positional_pending=0
    continue
  fi
  # xargs's own options and their values, read so that the command xargs
  # runs is known: it is the first word after them, and the words after it
  # are that command's arguments rather than names. Read as a chain of name
  # candidates, `git ls-files | xargs grep -l git` and `git ls-files | xargs
  # rg shellcheck` were refused as a git and a shellcheck run, when xargs
  # runs grep and rg there (review on aurora-zfs-simple#224). Read here,
  # before the assignment and keyword tests below, which would take the
  # value in `-I if` or `-I A=1` for a word of their own and hand the value's
  # slot to the command after it. Held to the literal test all the same: bash
  # splits an unquoted `$X` in `-n$X` into more words. An option GNU
  # findutils and uutils do not both read the same way (`--max-lines 1`, a
  # bare `-i`), one neither has (`-J`), or an abbreviated long option leaves
  # the older reading in place: every later word may be the name.
  if ((xargs_optarg)); then
    name_is_literal "${raw_word}" "${word}" || refuse "${CMD_MSG}"
    xargs_optarg=0
    continue
  fi
  if ((xargs_state == 1)) && [[ "${word}" == -?* ]]; then
    name_is_literal "${raw_word}" "${word}" || refuse "${CMD_MSG}"
    case "${word}" in
    --)
      xargs_state=2
      continue
      ;;
    --arg-file | --delimiter | --max-args | --max-procs | --max-chars | --process-slot-var)
      xargs_optarg=1
      continue
      ;;
    --arg-file=* | --delimiter=* | --max-args=* | --max-procs=* | --max-chars=* | \
      --process-slot-var=* | --eof=* | --replace=* | --max-lines=* | --null | \
      --open-tty | --interactive | --no-run-if-empty | --verbose | --exit | --show-limits)
      continue
      ;;
    --*) ;;
    *) xargs_short_options "${word}" && continue ;;
    esac
    xargs_state=0 # not an option this reads: every later word may be the name
  fi
  if ((xargs_state)); then
    xargs_state=0
    xargs_command_idx=${idx}
  fi
  if ((after_time)) && [[ "${word}" == '-p' || "${word}" == '--' ]]; then
    continue # time's own option (review on arch-bootc#322); the name is still to come
  fi
  after_time=0
  # An assignment, in either of bash's two operators: `+=` appends, and
  # appending to an unset variable creates it, so it is not a narrower case of
  # `=`. The test reads the word with its quotes removed: bash reads
  # `'NAME'=value cmd` as a *command* named `NAME=value` rather than as an
  # assignment, while `env 'NAME'=value cmd` does set NAME, since env reads its
  # argv after the shell has removed the quotes. Calling both an assignment
  # over-refuses the first -- a command name no PATH entry answers to -- and
  # catches the second.
  if [[ "${word}" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]]; then
    continue # an assignment; the name is still to come
  fi
  case "${word}" in
  time)
    after_time=1 # `time -p CMD`: the option is time's, not the name
    continue
    ;;
  '{' | '}' | '!' | if | then | else | elif | fi | do | done | while | until | coproc)
    continue # a keyword; the name is still to come
    ;;
  *) ;;
  esac
  if [[ "${wrapper_name}" == env ]] &&
    [[ "${raw_word}" =~ ^-[^-]*S || "${raw_word}" == --split-string* ]]; then
    refuse "${CMD_MSG}"
  fi
  # bash starts as a login shell when its zeroth argument begins with `-`,
  # which is what exec's -l puts there, and what exec -a and env -a
  # (--argv0) can set: `exec -l bash -n tests/run-tests.sh` and `exec -a
  # -bash bash -n ...` read ~/.bash_profile and print the line a syntax
  # error in it stands on, the read `bash -n -l` is refused for, with no
  # `-l` among bash's own words (review on aurora-zfs-simple#237). Marked
  # here, where the wrapper is known, and refused in front of a gated bash
  # below. Any exec option carrying an `l` or an `a` counts, whatever the
  # value: `exec -a bash` sets no dash, and refusing it costs a spelling
  # nobody needs.
  # Claude Code does not step over exec or env before it matches an allow
  # row, so these spellings prompt today; they are refused so that this
  # gate does not rest on that.
  if [[ "${wrapper_name}" == exec && "${raw_word}" =~ ^-[^-]*[al] ]] ||
    [[ "${wrapper_name}" == env && ("${raw_word}" =~ ^-[^-]*a || "${raw_word}" == --argv0*) ]]; then
    argv0_words[idx]=1
  fi
  # `env -C DIR` (`-CDIR`, `--chdir DIR`, `--chdir=DIR`, any prefix of
  # --chdir from --c, or a cluster such as `-iC`) starts the command it runs
  # in DIR: the shell's `cd DIR &&` and git's `-C DIR` in one option, and
  # `env -C /tmp git diff -- x .env` printed /tmp/.env past the operand
  # checks, which resolve paths against the checkout. Marked here and
  # refused once the command env runs is known to be git or an allow-listed
  # one, since `env -C dir ls` reaches nothing this gate covers. Only the
  # letters that take no value (-0, -i, -v) can stand before the C in a
  # cluster; after -u, -S or -a the rest of the word is that option's value.
  if [[ "${wrapper_name}" == env ]] && is_env_chdir_option "${word}"; then
    chdir_words[idx]=1
  fi
  name_is_literal "${raw_word}" "${word}" || refuse "${CMD_MSG}"
  # A wrapper, found by its last path component once the word is known to be
  # literal, cut at `\` as well as at `/`, which is where Claude Code's
  # matcher cuts it (`replace(/^.*[\\/]/,"")`): the permission layer steps
  # over a wrapper written as any path and matches the allow row against
  # the words after it. Compared on the whole word, `git status;
  # /usr/bin/xargs git diff` read `/usr/bin/xargs` as the name, so the git
  # behind it reached no scan (review on zfs-kinoite-complex#235). The
  # component is read from the word bash hands on, from the word with its
  # quotes removed but its backslashes kept, and from the word as typed,
  # since `'./shim\nohup'` is a file named `shim\nohup` to bash and `nohup`
  # to the matcher, and an unquoted `/usr/bin\timeout` is `/usr/bintimeout`
  # to bash -- not found, though bash has already opened any redirection
  # target -- and `timeout` to the matcher (review on sensi#259).
  #
  # Only a word typed exactly as the bare name, `/usr/bin/NAME` or
  # `/bin/NAME` is stepped over, compared as typed so no quote or backslash
  # can make bash and the matcher read it apart. Any other path to a wrapper
  # -- `./shim/nohup`, `/tmp/timeout`, an agent-made file -- runs the file
  # at that path, which can be anything, while the allow rule approved only
  # the words after it, so it is refused outright (review on
  # atomic-image-builder#438); a quoted or escaped bare name (`'nohup'`,
  # `\nohup`) is refused with it, which costs nothing a session needs.
  # Checked after the literal test, so `$D/env` is still refused as a name
  # built at runtime.
  wrapper_base=''
  for wrapper_spelling in "${word}" "${raw_word//[\'\"]/}" "${raw_word}"; do
    is_wrapper "${wrapper_spelling##*[/\\]}" && wrapper_base="${wrapper_spelling##*[/\\]}"
  done
  if [[ -n "${wrapper_base}" ]]; then
    case "${raw_word}" in
    "${wrapper_base}" | "/usr/bin/${wrapper_base}" | "/bin/${wrapper_base}") ;;
    *) refuse "${WRAPPER_PATH_MSG}" ;;
    esac
    after_wrapper=1
    wrapper_name="${wrapper_base}"
    # An exec that names its command, read by the exec-write pass below.
    [[ "${wrapper_name}" == exec ]] && exec_names[idx]=1
    [[ "${wrapper_name}" == timeout ]] && wrapper_positional_pending=1
    if [[ "${wrapper_name}" == xargs ]]; then
      xargs_wrappers[idx]=1
      xargs_state=1
    fi
    continue
  fi
  # A literal path to git, or to the first word of a gated prefix, reaches
  # the same tool, and is rewritten so every rule the bare name opens applies:
  # `/usr/bin/shellcheck ./.env` printed the file back, `/usr/bin/bash -n -v
  # .env` printed it and `/usr/bin/podman images >cosign.pub` truncated the
  # trust anchor, while each bare spelling was refused (#586). No allow rule
  # matches the path spelling, but bypass and auto modes prompt for nothing.
  if [[ "${word}" == */* ]]; then
    case "${word##*/}" in
    git | shellcheck | bash | podman | findmnt | df)
      raw_words[idx]="${word##*/}"
      words[idx]="${word##*/}"
      ;;
    *) ;;
    esac
  fi
  # A dash-prefixed word after a wrapper is the wrapper's own option, not the
  # name of the command it runs. It is still held to the literal-name test
  # above -- that is what refuses `command -- $G` -- but it must not be taken
  # for the name, or the environment scan below stops looking for an
  # assignment one word early: `env -i GIT_EXTERNAL_DIFF=/tmp/evil git diff
  # HEAD` read `-i` as the name, so the assignment after it was a word of a
  # command that had already been named, and the refusal never fired. Where
  # that option is documented to take a separate value word of its own, that
  # value word is consumed the same way, via wrapper_value_pending, so it is
  # never read as the name either.
  if ((after_wrapper)) && [[ "${word}" == -* ]]; then
    wrapper_option_takes_value "${wrapper_name}" "${word}" && wrapper_value_pending=1
    continue
  fi
  command_names[idx]=1
  # The command xargs runs, when it is not a wrapper, keyword or assignment
  # (each of which went on above): the words after it are its arguments.
  ((idx == xargs_command_idx)) && after_wrapper=0
  ((after_wrapper)) || command_word_pending=0
done

# Whether the shell opens a redirection's target for writing. Every operator
# with a `>` in it does -- `>`, `>>`, `>|`, `&>`, `&>>`, and `<>`, which
# opens read-write and creates the file -- and so does `>&` when its target
# is a path: `>&file` is bash's older spelling of `&>file`. The exception is
# a target that names a descriptor: `>&1`, `2>&1` and `>&-` duplicate or
# close a descriptor and touch no path. `2>&file` is an "ambiguous redirect"
# error in bash and writes nothing, and is refused anyway -- the rule is the
# operator and the target's shape, not a model of bash's error paths. `<`,
# `<<`, `<<<` and `<&` open nothing for writing.
redirection_writes_a_path() {
  local op="$1" target="$2"
  [[ "${op}" == *'>'* ]] || return 1
  if [[ "${op}" == *'&' ]]; then
    [[ "${target}" =~ ^[0-9]+$ || "${target}" == '-' ]] && return 1
  fi
  return 0
}

# From a `git` word to the end of *that command*: the scope opens at `git`
# and closes at the next separator, so `git diff HEAD | jq '{a,b}'` leaves
# the jq program alone while `git log -1; git diff {a,b}` and `echo x | git
# diff {a,b}` are each refused at their own `git`. A redirection does not
# close it: `git log 2>&1 --outpu{t,t}=FILE` is one command, and the brace
# in it is git's. This is narrower than the `in_git` latch below, which holds
# to the end of the string, and can be: that latch guards the `--output`
# test, which is kept wide on purpose. The word is compared with
# its quotes removed so `'git'` opens the scope as `git` does; a `git`
# assembled from an expansion (`g{i,i}t`) matches no allow rule and prompts on
# its own.
#
# The same scope decides the output redirections: bash attaches a redirection
# to the simple command it is written in, so `git diff HEAD >cosign.pub` is
# git's and `echo x >out; git diff HEAD` and `git diff HEAD | jq . >out` are
# not -- those are decided by whatever rule covers `echo` and `jq`, the way
# `git diff HEAD | tee cosign.pub` already is. Bash also lets a redirection
# *precede* the command name -- `>cosign.pub git diff HEAD` is the same
# command as `git diff HEAD >cosign.pub`, and `git status; >cosign.pub git
# diff HEAD` truncated the trust anchor while a scope that opened at the
# `git` word had not yet seen the target (review on #317). So a writing
# target seen before any `git` word of its command is carried until the
# command's name is known, and refused if that name turns out to be git --
# a `git` the command-name scan above marked as naming its command, so
# `>out printf %s git` stays printf's own. A
# brace found anywhere in the string wins the refusal: an expanding brace
# means the words here are not the words git would receive, and that message
# is the one to act on first.
#
# The same scope refuses a word that begins with an unquoted `~`: bash
# expands it to `$HOME` before git runs, and the operand scan below, which
# reads the quote-stripped spelling, resolved the literal `~` inside the
# checkout and let `git diff -- ~/.aws/credentials ~/.bashrc` through. The
# test is on the word as typed, so `'~/x'` and `\~/x`, which bash leaves
# alone, are not refused. A redirection's target is not a word of git's and
# is decided here by the redirection rule instead.
raw_in_git=0
writing_redirect=0
prefix_writing_redirect=0 # a writing target seen before this command's git word
scope_stack=()            # the outer command's state, while a `$(...)` is being read
for ((idx = 0; idx < ${#raw_words[@]}; idx++)); do
  if [[ "${kinds[idx]}" == sep ]]; then
    # A `$(...)` substitution is a nested command; the scope of the command
    # around it, and a writing target waiting for that command's name, are
    # saved at the `$(` and restored at its `)` rather than reset.
    # shellcheck disable=SC2016 # the literal `$(` is the separator's name
    if [[ "${words[idx]}" == '$(' ]]; then
      scope_stack+=("${raw_in_git} ${prefix_writing_redirect}")
    elif [[ "${words[idx]}" == '$)' ]] && ((${#scope_stack[@]})); then
      read -r raw_in_git prefix_writing_redirect <<<"${scope_stack[-1]}"
      unset 'scope_stack[-1]'
      continue
    fi
    raw_in_git=0
    prefix_writing_redirect=0
    continue
  fi
  raw_word="${raw_words[idx]}"
  if ((raw_in_git)); then
    if brace_would_expand "${raw_word}" ||
      [[ "${raw_word}" == '<(' || "${raw_word}" == '>(' ]]; then
      refuse "${BRACE_MSG}"
    fi
    if [[ "${kinds[idx]}" == word && "${raw_word}" == '~'* ]]; then
      refuse "${TILDE_MSG}"
    fi
    # The same rewrite by another route: a glob is one word here and however
    # many files match at git, so `git diff ./cosign.*` is one operand to the
    # scan below and two to git, which is the plain-file read. A redirection's
    # target is not a word git receives and is decided by the redirection
    # rules instead.
    if [[ "${kinds[idx]}" == word ]] && ((${globs[idx]:-0})); then
      refuse "${GLOB_MSG}"
    fi
    if [[ "${kinds[idx]}" == target ]] &&
      redirection_writes_a_path "${redirects[idx]}" "${words[idx]}"; then
      writing_redirect=1
    fi
  elif [[ "${kinds[idx]}" == target ]] &&
    redirection_writes_a_path "${redirects[idx]}" "${words[idx]}"; then
    prefix_writing_redirect=1
  fi
  if [[ "${kinds[idx]}" == word && "${words[idx]}" == "git" ]]; then
    raw_in_git=1
    ((prefix_writing_redirect)) && ((${command_names[idx]:-0})) && writing_redirect=1
  fi
done
((writing_redirect)) && refuse "${REDIRECT_MSG}"

# The whole string with quoting removed, for the one test that is a substring
# match rather than a word: the shell removes quotes and backslashes on the
# way to git, so `--no-'index'` and `--no-\index` both reach it as
# `--no-index`.
normalized="${command_string//[\'\"\\]/}"

case "${normalized}" in
*--no-index*) refuse "${DIFF_MSG}" ;;
*) ;;
esac

# Git's path_inside_repo, which decides on the *spelling* rather than on where
# the path ends up. That distinction is the whole of this function, and folding
# `..` before the comparison gets it backwards: `git diff --
# ../<checkout>/cosign.key -` names a file inside this repository by a route
# that leaves it and comes back, git's test calls that outside and enters the
# plain-file mode, and a gate that resolved the path first saw a tidy in-tree
# path and allowed it -- reading a denied path with two operands that both look
# local. So every `..` component and the stdin operand `-` count as outside
# here, before anything is normalized. This also refuses some ordinary
# pathspecs (e.g. tests/../AGENTS.md); use a direct inside spelling instead.
# A leading `~` counts as outside too: to bash that is a home directory, never
# a path under this checkout, and resolving the literal put
# `~/.aws/credentials` inside the tree.
# Then both lexical and symlink-resolved containment are required: -s alone
# does not follow symlinks, while resolution alone admits an outside alias
# back inside. Anything this cannot decide -- no working tree here, no realpath
# on the host -- counts as outside, so the gate refuses rather than guesses.
path_inside_worktree() {
  local candidate toplevel
  [[ "$1" == "-" || "$1" == '~'* || "/$1/" == */../* ]] && return 1
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  candidate="$(realpath -m -s -- "$1" 2>/dev/null)" || return 1
  [[ "${candidate}" == "${toplevel}" || "${candidate}" == "${toplevel}"/* ]] || return 1
  candidate="$(realpath -m -- "$1" 2>/dev/null)" || return 1
  [[ "${candidate}" == "${toplevel}" || "${candidate}" == "${toplevel}"/* ]]
}

# The shapes `.claude/settings.json` denies the Read tool. Inside the working
# tree is not enough on its own: `cosign.key` and a `.env` live there, and they
# are the two files those rules exist for.
denied_read_shape() {
  case "${1##*/}" in
  cosign.key | cosign.key.* | .env | .env.* | *.pem | *.p12 | id_rsa | id_ed25519) return 0 ;;
  *) ;;
  esac
  return 1
}

# Whether bash would rewrite this word, as typed, into something other than
# the quote-stripped spelling the operand scan checks: an unquoted `~` at the
# start (tilde expansion to $HOME), an unquoted `*`, `?` or `[` anywhere
# (pathname expansion), a `$` or backtick anywhere (any expansion; a quoted
# `$` inside double quotes still expands, and a single-quoted one is refused
# as the price of not modelling that), a brace bash would expand, or a process
# substitution. Quote state is tracked so that `'tests/*.sh'` is the literal
# word bash would pass; a backslash escapes the next character.
word_bash_would_rewrite() {
  local raw="$1"
  [[ "${raw}" == *'$'* || "${raw}" == *'`'* ]] && return 0
  [[ "${raw}" == '<(' || "${raw}" == '>(' ]] && return 0
  brace_would_expand "${raw}" && return 0
  word_bash_would_glob "${raw}"
}

# The pathname half of `word_bash_would_rewrite` on its own: an unquoted
# leading `~`, an unquoted `*`, `?` or `[`, or an extglob pattern, which the
# reader keeps inside its word. The podman check pairs it with
# the quote-aware `word_brace_would_expand`, since the quote-blind brace test
# above would refuse a `--format` Go template.
word_bash_would_glob() {
  local raw="$1" quote='' escaped=0 i ch
  word_has_extglob "${raw}" && return 0
  for ((i = 0; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    if ((escaped)); then
      escaped=0
      continue
    fi
    if [[ -n "${quote}" ]]; then
      if [[ "${ch}" == "${quote}" ]]; then
        quote=''
      elif [[ "${quote}" == '"' && "${ch}" == $'\\' ]]; then
        escaped=1
      fi
      continue
    fi
    case "${ch}" in
    $'\\') escaped=1 ;;
    "'" | '"') quote="${ch}" ;;
    '~') ((i == 0)) && return 0 ;;
    '*' | '?' | '[') return 0 ;;
    *) ;;
    esac
  done
  return 1
}

# Whether bash would brace-expand this word as typed. `brace_would_expand`
# reads the word with its quotes and refuses a fully quoted brace as its
# price; podman cannot pay that price, because `--format` takes a Go template
# that is nothing but braces and a comma-separated one (`'{{.Id}},{{.Name}}'`)
# is an ordinary listing (review on #262). Bash expands a brace only when the
# `{`, the `}` and a `,` or `..` between them are all unquoted, so this walks
# the word with the quote state `word_bash_would_rewrite` tracks and looks
# only at the unquoted characters. `${` is refused elsewhere as a `$`.
word_brace_would_expand() {
  local raw="$1" quote='' escaped=0 i ch unquoted_run=''
  for ((i = 0; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    if ((escaped)); then
      escaped=0
      continue
    fi
    if [[ -n "${quote}" ]]; then
      if [[ "${ch}" == "${quote}" ]]; then
        quote=''
      elif [[ "${quote}" == '"' && "${ch}" == $'\\' ]]; then
        escaped=1
      fi
      continue
    fi
    case "${ch}" in
    $'\\') escaped=1 ;;
    "'" | '"') quote="${ch}" ;;
    *) unquoted_run+="${ch}" ;;
    esac
  done
  [[ "${unquoted_run}" == *'{'*','*'}'* || "${unquoted_run}" == *'{'*..*'}'* ]]
}

# Whether a `<` redirection would feed a shellcheck invocation a file the
# operand scan would have refused as an operand. ShellCheck reads standard
# input for a `-` operand and prints the source line above every diagnostic,
# so `shellcheck - < .env` is the same read as `shellcheck ./.env` with the
# path moved behind the operator, where the operand scan does not look
# (issue #323). The three tests are that scan's own, in its order: a word bash
# would rewrite is not the path bash would open, and the rest must resolve
# inside the working tree and carry none of the deny shapes.
#
# Two targets are not paths this has anything to say about. `/dev/null` prints
# nothing back and is how a session says "no stdin". A process substitution
# (`< <(...)`) runs a command of its own, which `GATED_SUBST_MSG` refuses with
# the message that names it; the word here is the `<(` opening, not a file.
#
# Only a bare `<` reaches this. `<<` takes a here-document delimiter and
# `<<<` a here-string's content -- neither names a file, and neither can be
# made to without a substitution, which is refused before this runs -- while
# `<&` duplicates a descriptor and `<>` opens for writing, which
# `redirection_writes_a_path` already decides.
reading_target_refused() {
  local raw="$1" target="$2"
  [[ "${target}" == '/dev/null' ]] && return 1
  [[ "${raw}" == '<(' || "${raw}" == '>(' ]] && return 1
  word_bash_would_rewrite "${raw}" && return 0
  path_inside_worktree "${target}" || return 0
  denied_read_shape "${target}"
}

# The same write, reached by the allow-listed commands that are not git.
#
# Everything above is scoped to a `git` word (and the operand tests to a
# `shellcheck` one), and the write primitive is not git's alone.
# `.claude/settings.json` allows six other command prefixes with a trailing
# `*` -- "this command with any arguments" -- and an output redirection is
# part of the string that rule matches, so the shell opens the target before
# the command runs and nothing prompts: `shellcheck tests/run-tests.sh
# >cosign.pub` truncates the trust anchor before a line is linted, and the
# file stays empty when shellcheck then fails; `podman images
# >.claude/settings.json` overwrites the file that holds these rules. The
# `Read(...)` deny rows gate the Read tool and say nothing about it, exactly
# as they say nothing about `git diff HEAD >cosign.pub`.
#
# One of those commands also carries a flag that undoes its read-only mode.
# `bash -n` is allowed because `-n` reads a script without running it, and
# bash lets a later `+n` (or `+o noexec`) on the same command line turn the
# option back off, so `bash -n +n -c 'cat ./cosign.key'` ran the command --
# the allow rule matches the `bash -n` prefix and the `+n` is the rest of the
# string. A word beginning with `+` in a `bash -n` invocation is refused, and
# so is a brace, a glob, a `$` or a backtick in one of its words, because
# `{+,+}n` is the rebuild that reopened the git half of this gate twice and
# `?n` beside a file named `+n` is the same rebuild by pathname expansion.
#
# And `-n` stops bash running the script, not reading it out (issue #345).
# `bash -n -v ./cosign.key` printed the key: `-v` prints every line bash
# reads, and nothing about `-n` stops it. So the options that print or copy
# what bash reads are refused in a `bash -n` invocation, read the way bash
# reads its own, and the script it opens -- an operand, or its stdin when
# none is named -- is held to the shellcheck operand test. The option scan
# at the end of the loop below says which options and why.
#
# The patterns below are the allow rows ending in `*` other than git's,
# spelled as the settings file spells them, because the two shapes match
# differently: `shellcheck *` and `findmnt *` name the command and then
# anything, while `podman images*` and `df -T*` also match a longer last
# word, so `df -Th >cosign.pub` is allowed on the `df -T*` row and has to be
# gated on it. The git rows are covered by the scan above, which refuses an
# output redirection in every git invocation, `git status` and `git ls-files`
# included. The exact rows (`just test`, `./tests/run-tests.sh`, the virsh
# inventories) carry no `*`, so a redirection makes the string match no row
# and Claude Code prompts. tests/test-gate-git-diff.sh derives this list from
# the settings file rather than restating it, so a rule added there fails
# that suite until it is listed here.
GATED_PREFIXES=(
  'shellcheck *'
  'bash -n *'
  'podman images*'
  'podman ps*'
  'findmnt *'
  'df -T*'
)

# Whether the words of a command so far, space-joined, are what one of the
# rows above matches: `shellcheck` alone for `shellcheck *` (the rest of the
# string may be the redirection), and any continuation of `df -T` for
# `df -T*`.
command_is_gated() {
  local joined="$1" rule prefix
  for rule in "${GATED_PREFIXES[@]}"; do
    prefix="${rule%\*}"
    if [[ "${rule}" == *' *' ]]; then
      [[ "${joined}" == "${prefix% }" ]] && return 0
    else
      [[ "${joined}" == "${prefix}"* ]] && return 0
    fi
  done
  return 1
}

# Whether the words so far can still grow into one of the prefixes above:
# `bash` can (`bash -n`), `-p` cannot. After a wrapper such as `command`
# every following word may be the name, and the wrapper's own options come
# first (`command -p bash -n +n -c ...`, review on arch-bootc#322), so a
# prefix that can no longer match is dropped when the next candidate name
# arrives rather than kept as a name that was never one.
prefix_could_match() {
  local joined="$1" rule
  for rule in "${GATED_PREFIXES[@]}"; do
    [[ "${rule}" == "${joined} "* ]] && return 0
  done
  return 1
}

# Whether the directory change this command makes may leave the checkout.
# `cmd_dir` is the builtin (cd, pushd or popd) and `cmd_dir_words` and
# `cmd_dir_raws` its operands, as split and as typed. It is the shell's
# spelling of `git -C DIR` and `env -C DIR`: every operand check here resolves
# paths against the checkout, so `cd /some/dir && git diff -- a.env b` passed
# as two in-tree operands while git ran outside any repository and printed
# both files. A change stays inside only when its one operand is the project
# root (a literal path to it, or `$CLAUDE_PROJECT_DIR`) or a literal relative
# path with no `..` component whose real path is inside the checkout, symlinks
# resolved. Anything this cannot read as a literal path leaves: no operand
# (HOME), `-` (OLDPWD), an option, a `~`, a `$`, a backtick or a glob, a
# substitution in the command, and every `popd`, which returns to a directory
# this string does not name. With CDPATH set, bash searches it for a relative
# name that does not start with `./`, so those leave too.
dirchange_leaves() {
  local target raw root resolved
  [[ "${cmd_dir}" == popd ]] && return 0
  ((cmd_subst)) && return 0
  ((${#cmd_dir_words[@]} == 1)) || return 0
  target="${cmd_dir_words[0]}"
  raw="${cmd_dir_raws[0]}"
  # shellcheck disable=SC2016 # the literal spellings of the variable are what is matched
  case "${raw}" in
  '$CLAUDE_PROJECT_DIR' | '"$CLAUDE_PROJECT_DIR"' | '${CLAUDE_PROJECT_DIR}' | '"${CLAUDE_PROJECT_DIR}"') return 1 ;;
  *) ;;
  esac
  [[ -n "${target}" && "${target}" != -* && "${target}" != +* ]] || return 0
  # shellcheck disable=SC2016 # the literal `$` and backtick are what is tested
  case "${raw}" in
  *'$'* | *'`'* | *\\* | *'~'* | *'*'* | *'?'* | *'['* | *'{'* | *'('* | *'!'*) return 0 ;;
  *) ;;
  esac
  root="$(pwd -P 2>/dev/null)" || return 0
  if [[ "${target}" == /* ]]; then
    resolved="$(realpath -m -- "${target}" 2>/dev/null)" || return 0
    [[ "${resolved}" == "${root}" ]] && return 1
    return 0
  fi
  [[ "/${target}/" == */../* ]] && return 0
  # The real path below is read from the disk as it is before the string
  # runs, so `ln -s / t && cd t` resolved `t` as a missing name inside the
  # checkout while bash followed the link the string had just made, out of it
  # (`dir-change-new-symlink` in the shared corpus). Any earlier command may
  # make, rename or replace a directory (`ln -s`, `mv`, `cp -s`, a checkout),
  # so after one a relative target leaves too. The project root, spelled out
  # above, still stays.
  ((dirs_changed)) && return 0
  if [[ "${target}" != ./* && ( -n "${CDPATH-}" || "${command_string}" == *CDPATH* ) ]]; then
    return 0
  fi
  resolved="$(realpath -m -- "${root}/${target}" 2>/dev/null)" || return 0
  [[ "${resolved}" == "${root}" || "${resolved}" == "${root}"/* ]] && return 1
  return 0
}

# `dirchange_leaves` for a command that runs again (see `check_rerun_group`).
# A loop's `for`, a function's header and a builtin that makes no directory
# stand in front of nearly every such change, so here they do not make a
# relative target leave: `for i in 1 2; do git status; cd tests; done` stays.
leaves_for_rerun() {
  local dirs_changed=${dirs_made}
  dirchange_leaves
}

# The word as bash hands it to the program, into `unquoted`: quotes removed,
# and a backslash dropped where it escapes the next character -- anywhere
# outside quotes, and inside double quotes only before $, a backtick, " or \
# -- but kept where it is literal, as it is inside single quotes. `words`
# drops every quote mark and backslash, which flattens the quoting of a
# string inside the string: `'sh -c "git diff a b"'` is `sh -c "git diff a
# b"` to the program and `sh -c git diff a b` in `words`.
unquote_word() {
  local raw="$1" quote='' escaped=0 i ch
  unquoted=''
  for ((i = 0; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    if ((escaped)); then
      escaped=0
      if [[ "${quote}" == '"' ]]; then
        case "${ch}" in
        '$' | '`' | '"' | $'\\') ;;
        *) unquoted+=$'\\' ;;
        esac
      fi
      unquoted+="${ch}"
    elif [[ "${quote}" == "'" ]]; then
      if [[ "${ch}" == "'" ]]; then quote=''; else unquoted+="${ch}"; fi
    elif [[ "${ch}" == $'\\' ]]; then
      escaped=1
    elif [[ "${ch}" == '"' ]]; then
      if [[ "${quote}" == '"' ]]; then quote=''; else quote='"'; fi
    elif [[ "${ch}" == "'" && -z "${quote}" ]]; then
      quote="'"
    else
      unquoted+="${ch}"
    fi
  done
}

# A word as the program receives it, into `unquoted`: `unquote_word`, and each
# `$'...'` in it with its escapes decoded by bash's own reader of them (`@E`).
# A printf format is not that reader: it leaves `\cj`, a newline here, as
# typed. The word is taken one quoted or unquoted piece at a time, because
# `$'...'` may stand beside other quotes (`'true'$'\n''git log'`) and is plain
# text inside them.
word_piece_re="^([$]'(([^'\\\\]|\\\\.)*)'|'[^']*'|\"([^\"\\\\]|\\\\.)*\"|\\\\.|[^$'\"\\\\]+|[$])"
word_as_run() {
  local rest="$1" piece text=''
  while [[ "${rest}" == *"$'"* && "${rest}" =~ ${word_piece_re} ]]; do
    piece="${BASH_REMATCH[0]}"
    rest="${rest:${#piece}}"
    if [[ "${piece}" == "$'"* ]]; then
      unquoted="${BASH_REMATCH[2]@E}"
    else
      unquote_word "${piece}"
    fi
    text+="${unquoted}"
  done
  unquote_word "${rest}"
  unquoted="${text}${unquoted}"
}

# A directory change inside the string `eval` runs. eval joins its operands
# with spaces and runs the result in this shell, so `eval 'cd /tmp'; git diff
# -- x .env` leaves the checkout exactly as a typed `cd /tmp` does, while the
# words of the string hold only `eval` and one quoted operand. The operands are
# kept as bash hands them to eval (quotes taken off once, by `unquote_word`) and
# that text is read again the way eval reads it: split into commands at each
# unquoted separator or newline, each command into words at unquoted blanks, so
# `eval 'x="a b" cd /tmp'` is one assignment and `cd`, not `x="a` and `b"`.
# Before the name, a word the typed scan steps over is stepped over here too:
# `builtin`, `command` and `time` with the options after them (`--` among them:
# `eval -- 'cd /tmp'`, `command -p cd`, `time -p cd`), a reserved word (`if`,
# `then`, `!`, ...), a prefix assignment and a redirection with its target
# (`eval '>/dev/null cd /tmp'`); a nested `eval` hands the words
# after it to this reading again. The first `cd`, `pushd` or `popd` that may
# leave the checkout becomes this command's directory change, so
# `dirchange_leaves` and the rules that follow treat it as a typed one. A
# change that stays inside (`eval 'cd tests'`) is left alone.
# A `$'...'` operand is not read: bash decodes its
# escapes (`$'echo\ncd /tmp'`, `$'\x63d /tmp'`) before eval sees the text, so
# it counts as a change that leaves, as a `$` in a typed target does.
eval_directory_change() {
  eval_text_leaves "${cmd_eval_text}" && return
  # The operand arrays are not cleared: only a set `cmd_dir` makes them read,
  # and `reset_command` empties them when the command ends.
  cmd_dir=''
  cmd_dir_built=0
}

# A directory change made by a trap's own action. A DEBUG, ERR, RETURN or
# signal trap runs ahead of commands written below it (`trap 'cd /tmp' DEBUG;
# git diff -- a .env` printed /tmp/.env), so the action is read as eval's text
# is. An action for EXIT alone runs after every command of the string and is
# left to the reading that has it at the end. The arguments are the words after
# `trap`, as typed. Only a `cd`, `pushd` or `popd` written out counts here: a
# name built at run time is left to the rule for built trap text.
literal_names=0 # the text being read is a trap's action
trap_text_leaves() {
  local literal_names=1
  word_as_run "${1-}"
  [[ "${unquoted}" == -- ]] && shift
  trap_runs_later "$@" || return 1
  unquote_word "$1"
  eval_text_leaves "${unquoted}"
}

# Whether a trap with these operands, its action first, may run its action
# before later commands: it names a signal other than EXIT. One operand, or
# none, only resets or lists.
trap_runs_later() {
  local signal
  word_as_run "${1-}"
  [[ "${unquoted}" == -- ]] && shift
  for signal in "${@:2}"; do
    unquote_word "${signal}"
    [[ "${unquoted^^}" == @(EXIT|0) ]] || return 0
  done
  return 1
}

# The typed `trap`, its operands kept in `cmd_eval_text`, a \x1e after each.
trap_directory_change() {
  local -a trap_words=()
  mapfile -d $'\x1e' -t trap_words < <(printf '%s' "${cmd_eval_text}")
  # Such an action may make a link a later relative `cd` follows, so for a
  # command that runs again it counts as one that may make a directory.
  trap_runs_later "${trap_words[@]}" && dirs_made=1
  trap_text_leaves "${trap_words[@]}" && return
  # A change that stays inside still set `cmd_dir`. Clear it, as
  # eval_directory_change does, or `trap` is not counted as a command that
  # may make a directory (`trap 'ln -s /tmp d; cd .' DEBUG; cd d`).
  cmd_dir=''
  cmd_dir_built=0
}

# The text an `eval` runs, read as commands: succeeds, with `cmd_dir` and its
# operands set, at the first one that may leave the checkout. A nested `eval`
# hands its own operands to this again. `eval_parts` is local, so the nested
# read keeps its own.
eval_text_leaves() {
  local text="$1"$'\n\n' i ch quote='' word='' have=0 escaped=0 redir=0 was=0
  local -a eval_parts=()
  # shellcheck disable=SC2016 # the literal `$'` is what marks an ANSI-C quote
  if ((!literal_names)) && [[ "${text}" == *"\$'"* ]]; then
    cmd_dir='cd'
    cmd_dir_words=('$')
    cmd_dir_raws=('$')
    return 0
  fi
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    # `was`: the character before this one was an unquoted, unescaped `<` or
    # `>`. Only the `*` branch below sets `redir` again.
    was=${redir}
    redir=0
    if ((escaped)); then
      escaped=0
      # A backslash before a newline is a line continuation: both vanish.
      if [[ "${ch}" == $'\n' ]]; then word="${word%\\}"; else word+="${ch}"; fi
      continue
    fi
    if [[ "${quote}" == "'" ]]; then
      word+="${ch}"
      [[ "${ch}" == "'" ]] && quote=''
      continue
    fi
    if [[ "${ch}" == $'\\' ]]; then
      word+="${ch}"
      escaped=1
      have=1
      continue
    fi
    if [[ "${quote}" == '"' ]]; then
      word+="${ch}"
      [[ "${ch}" == '"' ]] && quote=''
      continue
    fi
    case "${ch}" in
    "'" | '"')
      quote="${ch}"
      word+="${ch}"
      have=1
      ;;
    ' ' | $'\t')
      ((have)) && eval_parts+=("${word}")
      word=''
      have=0
      ;;
    '&' | '|')
      if ((was)); then
        # `&` or `|` right after `<` or `>` is part of the redirection
        # operator (`2>&1`, `>&`, `>|`, `<&`), not a separator: it stays in
        # the word so the command after it is still read.
        word+="${ch}" # kept in the redirection word
        have=1 # already 1: the `<` or `>` before it set it
      else
        ((have)) && eval_parts+=("${word}")
        word=''
        have=0
        eval_command_leaves && return 0
        eval_parts=()
      fi
      ;;
    $'\n' | ';' | '(' | ')')
      ((have)) && eval_parts+=("${word}")
      word=''
      have=0
      eval_command_leaves && return 0
      eval_parts=()
      ;;
    *)
      word+="${ch}"
      have=1
      [[ "${ch}" == [\<\>] ]] && redir=1
      ;;
    esac
  done
  return 1
}

# One command of an eval string, its words as spelled in `eval_parts`: whether
# it is a `cd`, `pushd` or `popd` that may leave the checkout, which sets
# `cmd_dir` and its operands the way the typed scan does.
eval_command_leaves() {
  local -a parts=("${eval_parts[@]}")
  # `wrapper` starts set: the text follows `eval` itself, whose `--` may come
  # first. A command starting with an option word is no name either way.
  local value='' operand wrapper=1 rest=''
  # A redirection word: optional fd digits, then `<` or `>`. One that is
  # only the operator (`>`, `2>`, `>>`, `>|`) takes the next word as target.
  local redirect_re='^[0-9]*[<>]' redirect_only_re='^[0-9]*[<>&|]+$'
  while ((${#parts[@]})); do
    unquote_word "${parts[0]}"
    value="${unquoted}"
    if [[ "${value}" == eval ]]; then
      # A nested eval joins the words after it and runs the text, as this
      # one's operands were. A `$'` among them was seen by the outer read.
      for operand in "${parts[@]:1}"; do
        unquote_word "${operand}"
        rest+="${unquoted} "
      done
      eval_text_leaves "${rest}"
      return
    elif [[ "${value}" == trap ]]; then
      trap_text_leaves "${parts[@]:1}"
      return
    elif [[ "${parts[0]}" =~ ${redirect_re} ]]; then
      # A redirection may come before the name (`eval '>/dev/null cd
      # /tmp'` runs the cd), so it is stepped over, and so is its target
      # when it is a word of its own (`> /dev/null cd /tmp`). The raw word
      # is tested: a quoted `'>x'` is a name, not a redirection.
      [[ "${parts[0]}" =~ ${redirect_only_re} ]] && parts=("${parts[@]:1}")
    elif [[ "${value}" =~ ^(builtin|command|time)$ ]] || { ((wrapper)) && [[ "${value}" == -* ]]; }; then
      wrapper=1 # its options (`-p`, `--`) may follow
    elif [[ "${value}" =~ ^(!|\{|\}|if|then|else|elif|fi|do|done|while|until|coproc|[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=.*)$ ]]; then
      wrapper=0
    else
      break
    fi
    parts=("${parts[@]:1}")
  done
  ((${#parts[@]})) || return 1
  # A name eval builds at run time -- `$x`, `$"cd"`, a backtick, a brace
  # (`{cd,/tmp}`) or a glob -- may be `cd`, as the typed scan reads it
  # (`CMD_MSG`), so it counts as a change that leaves, as a `$'` does. The raw
  # word is tested, quotes and all: a quoted one is over-refused, not missed.
  # `[` and `[[` are the test commands and are named literally.
  # shellcheck disable=SC2016 # the literal `$` and backtick are what is tested
  case "${parts[0]}" in
  '[' | '[[') ;;
  *'$'* | *'`'* | *'{'* | *'}'* | *'*'* | *'?'* | *'['*)
    ((literal_names)) && return 1
    # An eval whose whole text is one word built when the string runs
    # (`eval "$x"`, `eval ${x}`) holds no command to read: a later git is
    # refused for that (`EVAL_SUBST_MSG`), not as a plain directory change.
    ((${#parts[@]} == 1)) && [[ "${parts[0]}" =~ ^\"?\$(\{[A-Za-z_][A-Za-z0-9_]*\}|[A-Za-z_][A-Za-z0-9_]*)\"?$ ]] && cmd_dir_built=1
    cmd_dir='cd'
    cmd_dir_words=('$')
    cmd_dir_raws=('$')
    return 0
    ;;
  *) ;;
  esac
  [[ "${value}" == cd || "${value}" == pushd || "${value}" == popd ]] || return 1
  cmd_dir="${value}"
  cmd_dir_words=()
  cmd_dir_raws=("${parts[@]:1}")
  for operand in "${cmd_dir_raws[@]}"; do
    unquote_word "${operand}"
    cmd_dir_words+=("${unquoted}")
  done
  dirchange_leaves
}

# The command that just ended. Only two facts about it are kept -- whether its
# leading words matched one of the rows above, and whether a redirection in
# it opens a path -- because a redirection can be written before the name
# (`>cosign.pub shellcheck tests/run-tests.sh` is the same command as
# `shellcheck tests/run-tests.sh >cosign.pub`), so neither fact is complete
# until the command ends.
check_gated_command() {
  # A directory change earlier in the string that may have left the checkout,
  # and a git invocation or an allow-listed command after it: see
  # `dirchange_leaves`. The change is read once the command it belongs to has
  # ended, so only a *later* command is refused for it. Any literal `git`
  # word counts (`cmd_git`), not only one the name scan stepped to: that scan
  # does not step over flock, watch, setsid, ionice, chrt, taskset or
  # unshare, so `cd /tmp && flock /tmp/l git diff -- x .env` ran git in /tmp
  # and printed /tmp/.env (#748). `cd /tmp && echo git` is the
  # over-refusal that buys it, as for the environment rule below.
  [[ -n "${dir_left}" ]] && ((cmd_gated || cmd_git)) && { ((dir_left_built)) && refuse "${EVAL_SUBST_MSG}"; refuse "${DIRCHANGE_MSG}"; }
  # `env -C DIR` in front of git or an allow-listed command: the same move
  # made by the wrapper rather than by an earlier command. Refused wherever
  # DIR points, as `git -C DIR` is, so `env -C . git log` is refused too.
  # Only latched here and refused at the end of this file, after the
  # settings-environment scan, so `env --c /tmp -i git log -p` still names
  # the emptied environment it carries as well. Any `git` word counts here
  # too, for the reason given above.
  ((cmd_env_chdir && (cmd_gated || cmd_git))) && saw_env_chdir=1
  [[ "${cmd_name}" == eval ]] && eval_directory_change
  [[ "${cmd_name}" == trap ]] && trap_directory_change
  if [[ -n "${cmd_dir}" && -z "${dir_left}" ]] && dirchange_leaves; then
    dir_left="${cmd_dir} ${cmd_dir_words[*]-}"
    dir_left_at=${idx}
    dir_left_built=${cmd_dir_built}
  fi
  ((rerun_left_at < 0)) && [[ -n "${cmd_dir}" ]] && leaves_for_rerun && rerun_left_at=${idx}
  # A command that is no directory change and no git read of the tree may
  # make or replace a directory a later `cd` follows (see `dirchange_leaves`).
  # `git status`, `diff`, `log` and `show` as git's first word make none; a
  # global option in front of the subcommand (`git -c x=y log`) or any other
  # subcommand (`git checkout` writes a committed symlink) is read as one
  # that may.
  if [[ -z "${cmd_dir}" ]] && ((cmd_named)); then
    if [[ "${cmd_name}" == git ]] && ((cmd_subst == 0)); then
      case "${cmd_sub}" in
      status | diff | log | show) ;;
      *) dirs_changed=1 dirs_made=1 ;;
      esac
    else
      dirs_changed=1
      case "${cmd_subst}${cmd_name}" in
      0for | 0select | 0true | 0: | 0read | 0'[' | 0test | 0echo | 0printf) ;;
      # In the reading `trap_actions` starts, the trap has been read once.
      0trap) [[ "${traps_read}" == --traps-read ]] && dirs_changed=${dirs_made} ;;
      *) [[ "${words[idx]-}${words[idx + 1]-}" == '()' ]] || dirs_made=1 ;;
      esac
    fi
  fi
  # `xargs` in front of a command this gate covers. Every test here reads the
  # words of the string, and xargs adds words the string does not hold: it
  # appends what it reads from standard input, or from the file `-a` names,
  # to the command it runs, so `printf '%s\n' /dev/null ./cosign.key | xargs
  # git diff` is the plain-file read with no operand after `git diff`, and
  # `xargs shellcheck <list.txt` lints whatever the list names. The allow
  # rows are no check on it: Claude Code 2.1.267 matches `xargs <row>`
  # against every allow row ending in `*`, so the string runs unprompted.
  # So xargs is refused outright here, wherever it stands among the wrappers
  # (`timeout 5 xargs git diff`, `nice xargs shellcheck`), rather than read
  # as one more wrapper to step over. It is decided on the command it runs:
  # the gated-prefix match, and a `git` word the command-name scan marked as
  # a possible name (`cmd_git_name`) rather than any `git` word, since that
  # scan reads xargs's own options and stops at the command after them, so
  # `git ls-files | xargs grep -l git` runs grep with `git` as its pattern
  # and is left alone. Where it cannot read an option, every later word may
  # be the name and is held to this test. xargs in front of a command no
  # allow rule covers (`git diff --name-only | xargs echo`) matches no allow
  # row, prompts on its own, and is left alone.
  ((cmd_xargs && (cmd_gated || cmd_git_name))) && refuse "${XARGS_MSG}"
  ((cmd_gated && cmd_writes)) && refuse "${GATED_REDIRECT_MSG}"
  # podman's --cpu-profile/--memory-profile are the same write by an option
  # rather than a redirection: persistent globals podman takes after the
  # subcommand too, so `podman images --cpu-profile cosign.pub` matches the
  # `podman images`/`ps` allow row on its prefix and dumps a profile over the
  # path (aurora-zfs-simple#257, atomic-image-builder#474).
  ((cmd_gated && cmd_podman_profile == 1)) && refuse "${PODMAN_PROFILE_MSG}"
  # A word bash rewrites could become either option after this scan has read
  # it: a brace (`--cpu-pro{f..f}ile`) with no precondition, a glob
  # (`--cpu-profil*`) once a file of that name exists (aurora-zfs-simple#262).
  ((cmd_gated && cmd_podman_profile == 2)) && refuse "${PODMAN_EXPAND_MSG}"
  # findmnt's -F/--tab-file is the read twin of those writes: findmnt parses
  # the file it names as an fstab table and prints its fields, so
  # `findmnt -F ~/.aws/credentials` prints every `key = value` line under the
  # `findmnt *` allow row, and a word bash rewrites could become the option
  # after this scan has read it.
  ((cmd_gated && cmd_findmnt_tab == 1)) && refuse "${FINDMNT_TAB_MSG}"
  ((cmd_gated && cmd_findmnt_tab == 2)) && refuse "${FINDMNT_EXPAND_MSG}"
  # A shellcheck invocation has its own scan for this, with the message that
  # names the operand; that one is left to say it.
  ((cmd_gated && cmd_subst)) && { [[ "${cmd_prefix}" != shellcheck* ]] || ((cmd_subst == 2)); } && refuse "${GATED_SUBST_MSG}"
  # The read an input redirection reaches, which is a shellcheck or bash -n
  # invocation's alone: ShellCheck echoes the source line of what it is given
  # on stdin, bash -n reads its script from stdin when no file is named and
  # prints the line a syntax error stands on (issue #345), and the other
  # gated commands do not read a file from stdin at all. It comes after the
  # substitution test on purpose: a target built by one
  # (`shellcheck f <"$(printf x >cosign.pub)"`) is refused for the command it
  # runs, which is the message to act on first.
  ((cmd_gated && cmd_read)) && [[ "${cmd_prefix}" == shellcheck* ]] && refuse "${SHELLCHECK_STDIN_MSG}"
  # Git's half of the same read: `--stdin` on log, show and diff takes
  # revisions from standard input and names the first line that is not one in
  # its error, so `git log --stdin <.env` prints that line back. Decided on a
  # `git` word that stands where the name may be (`cmd_git_name`), the way the
  # xargs test is, so `grep git <notes.txt` is not read as a git invocation.
  ((cmd_git_name && cmd_read)) && refuse "${GIT_STDIN_MSG}"
  ((cmd_gated && cmd_read && cmd_bash)) && refuse "${BASH_READ_MSG}"
  ((cmd_gated && cmd_heredoc)) && refuse "${GATED_HEREDOC_MSG}"
  # A `SHELLCHECK_OPTS=` assignment has a refusal of its own, which names what
  # the linter reads out of it; that one is left to say it.
  ((cmd_gated && cmd_assign)) && [[ "${cmd_prefix}" != shellcheck* || "${cmd_assign_name}" != SHELLCHECK_OPTS ]] && refuse "${GATED_ENV_MSG}"
  # Git is held to the same rule. It was exempt until issue #329, on the
  # reading that a git invocation is decided by the operand scan above; that
  # scan reads words, and an assignment is not one. Git's environment carries
  # both primitives this gate refuses elsewhere: `GIT_EXTERNAL_DIFF=prog git
  # diff HEAD~1` runs `prog` once per changed path, `GIT_CONFIG_COUNT=1
  # GIT_CONFIG_KEY_0=diff.external GIT_CONFIG_VALUE_0=prog` reaches the same
  # driver under another name, and `PATH=dir git diff HEAD~1` picks a
  # different git altogether -- each of them an unprompted string the allow
  # rows match on their `git diff` prefix.
  ((cmd_git && cmd_assign)) && refuse "${GATED_ENV_MSG}"
  return 0
}

reset_command() {
  cmd_prefix=''
  cmd_writes=0
  cmd_read=0
  cmd_subst=0
  cmd_podman_profile=0
  cmd_findmnt_tab=0
  cmd_heredoc=0
  cmd_assign=0
  cmd_assign_name=''
  cmd_bash=0
  cmd_named=0
  cmd_gated=0
  cmd_git=0
  cmd_git_name=0
  cmd_name=''
  cmd_export_no_add=0
  cmd_xargs=0
  bash_options=0
  bash_optvals=''
  cmd_argv0=0
  cmd_env_chdir=0
  cmd_runner_env=0
  cmd_dir=''
  cmd_dir_built=0
  cmd_dir_words=()
  cmd_dir_raws=()
  cmd_eval_text=''
  cmd_sub=''
}

# The words of a command from its *name* onward: a leading assignment
# (`FOO=bar shellcheck ...`) is not part of the prefix an allow rule matches,
# and neither is a redirection's target, which is the shell's word rather
# than the command's. `command_names` above marks the name, and every word
# after it belongs to the same command until a separator.
#
# The export family is decided here too, because it is the same question --
# what reaches a gated command from outside the words an allow rule matches --
# and this is the loop that knows which commands those are. It cannot be a
# per-command fact, though: bash applies an export to every *later* command
# instead of to one, so the gated command carries no assignment at all. It is
# a whole-string latch, and deliberately an unordered one. `git status
# --short; export GIT_EXTERNAL_DIFF=/tmp/evil` runs nothing gated after the
# export, matches the allow row on its `git status` prefix, and is the same
# reach on the *next* Bash call, because the tool's shell outlives one call.
# Refusing only what an export precedes would leave that spelling, which is
# the residual the sibling repositories state rather than close
# (aurora-zfs-simple#219, sensi#249, goodreads-mcp#116).
cmd_prefix='' # the words so far, space-joined, while a prefix is still possible
cmd_writes=0  # a redirection in this command opens a path for writing
cmd_read=0    # a `<` in this command opens a path the operand test refuses
cmd_subst=0   # a substitution stands in this command, or in a target of it
cmd_heredoc=0 # this command reads a here-document bash expands
cmd_assign=0  # an assignment stands before this command's name
cmd_assign_name='' # the variable that assignment sets
cmd_bash=0    # its name is bash, so the +n and expansion rules apply once gated
cmd_named=0   # the name has been seen; every later word belongs to it
cmd_gated=0   # its leading words matched one of GATED_PREFIXES
cmd_git=0     # a literal `git` word is one of its words
cmd_git_name=0 # a literal `git` word stands where this command's name may be
cmd_xargs=0   # `xargs` stands among its wrappers, so its operands are not all here
cmd_podman_profile=0 # 1: a --cpu-profile/--memory-profile word in this podman command; 2: a word bash rewrites
cmd_findmnt_tab=0 # 1: a -F/--tab-file word in this findmnt command; 2: a word bash rewrites
bash_options=0 # a gated bash is still reading option words, as bash itself does
bash_optvals='' # one letter per -o/-O still waiting for its value, in order
cmd_argv0=0   # an exec/env option before the name set bash's zeroth argument
cmd_env_chdir=0 # an env -C / --chdir option before the name moves the command
saw_env_chdir=0 # some git or allow-listed command of this string runs behind env -C
cmd_runner_env=0 # an `env` word stood in this command, before any `git` word
cmd_name=''   # the word that names it, once seen
cmd_export_no_add=0 # this command's export saw -n or bare -p, so it adds nothing
cmd_eval_text='' # the words after `eval`, space-joined, which eval runs as commands
cmd_stack=()  # the outer command's state, while a `$(...)` is being read
dir_left=''   # the first directory change of this string that may leave the checkout
dir_left_at=-1 # the index of the separator that ended it, so later commands can be told apart
dir_left_built=0 # whether that change was an eval name built when the string runs
cmd_dir_built=0
rerun_left_at=-1 # `dir_left_at` as `leaves_for_rerun` reads the changes
dirs_made=0 # `dirs_changed`, less the commands `leaves_for_rerun` names
traps_read="${2-}" # --traps-read in the reading that has each trap's action at its end
dirs_changed=0 # an earlier command of this string ran something that may make or replace a directory
cmd_sub=''    # the first word after the name of this command, for the git reads that make no directory
saw_gated=0   # some command of this string is one this gate covers
gated_words=() # 1 at each word of git or a gated prefix, from its name on
reader_words=() # 1 at each word of a command that reads standard input back: git, shellcheck, bash -n
saw_export=0  # some command of this string exports into every later one
assigned_calls=() # the name of each command an assignment stands in front of
source_texts=''   # each text `source` or `.` is handed, a line each
reset_command
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  case "${kinds[idx]}" in
  sep)
    # A `$(...)` or a backtick inside a gated command runs the command
    # inside it as part of the approved string, with no rule on that inner
    # command (`df -T $(touch cosign.pub)`, review on arch-bootc#322), the
    # way a process substitution does; a gated bash invocation says so in
    # its own words, since there the substitution also rebuilds `+n`.
    # shellcheck disable=SC2016 # the literal `$(` is the separator's name
    if ((cmd_gated)) && [[ "${words[idx]}" == '$(' || "${words[idx]}" == *'`'* ]]; then
      ((cmd_bash)) && refuse "${BASH_EXPAND_MSG}"
      # A shellcheck invocation has its own scan for this, whose message
      # names the operand; that one is left to say it.
      [[ "${cmd_prefix}" == shellcheck* ]] || refuse "${GATED_SUBST_MSG}"
    fi
    # A `$(...)` substitution is a nested command: it is decided on its own,
    # and the command around it -- including a redirection of its own already
    # seen -- resumes at the `)` rather than starting over, so
    # `shellcheck $(git ls-files '*.sh') >cosign.pub` is still that command's
    # write.
    # A process substitution's body is split as a command of its own behind
    # a `(` separator; the command around it is saved there and restored at
    # the `)`, like a `$(...)`, so `>(cat >cosign.pub) df -T` still reaches
    # its name with the substitution remembered.
    # shellcheck disable=SC2016 # the literal `$(` is the separator's name
    if [[ "${words[idx]}" == '$(' ]] ||
      { [[ "${words[idx]}" == '(' ]] && ((idx > 0)) && [[ "${kinds[idx - 1]}" != sep ]] &&
        [[ "${words[idx - 1]}" == '<(' || "${words[idx - 1]}" == '>(' ]]; }; then
      # `cmd_name` carries no space, and `cmd_prefix` is read last, so the two
      # come back apart with no separator of their own. Both are empty until
      # the name is seen, and `read` fills the trailing fields with nothing.
      # The directory change of the command around a substitution
      # (`cd $(pwd) && git diff`) is read here: its words are not kept across
      # the substitution, and a target built by one is not literal.
      if [[ -n "${cmd_dir}" && -z "${dir_left}" ]]; then
        dir_left="${cmd_dir} (a substitution)"
        dir_left_at=${idx}
      fi
      [[ -n "${cmd_dir}" ]] && ((rerun_left_at < 0)) && rerun_left_at=${idx}
      cmd_stack+=("${cmd_writes} ${cmd_read} ${cmd_subst} ${cmd_heredoc} ${cmd_assign} ${cmd_bash} ${cmd_named} ${cmd_gated} ${cmd_git} ${cmd_git_name} ${cmd_xargs} ${cmd_export_no_add} ${cmd_name} ${cmd_prefix}")
      # The words eval has been given so far hold spaces, so they are kept
      # beside the stack rather than in it: `eval 'cd /tmp' "$(true)"` still
      # runs the `cd` once the substitution ends.
      cmd_eval_stack+=("${cmd_eval_text}")
      reset_command
      continue
    fi
    if [[ "${words[idx]}" == '$)' || "${words[idx]}" == ')' ]] && ((${#cmd_stack[@]})); then
      check_gated_command
      read -r cmd_writes cmd_read cmd_subst cmd_heredoc cmd_assign cmd_bash cmd_named cmd_gated cmd_git cmd_git_name cmd_xargs cmd_export_no_add cmd_name cmd_prefix <<<"${cmd_stack[-1]}"
      unset 'cmd_stack[-1]'
      cmd_dir=''
      cmd_dir_words=()
      cmd_dir_raws=()
      cmd_eval_text="${cmd_eval_stack[-1]}"
      unset 'cmd_eval_stack[-1]'
      # The command that resumes here contains a substitution, whether or
      # not its name has been seen yet (`$(touch cosign.pub) df -T`).
      ((cmd_subst)) || cmd_subst=1
      continue
    fi
    # An unquoted backtick among eval's operands (`eval \`printf 'cd /tmp'\``)
    # ends eval's words here, but its output is part of the text eval runs,
    # so the eval counts as a change that leaves, as a `$(` operand does.
    # shellcheck disable=SC2016 # the literal `$'` and backtick are what is meant
    [[ "${cmd_name}" == eval && "${words[idx]}" == '`' ]] && cmd_eval_text+="\$' "
    check_gated_command
    reset_command
    continue
    ;;
  target)
    redirection_writes_a_path "${redirects[idx]}" "${words[idx]}" && cmd_writes=1
    # The read half, for the one gated command that echoes what it is given on
    # stdin: `shellcheck - < .env` prints the file back and the operand scan
    # sees only the `-` (issue #323). Recorded here rather than refused here,
    # because a redirection can be written before the name
    # (`< .env shellcheck -` is the same command), so which command it belongs
    # to is not known until that command ends.
    if [[ "${redirects[idx]}" == '<' ]] &&
      reading_target_refused "${raw_words[idx]}" "${words[idx]}"; then
      cmd_read=1
    fi
    # `df -T < <(printf x >cosign.pub)`: the substitution is a target, and
    # its body still runs (review on arch-bootc#322). So does one quoted
    # into the target of an input redirection or a here-string
    # (`gh pr list <"$(printf x >cosign.pub)"`, review on
    # aurora-zfs-simple#211): bash expands the target before the command.
    # (Recorded as 2: a shellcheck invocation's own scan covers its operand
    # words, never its targets, so the exemption below does not apply.)
    [[ "${words[idx]}" == '<(' || "${words[idx]}" == '>(' ]] && cmd_subst=2
    [[ "${raw_words[idx]}" == *'$'* || "${raw_words[idx]}" == *'`'* ]] && cmd_subst=2
    # A here-document with an unquoted delimiter is expanded before the
    # command runs, and its body lies on the lines after this one, which
    # the scan reads as commands of their own: `df -T <<EOF` followed by a
    # `$(printf x >cosign.pub)` line writes the file (review on
    # arch-bootc#322). One with a quoted delimiter (`<<'EOF'`) is literal.
    if [[ "${redirects[idx]}" == '<<' && "${raw_words[idx]}" != *[\'\"\\]* ]]; then
      cmd_heredoc=1
    fi
    continue
    ;;
  *) ;;
  esac
  # A `<(` or `>(` is the substitution's opening, not a word of the prefix:
  # it is remembered for the command and its body follows behind a `(`.
  if [[ "${words[idx]}" == '<(' || "${words[idx]}" == '>(' ]]; then
    cmd_subst=1
    continue
  fi
  # Which commands the environment rule covers is a literal `git` word
  # anywhere in this command, rather than the word that names it: the scans
  # above open their git scope the same way, and reading the name alone let a
  # wrapper's own option move the name in front of the assignment
  # (`env -i GIT_EXTERNAL_DIFF=/tmp/evil git diff HEAD`). The command-name
  # scan above rewrote a path spelling (`/usr/bin/git`) to `git`, so this one
  # test covers both. `FOO=bar echo git` is the over-refusal that buys it.
  [[ "${words[idx]}" == git ]] && cmd_git=1
  [[ "${words[idx]}" == git ]] && ((${command_names[idx]:-0})) && cmd_git_name=1
  # A wrapper `xargs` is not the name and is stepped over below like the
  # others; that it stood here is what `check_gated_command` refuses on.
  ((${xargs_wrappers[idx]:-0})) && cmd_xargs=1
  # An assignment before the name is an environment the command runs under,
  # and for these commands that is a way in: `PYTEST_ADDOPTS`, `PYTHONPATH`,
  # `GH_HOST`, `LD_PRELOAD` each change what the command does or where it
  # sends what it has (review on sensi#244). A git invocation is refused it
  # too (issue #329): `GIT_EXTERNAL_DIFF` names a program git runs per changed
  # path, and the operand scan above reads words, which an assignment is not.
  # The word is read with its quotes removed, for the reason the command-name
  # scan gives: `env 'NAME'=value cmd` sets NAME although bash alone would
  # read that word as a command name (issue #333).
  if ((cmd_named == 0)) && [[ "${words[idx]}" =~ ^([A-Za-z_][A-Za-z0-9_]*)(\[[^]]*\])?\+?= ]]; then
    cmd_assign=1
    cmd_assign_name="${BASH_REMATCH[1]}"
    continue
  fi
  # An exec or env option that sets the zeroth argument, before the name: a
  # dash there makes bash a login shell (see `argv0_words` above).
  ((${argv0_words[idx]:-0})) && ((cmd_gated == 0)) && cmd_argv0=1
  # An env option that moves the command to another directory, before the
  # name (see `chdir_words` above).
  ((${chdir_words[idx]:-0})) && ((cmd_gated == 0)) && cmd_env_chdir=1
  # The same option behind a program the name scan does not step over: it
  # runs the words after its own options, but env there is never read as a
  # wrapper, so `chdir_words` stays unset and `flock /tmp/l env -C /tmp git
  # diff -- x .env` printed /tmp/.env (#748). A fixed list of such programs
  # (flock, watch, setsid, ionice, chrt, taskset, unshare) left every other
  # one open: `prlimit --nofile=64 env -C /tmp git diff -- x .env` and the
  # same behind setpriv, nsenter, runuser or strace printed it too (#759).
  # So, as for the `cd` rule above, the program in front does not matter: an
  # `env` word and then an env -C spelling, both before the `git` word, mark
  # the command, and `prlimit echo env -C /tmp git` is the over-refusal that
  # buys it. A command named `echo` or `printf` only prints its words and is
  # left alone, so `echo env -C /tmp git log -1` still runs.
  if ((cmd_git == 0)); then
    case "${cmd_name##*/}" in
    echo | printf) ;;
    *) [[ "${words[idx]##*/}" == env ]] && cmd_runner_env=1 ;;
    esac
    ((cmd_runner_env)) && is_env_chdir_option "${words[idx]}" && cmd_env_chdir=1
  fi
  ((cmd_named)) || ((${command_names[idx]:-0})) || continue
  # A directory change (`cd`, `pushd`, `popd`, also behind `builtin` or
  # `command`): its operands are kept for `dirchange_leaves`, which decides
  # when the command ends.
  if [[ -n "${cmd_dir}" ]]; then
    cmd_dir_words+=("${words[idx]}")
    cmd_dir_raws+=("${raw_words[idx]}")
  elif ((${command_names[idx]:-0})) && [[ "${words[idx]}" == cd || "${words[idx]}" == pushd || "${words[idx]}" == popd ]]; then
    cmd_dir="${words[idx]}"
  fi
  if ((cmd_named == 0)); then
    cmd_named=1
    cmd_name="${words[idx]}"
    ((cmd_assign)) && assigned_calls+=("${cmd_name}")
  else
    [[ -z "${cmd_sub}" ]] && cmd_sub="${words[idx]}"
    if [[ "${cmd_name}" == eval ]]; then
      # What eval is handed: the operand with its quotes taken off once.
      unquote_word "${raw_words[idx]}"
      cmd_eval_text+="${unquoted} "
      # A word ending in `$` is the scan's mark for the `$(` that follows it
      # (`eval $(printf 'cd /tmp')`, `eval echo x$(date)`). Its output is
      # split and joined into the text eval runs, in any position, so it
      # may hold a `cd` this reading never sees: it counts as a change that
      # leaves, as a `$'` operand does.
      # shellcheck disable=SC2016 # the literal `$'` is what marks an ANSI-C quote
      [[ "${raw_words[idx]}" == *"\$'"* || "${raw_words[idx]}" == *'$' ]] && cmd_eval_text+="\$' "
    fi
    [[ "${cmd_name}" == trap ]] && cmd_eval_text+="${raw_words[idx]}"$'\x1e'
    case "${cmd_name}" in
    declare | typeset | local | readonly)
      [[ "${words[idx]}" == -*x* ]] && saw_export=1
      ;;
    # The export family, which no per-command scan can find: bash applies an
    # export to every *later* command of the string, so the gated command
    # carries no assignment at all. Only the latch is set here; the refusal
    # is at the end of this file, where the whole string has been read.
    #
    # `-n` unexports rather than exports, and `-p` alone lists what is
    # already exported -- neither adds anything a later command inherits, so
    # `export -p` and the remediation `export -n GIT_EXTERNAL_DIFF` must not
    # arm the latch (review on arch-bootc#334). `-n` is read for the whole
    # command rather than only in isolation, since it can precede a name
    # (`export -n FOO`) and a name after it is still being removed, not
    # added. `-f` (functions) still arms: `export -f name` still puts
    # `BASH_FUNC_name%%` in the environment, which is exported state the
    # same as a variable. A bare `export` with no words at all never reaches
    # this branch at all -- it only runs for a word *after* the name -- so
    # it arms nothing, which matches bash: no names, nothing exported.
    export)
      case "${words[idx]}" in
      -n | -*n*) cmd_export_no_add=1 ;;
      -p) ;;
      *) ((cmd_export_no_add)) || saw_export=1 ;;
      esac
      ;;
    set)
      [[ "${words[idx]}" == -*a* || "${words[idx]}" == allexport ]] && saw_export=1
      ;;
    *) ;;
    esac
  fi
  if ((cmd_gated == 0)); then
    # The words so far cannot grow into a gated prefix and this word may
    # still be the name (a wrapper's option came first): start over here.
    if [[ -n "${cmd_prefix}" ]] && ((${command_names[idx]:-0})) && ! prefix_could_match "${cmd_prefix}"; then
      cmd_prefix=''
      cmd_bash=0
    fi
    [[ -z "${cmd_prefix}" && "${words[idx]}" == "bash" ]] && cmd_bash=1
    cmd_prefix="${cmd_prefix:+${cmd_prefix} }${words[idx]}"
    command_is_gated "${cmd_prefix}" && cmd_gated=1
    # `bash -nv ./cosign.key` is `bash -n -v` to bash. Claude Code's
    # documented matcher keeps the space after `-n` in the allow row, so that
    # spelling prompts today; it is gated here anyway, so this gate does not
    # rest on where the matcher draws a word boundary. A first option word
    # that begins `-n` completes the prefix, and the option scan at the end
    # of this loop reads the rest of it; the refusal blocks a spelling a
    # syntax check never needs.
    ((cmd_bash)) && [[ "${cmd_prefix}" == 'bash -n'?* ]] && cmd_gated=1
    ((cmd_bash && cmd_gated)) && bash_options=1
    ((cmd_bash && cmd_gated && cmd_argv0)) && refuse "${BASH_ECHO_MSG}"
  fi
  # Some command of this string is one this gate covers, which is what makes
  # an export anywhere in it worth refusing. A string that runs nothing gated
  # is left alone: it matches no allow rule and prompts on its own, the same
  # line `GATED_REDIRECT_MSG` draws for a redirection on an unlisted command.
  ((cmd_git || cmd_gated)) && saw_gated=1
  # The same words, kept per entry for the grouped-redirection pass below: a
  # redirection written after a group is held to the rule of the commands
  # inside it. Git is held to both rules, a gated prefix to the write rule,
  # and the two gated commands that echo standard input back, shellcheck and
  # bash -n, to the read rule too (`cmd_read`, at the end of their command).
  ((cmd_gated || cmd_git)) && gated_words[idx]=1
  if ((cmd_git)) || { ((cmd_gated)) && { ((cmd_bash)) || [[ "${cmd_prefix}" == shellcheck* ]]; }; }; then
    reader_words[idx]=1
  fi
  # podman's profile-writing globals, checked at each word rather than at the
  # prefix because they stand after the subcommand the allow row matches.
  # `cmd_prefix` holds only the matched prefix, so the flag word is read here.
  if ((cmd_gated)) && [[ "${cmd_prefix}" == podman\ * ]]; then
    case "${words[idx]}" in
    --cpu-profile | --cpu-profile=* | --memory-profile | --memory-profile=*)
      cmd_podman_profile=1
      ;;
    *) ;;
    esac
    # The literal comparison reads the word as typed; a word bash rebuilds
    # before podman runs can turn into either option afterwards.
    # A `$` or a backtick is a substitution, which GATED_SUBST_MSG names
    # better; it is left to that check.
    if ((cmd_podman_profile == 0)) && [[ "${raw_words[idx]}" != *'$'* && "${raw_words[idx]}" != *'`'* ]] &&
      { word_brace_would_expand "${raw_words[idx]}" || word_bash_would_glob "${raw_words[idx]}"; }; then
      cmd_podman_profile=2
    fi
    # An extglob pattern, `@(...)`, `+(...)`, `!(...)`, `?(...)` or `*(...)`,
    # is one word to a bash with `shopt -s extglob` on (Fedora's
    # bash-completion turns it on) and it matches files the way `*` does, so
    # `podman images @(--cpu-profile=cosign.pub)` reaches podman as that
    # option beside a file of that name (aurora-zfs-simple#262). The reader
    # keeps the pattern inside its word, so the word is read here whole.
    if ((cmd_podman_profile == 0)) && word_has_extglob "${raw_words[idx]}"; then
      cmd_podman_profile=2
    fi
  fi
  # findmnt's -F/--tab-file, read at each word for the same reason: getopt
  # takes options anywhere among the operands, so the option stands after the
  # `findmnt` the allow row matches. getopt also accepts any unambiguous
  # abbreviation of a long option (`--tab`, `--tab-f=FILE`; `--ta` is
  # ambiguous with --task and --target) and a short option clustered behind
  # others (`-rF FILE`, `-rFFILE`). A cluster is read up to the first short
  # option that takes a value, since the rest of the word is that value
  # (`-oFSTYPE` is -o with the value FSTYPE).
  if ((cmd_gated)) && [[ "${cmd_prefix}" == findmnt || "${cmd_prefix}" == 'findmnt '* ]]; then
    case "${words[idx]}" in
    --tab | --tab=* | --tab-*) cmd_findmnt_tab=1 ;;
    --*) ;;
    -?*)
      cluster=${words[idx]#-}
      while [[ -n "${cluster}" ]]; do
        case "${cluster:0:1}" in
        F)
          cmd_findmnt_tab=1
          break
          ;;
        [NdQMSTtOowp]) break ;;
        *) cluster=${cluster:1} ;;
        esac
      done
      ;;
    *) ;;
    esac
    if ((cmd_findmnt_tab == 0)) && [[ "${raw_words[idx]}" != *'$'* && "${raw_words[idx]}" != *'`'* ]] &&
      { word_brace_would_expand "${raw_words[idx]}" || word_bash_would_glob "${raw_words[idx]}"; }; then
      cmd_findmnt_tab=2
    fi
    if ((cmd_findmnt_tab == 0)) && word_has_extglob "${raw_words[idx]}"; then
      cmd_findmnt_tab=2
    fi
  fi
  # A substitution or an expansion quoted into a word (`df -T "$(printf x
  # >cosign.pub)"`, `podman images $X`) is one the split above never opened,
  # and bash performs it all the same (review on arch-bootc#322).
  if ((cmd_gated)) && [[ "${raw_words[idx]}" == *'$'* || "${raw_words[idx]}" == *'`'* ]]; then
    ((cmd_subst)) || cmd_subst=1
  fi
  ((cmd_bash && cmd_gated)) || continue
  [[ "${words[idx]}" == '+'* ]] && refuse "${BASH_NOEXEC_MSG}"
  # A glob is the third rebuild: with a file named `+n` in the working
  # directory, `?n` and `[+]n` reach bash as `+n` (review on
  # aurora-zfs-simple#211), so the rewrite test the shellcheck operands are
  # held to applies here as well.
  if brace_would_expand "${raw_words[idx]}" || [[ "${raw_words[idx]}" == *'$'* ]] ||
    word_bash_would_rewrite "${raw_words[idx]}"; then
    refuse "${BASH_EXPAND_MSG}"
  fi
  # What the inner bash reads and prints, decided the way bash reads its own
  # command line (issue #345). `-n` stops bash running the script, not
  # printing it: `-v` (`-o verbose`) prints every line bash reads, `-D`
  # every `$"..."` string in it, `-o history` and `-i` copy every line into
  # ~/.bash_history when bash exits, and `-i` and `-l` read ~/.bashrc and
  # the login profiles, whose syntax errors print a line of them. `-x` (`-o
  # xtrace`) prints what bash runs, which under `-n` is nothing; it goes with
  # the rest because a syntax check has no use for it. Every other option
  # letter, `-o` name and `-O` name was run under `-n` (bash 5.3) against a
  # script holding a marker, and put none of it in the output or in HOME.
  #
  # bash's own parser (shell.c, parse_shell_options) takes a word beginning
  # with `-` as options until the first word that does not, or a lone `-` or
  # `--`, which it consumes. Each letter of such a word is an option of its
  # own, so `-nv` is `-n -v`, and each `o` or `O` among them takes the next
  # unread word as its value, in order, so `-no verbose` and `-oo noexec
  # verbose` both turn verbose on. A `--word` there is not a long option --
  # bash reads those only before the first short one, and the allow row puts
  # `-n` first -- so bash rejects it and exits; one carrying a refused letter
  # (`--verbose`) is refused here all the same. The first word that is not an
  # option, and every word after it, is the script (or the `-c` string) and
  # its arguments, held to the shellcheck operand test: bash prints the line
  # a syntax error stands on, so `bash -n .env` printed a `NAME=value` line
  # whose value held a `(`.
  if [[ -n "${bash_optvals}" ]]; then
    if [[ "${bash_optvals:0:1}" == o ]]; then
      case "${words[idx]}" in
      verbose | xtrace | history) refuse "${BASH_ECHO_MSG}" ;;
      *) ;;
      esac
    fi
    bash_optvals="${bash_optvals:1}"
  elif ((bash_options)) && [[ "${words[idx]}" == - || "${words[idx]}" == -- ]]; then
    bash_options=0
  elif ((bash_options)) && [[ "${words[idx]}" == -* ]]; then
    [[ "${words[idx]}" == -*[vxilD]* ]] && refuse "${BASH_ECHO_MSG}"
    bash_optvals+="${words[idx]//[!oO]/}"
  else
    bash_options=0
    if ! path_inside_worktree "${words[idx]}" || denied_read_shape "${words[idx]}"; then
      refuse "${BASH_READ_MSG}"
    fi
  fi
done
check_gated_command

# Every test below reads a word as typed, and bash rewrites the words before
# git receives them. `$(...)`, `${x}`, `$x` and a backtick each supply words
# the operand scan never counted, so `git diff $(echo /dev/null) ./cosign.key`
# is one operand here and two at git -- one short of the refusal -- and
# `$'\x74'` is the letter t, so `--outpu$'\x74'=FILE` matches neither
# `--output` nor `--output=*` here and arrives at git as `--output=FILE`. The
# brace scan above catches a `${VAR}` and nothing else of this.
#
# They are refused rather than expanded, for the reason the brace scan gives:
# correct expansion means reimplementing bash in a hook -- nesting, quoting,
# word splitting on $IFS -- and a half-right expansion is a gate that
# disagrees with the shell in some other direction. A refusal cannot be
# half-right, and a git argument built at runtime was already outside what
# this hook can vouch for, so refusing it turns a silent pass into a visible
# refusal. Neither character has a literal form git relies on, the way
# `HEAD@{1}` relies on a brace, so unlike the brace test this one is every
# `$` and every backtick.
#
# The `$` half is scoped like the brace scan: to the words as typed of the
# command that starts at a `git` word and ends at the next separator bash
# honours, so `git diff HEAD | awk '{print $1}'` and `jq '.[$x]' f | git
# diff` are left alone while `git log -1; git diff $x` is refused at its
# own `git`. The words as typed are the right ones here as well: the
# normalized split cuts a *quoted* operator inside an argument, and a scope
# that closed there would hand `git log --grep='a|b' --outpu$'\x74'=FILE -1`
# its `$` word unwatched. A `$` *before* the first `git` word is not checked
# and does not need to be: the allow rules in .claude/settings.json match a
# literal `git diff`/`git log` prefix, so an invocation assembled out of an
# expansion (`$GIT diff ...`) matches no allow rule and prompts on its own.
expand_in_git=0
for raw_word in "${raw_words[@]+"${raw_words[@]}"}"; do
  if [[ -z "${raw_word}" ]]; then
    expand_in_git=0
    continue
  fi
  if ((expand_in_git)) && [[ "${raw_word}" == *'$'* ]]; then
    refuse "${EXPAND_MSG}"
  fi
  [[ "${raw_word//[\'\"\\]/}" == "git" ]] && expand_in_git=1
done

# The backtick half cannot use that scope: an unquoted backtick is itself a
# separator to the split above, so it closes the scope it would have to be
# refused in and leaves no word behind. It is refused on the normalized
# words instead -- where it survives as a word of its own -- from the first
# `git` word to the end of the string, the latch `--output` uses below. The
# cost is a backtick in a quoted program piped from git, which no session
# needs; the alternative is `git diff \`echo /dev/null\` ./cosign.key`.
expand_in_git=0
for word in "${words[@]+"${words[@]}"}"; do
  if ((expand_in_git)) && [[ "${word}" == *'`'* ]]; then
    refuse "${EXPAND_MSG}"
  fi
  [[ "${word}" == "git" ]] && expand_in_git=1
done

# The same latch for a shellcheck invocation, for the same reason: the
# backtick that would supply its operand (`shellcheck \`echo /etc/shadow\``)
# closes the scope the operand scan below would refuse it in.
expand_in_shellcheck=0
for word in "${words[@]+"${words[@]}"}"; do
  if ((expand_in_shellcheck)) && [[ "${word}" == *'`'* ]]; then
    refuse "${SHELLCHECK_EXPAND_MSG}"
  fi
  [[ "${word}" == "shellcheck" ]] && expand_in_shellcheck=1
done

seen_git=0
in_git=0
in_diff=0
operands=0
unresolved=0
after_dashdash=0
skip_git_option_value=0
in_shellcheck=0
skip_shellcheck_option_value=0

for ((idx = 0; idx < ${#words[@]}; idx++)); do
  word="${words[idx]}"
  kind="${kinds[idx]}"
  raw_word="${raw_words[idx]}"
  # ShellCheck reads file operands out of SHELLCHECK_OPTS as well as from the
  # command line, so `SHELLCHECK_OPTS=/etc/shadow shellcheck tests/run-tests.sh`
  # prints /etc/shadow with the operand scan below seeing only a tracked
  # script. The assignment is refused wherever it stands -- before the word,
  # after `export` or `env`, in another command of the same string -- since a
  # persistent shell carries it to the next call.
  if [[ "${kind}" != sep && "${word}" == SHELLCHECK_OPTS=* ]]; then
    refuse "${SHELLCHECK_EXPAND_MSG}"
  fi
  if [[ "${kind}" == sep ]]; then
    # Unlike `in_git`, `in_shellcheck` does not latch past a command
    # boundary. The refusal is about one command's own operands, so a path
    # belonging to some later command in the string is not its business.
    in_shellcheck=0
    skip_shellcheck_option_value=0
    # The operand scan starts over at each command boundary. `in_git` does not:
    # it latches for the rest of the command string, so an `--output` in any
    # later command of the same string -- `git log --grep=a|b
    # --output=cosign.pub -1` is `git log --grep=a` piped into `b --output=...`
    # -- is refused rather than handed back unwatched. The cost is refusing an
    # `--output` that belongs to some later non-git command; the alternative
    # is a bypass spelled with one pipe.
    seen_git=0
    in_diff=0
    skip_git_option_value=0
    continue
  fi

  # The target of a redirection is the shell's, not git's: `git diff HEAD
  # 2>&1` has one operand, and the `1` is neither a revision nor a path. The
  # targets the shell would open for writing were refused above.
  [[ "${kind}" == target ]] && continue

  # The operand scan for the other allow-listed command that opens a file it
  # is pointed at. Everything here is refused-by-default: a word this does not
  # recognise as an option is treated as a path and checked, so forgetting an
  # option costs a refused lint run rather than an unwatched read. The word
  # as typed is tested first, because the quote-stripped spelling is not the
  # path bash would hand shellcheck when it carries a tilde, a glob, a brace
  # or an expansion (see `word_bash_would_rewrite`).
  if ((in_shellcheck)); then
    if word_bash_would_rewrite "${raw_word}"; then
      refuse "${SHELLCHECK_EXPAND_MSG}"
    fi
    if ((skip_shellcheck_option_value)); then
      skip_shellcheck_option_value=0
      continue
    fi
    case "${word}" in
    # The eight short options that take a value, and the long options in the
    # space spelling Haskell's getOpt accepts (`--shell bash`). The attached
    # spellings (`-sbash`, `--shell=bash`) need no entry: they are one
    # dash-prefixed word and fall through to the catch-all below.
    #
    # `--rcfile` is deliberately absent, so its path is checked like any other
    # operand: an rc file outside the tree is not something a lint run here
    # needs. `-C` is absent too, because its argument is optional and must be
    # attached -- shellcheck reads `-C always` as the flag plus a file named
    # `always`, and so does this.
    -i | -e | -f | -o | -P | -s | -S | -W | \
      --include | --exclude | --format | --enable | --source-path | \
      --shell | --severity | --wiki-link-count)
      skip_shellcheck_option_value=1
      continue
      ;;
    # --check-sourced (-a) turns shellcheck's follow-the-source -- enabled by
    # -x on the command line, or by external-sources in an rc file -- from name
    # resolution into reporting: it prints the diagnostics, and the source line
    # above each, for a file a `. FILE` or `source FILE` directive in the
    # linted script pulls in. That file is never named on the command line, so
    # the operand scan below never sees it; a script of `. ./.env` linted with
    # `-x -a` prints the .env back. The repository lints with -x alone and
    # never with -a, so refusing it costs nothing. A short cluster carries `a`
    # as its own option letter (`-xa` is `-x -a`) until one of the value-taking
    # shorts (-i -e -f -o -P -s -S -W) consumes the rest of the cluster as its
    # value, so `-sa` is `-s a` and is left alone. shellcheck also accepts any
    # unambiguous prefix of a long option, and `--ch` is already unambiguous
    # (the only other `--c` option is `--color`), so `--check` and `--ch` are
    # --check-sourced too. Every word starting `--ch` is refused: the prefixes
    # are the option, and anything else there is an option shellcheck rejects.
    --ch*) refuse "${SHELLCHECK_SOURCED_MSG}" ;;
    # `--rcfile` in its attached spelling, the one `shellcheck --help` prints
    # (`--rcfile=RCFILE`), carries its path inside the word, so the catch-all
    # below would step over it while the space spelling is checked. Its path
    # falls through to the same operand test below. getOpt also accepts any
    # unambiguous prefix, and `--r` already is one (no other long option
    # starts `--r`), so `--rc=FILE` and `--r=FILE` are the same option.
    --r*=*) word="${word#*=}" ;;
    --*) continue ;;
    # Stdin, not a file on disk.
    -) continue ;;
    -?*)
      sc_cluster="${word#-}"
      for ((sc_i = 0; sc_i < ${#sc_cluster}; sc_i++)); do
        case "${sc_cluster:sc_i:1}" in
        a) refuse "${SHELLCHECK_SOURCED_MSG}" ;;
        i | e | f | o | P | s | S | W) break ;;
        esac
      done
      continue
      ;;
    *) ;;
    esac
    if ! path_inside_worktree "${word}" || denied_read_shape "${word}"; then
      refuse "${SHELLCHECK_MSG}"
    fi
    continue
  fi

  # Scoped to the git invocation as a whole, and checked before anything below
  # skips a dash-prefixed word: the write primitive belongs to the
  # diff-generation machinery rather than to one subcommand, so `git log -p
  # --output=FILE` and `git show --output=FILE` reach it without the word
  # `diff` appearing anywhere. `--output=x` and a bare `--output` (the space
  # form, whose path is the next word) are the two spellings; the pattern is
  # anchored so `--output-indicator-new=%` does not match it.
  #
  # This is deliberately wider than the allow list: a `git commit -m` whose
  # message happens to contain the word --output is refused too. That costs a
  # rephrased commit message; the alternative is a list of which git
  # subcommands accept the flag, and the subcommand this hook forgot is the
  # hole.
  # Brace expansion is the last rewrite bash performs that this scan can still
  # see, and it undoes both refusals below. It splits one word into several --
  # `git diff {/dev/null,./cosign.key}` is a single word here and two operands
  # to git, so the operand count never reaches 2 -- and it splits a flag name
  # apart -- `--outpu{t,t}=FILE` matches neither `--output` nor `--output=*`
  # here and arrives at git as `--output=FILE --output=FILE`. It needs no
  # variable and no subshell, so it is not one of the runtime-built arguments
  # this hook says it cannot see; it is plainly in the string and simply was
  # not expanded.
  #
  # Refused rather than expanded. Expanding means reimplementing bash's rules
  # in this hook -- nesting, `{1..9}` sequences, quoting -- and a half-right
  # expansion is a gate that disagrees with the shell in some other direction.
  # A refusal cannot be half-right. It is not every brace, though: bash leaves
  # a brace alone unless a comma or a `..` range sits inside it, and git's own
  # `@{...}` revision syntax -- `HEAD@{1}`, `main@{upstream}`, `@{-1}`,
  # `@{2.days.ago}` -- is spelled with exactly that literal form. Refusing it
  # blocks the ordinary diff against the previous commit for no gain, so the
  # test is `brace_would_expand`: a comma or `..` somewhere after a `{` and
  # before a `}`, which every expansion bash performs must have, and nothing
  # bash would leave alone needs. That test ran above, on the words as
  # typed, because the words here have had their quotes removed and a quote
  # is what keeps `{a';',b}` one word.
  #
  # Scoped to the git invocation's own words, so `awk '{print}'` and
  # `jq '{a:1}'` are untouched whether they come before, after, or without a
  # git command in the same string (see `raw_in_git` above). The cost is a
  # `${VAR}` inside a git invocation, which is a runtime-built argument this
  # hook already cannot inspect -- refusing it is stricter than the status
  # quo, not weaker. A brace *before* the first `git` word is not
  # checked and does not need to be: the allow rules in .claude/settings.json
  # match a literal `git diff`/`git log` prefix, so a git invocation assembled
  # out of braces (`{git,:} diff ...`, `g{i,i}t diff ...`) matches no allow
  # rule and prompts on its own.
  if ((in_git)); then
    case "${word}" in
    --output | --output=*) refuse "${OUT_MSG}" ;;
    esac
  fi

  if ((in_diff)); then
    if [[ "${word}" == "--" ]]; then
      if ((operands > 0)); then
        # A revision or path already stopped git's scan, so what follows is a
        # pathspec resolved against the repository, never a plain file.
        seen_git=0
        in_diff=0
      else
        # Nothing preceded the `--`: git consumes it and applies the
        # two-operand test to the words after it. Count those instead.
        after_dashdash=1
      fi
      continue
    fi
    if ((after_dashdash)); then
      # Git does not parse options here: `-x` after `--` is a path named -x.
      ((operands++))
      path_inside_worktree "${word}" || unresolved=1
      if ((operands >= 2 && unresolved)); then
        refuse "${DIFF_MSG}"
      fi
      continue
    fi
    # `-` is not an option here. Git diff reads it as the stdin operand and
    # counts it toward the same two-operand test, so `git diff /etc/shadow -`
    # prints the file with one flagless operand and one dash -- while a scan
    # that skips every dash-prefixed word sees a single operand and never
    # reaches the refusal. It is the one word git treats as an operand and a
    # loop like this one would treat as an option: every other `-x` is a flag
    # git would reject if it were not one.
    [[ "${word}" == -* && "${word}" != "-" ]] && continue
    ((operands++))
    git rev-parse --verify --quiet "${word}^{commit}" >/dev/null 2>&1 || unresolved=1
    if ((operands >= 2 && unresolved)); then
      refuse "${DIFF_MSG}"
    fi
    continue
  fi

  if ((seen_git)); then
    if ((skip_git_option_value)); then
      # The value half of a two-token git global option. Without this the
      # directory or setting is read as the subcommand, git is forgotten, and
      # the operand scan never starts at all: `git -C / diff /dev/null
      # etc/shadow` went through uninspected. No allow rule matches that
      # spelling today, so it prompts -- but a gate whose coverage depends on
      # an allow rule's exact prefix is one allow-list edit from silence.
      skip_git_option_value=0
      continue
    fi
    case "${word}" in
    # The git-level options that load a program or move git somewhere else.
    # Stepping over them was enough while the only question was where the
    # subcommand is; it is not, because each reaches past the words an allow
    # rule matched: `-c diff.external=/tmp/evil` runs that program once per
    # changed path (verified against git 2.39.5), and `-C <dir>` makes the
    # containment test below answer about a directory git has already left.
    # Both the attached and the separated value are the same option to git
    # (`-C/tmp`, `-ccolor.ui=false`), so the pattern is the prefix; in this
    # position no other git option begins with `-c` or `-C`.
    # `--git-dir`, `--bare` and `--work-tree` join them: the first two name
    # the repository whose config git loads -- the one spelling the settings
    # env's safe.bareRepository=explicit still lets reach a bare repository
    # committed into a branch -- and the third is -C for the files git reads.
    -c* | -C* | --config-env | --config-env=* | --exec-path | --exec-path=* | \
      --git-dir | --git-dir=* | --bare | --work-tree | --work-tree=*)
      refuse "${GIT_GLOBAL_MSG}"
      ;;
    # `--shallow-file FILE` is read as the shallow list before the subcommand
    # runs, and git's parse error quotes the line it cannot read.
    --shallow-file | --shallow-file=*)
      refuse "${SHALLOW_FILE_MSG}"
      ;;
    --namespace | --super-prefix | --attr-source)
      skip_git_option_value=1
      continue
      ;;
    # The same program-running primitive as `-c diff.external=` above, written
    # as a subcommand instead of as an option, and the allow row reaches it for
    # free: `Bash(git diff*)` matches by prefix, so `git difftool` is a `git
    # diff` string to the permission layer. `--extcmd=PROG` (and `-x PROG`)
    # runs PROG once per changed path, with no environment assignment and no
    # config option anywhere in the command -- the two spellings this gate
    # already refuses. Verified against git 2.47.3.
    #
    # Refused in subcommand position rather than as a word anywhere, so
    # `git log --grep=difftool` and a path of that name are untouched.
    # `mergetool` runs a program the same way, through `--tool`; no allow row
    # here reaches it today, and it is refused with difftool anyway, because a
    # gate whose coverage depends on an allow rule's exact prefix is one
    # allow-list edit from silence -- the reason `skip_git_option_value` gives
    # just below for covering `git -C`.
    difftool | mergetool)
      refuse "${DIFFTOOL_MSG}"
      ;;
    esac
    # git-level options such as --no-pager sit between `git` and the subcommand.
    [[ "${word}" == -* ]] && continue
    if [[ "${word}" == "diff" ]]; then
      in_diff=1
      operands=0
      unresolved=0
      after_dashdash=0
      continue
    fi
    seen_git=0
  fi

  if [[ "${word}" == "git" ]]; then
    seen_git=1
    in_git=1
  fi

  # The bare word, for the same reason the git latch above matches the bare
  # word: `.claude/settings.json` allows the literal `shellcheck ` prefix, so
  # `/usr/bin/shellcheck ...` matches no allow rule and prompts on its own
  # account. Position is not required either -- `FOO=bar shellcheck ./.env`
  # puts the word second -- and the cost of that is an outside path named
  # after the word in some command that is not shellcheck at all
  # (`echo shellcheck /etc/passwd`), refused where it would otherwise have
  # prompted. That is the same trade the `--output` latch above makes.
  if [[ "${word}" == "shellcheck" ]]; then
    in_shellcheck=1
    skip_shellcheck_option_value=0
  fi
done

# The export family, latched while the commands were read above and refused
# here, after every other scan, so that a more specific message gets to speak
# first: `export SHELLCHECK_OPTS=/etc/shadow; shellcheck tests/run-tests.sh`
# is the linter reading a file operand out of its own options, and
# SHELLCHECK_EXPAND_MSG names that operand. Both strings are refused either
# way; only which explanation the reader gets depends on the order.
((saw_gated && saw_export)) && refuse "${GATED_EXPORT_MSG}"

# A gated command behind a program this gate neither checks nor steps over
# (#580). Every scan above reads a gated command where it stands as a name:
# first in its command, or behind a wrapper the name scan steps over, or by
# the latches that look for a literal `git` or `shellcheck` word anywhere. No
# list of programs that run their arguments is complete, though, and a word
# that carries a whole command line is none of those. `script -qc 'git diff
# /dev/null ./.env' /dev/null` hands the quoted string to a shell and printed
# `.env`, and `setarch x86_64 bash -n -v .env` runs the linter row's command
# behind a program no wrapper list names -- `strace`, `prlimit`, `setpriv`,
# `nsenter` and `sh -c '...'` are the same shape. No allow row covers such a
# program, so Claude Code prompts for it in the default mode, but bypass and
# auto modes prompt for nothing, and this gate is then the only thing in the
# way.
#
# So behind such a program each later word where a gated command starts is
# read as a command of its own, from there to the end of the command, and so
# is each command string a later word carries: the word itself when it holds
# more than one word of its own (`sh -c '...'`), the value after a long
# option's `=` (`--command='...'`), and every tail of a short-option cluster
# (`script -qc'...'`). Each is read by running this hook on it, so it is held
# to every rule above, and the program is refused when that command would be
# refused standing alone. A command that passes alone still passes
# (`setarch x86_64 git diff HEAD`, `bash -c 'echo hi'`).
#
# A command whose name is git or another gated command (bash aside, whose
# `-c` takes a command string) is read by the scans above and not here. A
# program that prints or matches its arguments and never runs them is not
# read at all -- echo, printf, grep and rg, typed as the bare name or under
# /usr/bin or /bin -- so `echo 'git diff /dev/null ./.env'` is left alone,
# unless what it prints is piped into a shell (see `stdin_shell`);
# rg's `--pre` runs a program on each file it searches, never a command line.
# Both skips hold only when no wrapper stands in front: behind one, every
# word is a possible name and the first of them may be the wrapper's own
# argument (`exec -a echo watch -n1 '...'` takes `echo` for the zeroth
# argument and runs watch, which hands the string to a shell), so a wrapped
# command is read whatever its first word is.
# Reading again is bounded by the budget at the top of this file.
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
UNLISTED_PROGRAM_MSG='blocked: a program this gate neither checks nor steps over runs a command that is refused when it stands alone. `script -qc '"'"'git diff /dev/null ./.env'"'"' /dev/null` hands the quoted string to a shell and printed .env, and `setarch x86_64 bash -n -v .env` runs bash -n with the words after it; strace, prlimit, setpriv and sh -c are the same shape, and so is text piped or redirected into a shell with no script of its own (`echo TEXT | bash`, `bash <<< TEXT`). No allow rule covers such a program, so Claude Code prompts for it in the default mode, but bypass and auto modes prompt for nothing, so the command it runs is read here as though it stood alone. Run that command on its own instead.'

ARGUMENT_ONLY_PROGRAMS=(echo printf grep egrep fgrep rg)

# The first word of every gated command: git, and the first word of each
# GATED_PREFIXES row.
GATED_FIRST_WORDS=(git)
for prefix in "${GATED_PREFIXES[@]}"; do
  GATED_FIRST_WORDS+=("${prefix%% *}")
done

# Whether a word names one of them, as itself or as a path whose last
# component is one (`/usr/bin/shellcheck`).
names_gated_command() {
  local first
  for first in "${GATED_FIRST_WORDS[@]}"; do
    [[ "$1" == "${first}" || "$1" == */"${first##*/}" ]] && return 0
  done
  return 1
}

# Whether a command string names one of them, so that reading it could
# refuse anything: a string that names none is not read. Every character that
# cannot be part of a name counts as a boundary, a quote mark included, so
# `sh -c "git diff ..."` inside another string is still found. The shell the
# string is handed to removes quotes and backslashes and expands braces
# before it looks a name up, so `sh -c 'g""it diff /dev/null ./.env'`, `g\it`,
# `g$""it` and `g{,}it` all run git (#584): the string is read a second time
# with those characters taken out, and a word holding a glob character is
# matched as the pattern it is (`/usr/bin/g?t`). Read alone, each of these is
# refused like any other git invocation. So is an extglob pattern that
# matches one (`/usr/bin/g@(i)t`, `/usr/bin/@(x |gi)t`), read as one word up
# to the whitespace around it outside its parentheses. A name built from a
# variable (`G=gi; ${G}t`) is not found here, as the header says.
mentions_gated_command() {
  local spelled="${1//[\"\'\\\$\{\},]/}" text first word
  local -a globbed
  if [[ "${spelled}" == *[@+!?*]'('* ]]; then
    extglob_words "${spelled}"
    for word in "${extglob_found[@]}"; do
      glob_is_nameless "${word##*/}" && continue
      for first in "${GATED_FIRST_WORDS[@]}"; do
        # shellcheck disable=SC2053 # the word is matched as a pattern on purpose
        [[ "${first##*/}" == ${word##*/} ]] && return 0
      done
    done
  fi
  text=" ${1//[^A-Za-z0-9_.\/-]/ } ${spelled//[^A-Za-z0-9_.\/-]/ } "
  read -r -a globbed <<<"${spelled//[^A-Za-z0-9_.\/*?\[\]-]/ }"
  for first in "${GATED_FIRST_WORDS[@]}"; do
    [[ "${text}" == *[' /']"${first##*/}"' '* ]] && return 0
    for word in "${globbed[@]}"; do
      # shellcheck disable=SC2053 # the word is matched as a pattern on purpose
      [[ "${word}" == *[*?[]* && "${first##*/}" == ${word##*/} ]] && return 0
    done
  done
  return 1
}

# The words of a string that hold an extglob pattern, into `extglob_found`,
# each cut where bash would end it: at whitespace or an operator outside the
# pattern's parentheses, not inside them.
extglob_words() {
  local text="$1" k ch depth=0 word=''
  extglob_found=()
  for ((k = 0; k < ${#text}; k++)); do
    ch="${text:k:1}"
    if ((depth)); then
      word+="${ch}"
      if [[ "${ch}" == '(' ]]; then
        depth=$((depth + 1))
      elif [[ "${ch}" == ')' ]]; then
        depth=$((depth - 1))
      fi
      continue
    fi
    case "${ch}" in
    [$' \t\n;&<>`=|'])
      [[ "${word}" == *[@+!?*]'('* ]] && extglob_found+=("${word}")
      word=''
      ;;
    '(')
      [[ "${word}" == *[@+!?*] ]] && depth=1
      word+="${ch}"
      ;;
    *) word+="${ch}" ;;
    esac
  done
  [[ "${word}" == *[@+!?*]'('* ]] && extglob_found+=("${word}")
  return 0
}

# Whether a string, quote marks already removed, may run `env` or `exec` with
# an option: a word that is or can expand to either name (`/usr/bin/env`,
# `/usr/bin/e?v`, `en*`), and a later one that is or can expand to an option
# (`-i`, or `?i` beside a file named `-i`). The part of a word after its last
# `/` is matched as the pattern it is.
names_env_with_option() {
  local word cut found=0
  read -r -a cut <<<"${1//[^A-Za-z0-9_.\/*?-]/ }"
  for word in "${cut[@]}"; do
    ((found)) && [[ "${word}" == [-?*]* ]] && return 0
    # shellcheck disable=SC2053 # the word is matched as a pattern on purpose
    [[ "env" == ${word##*/} || "exec" == ${word##*/} ]] && found=1
  done
  return 1
}

# Whether a glob spells no letter of a name: `*`, `!(foo)`. That is a list
# of files, not a name someone typed. The letters inside a `!(...)` are the
# names it excludes, so they do not count.
glob_is_nameless() {
  local text="$1"
  while [[ "${text}" =~ ^(.*)'!('[^\(\)]*')'(.*)$ ]]; do
    text="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  done
  [[ -z "${text//[*?[\]@+()|]/}" ]]
}

# Whether a word, as typed, is one the shell turns into a gated name only by
# expanding it: a brace group (`{git,diff}` is `git diff`) or a glob
# (`/usr/bin/g?t` is `/usr/bin/git`). Sets `expansions` to each reading the
# shell can make of it, so the command is read from there as the shell will
# run it: `ls /usr/bin/g*` reads `git` alone, which passes, rather than a
# glob in command position, which is refused. A glob with no `/` matches
# files in the working directory, and the agent makes those: after
# `touch git`, `setarch x86_64 g?t diff /dev/null ./.env` ran git and printed
# the file (#593). So it is read too, but only when bash would expand it, so
# a quoted `find . -name '*.sh'` or `grep '*'` is not read as a command.
expands_to_gated_command() {
  local spelled="${1//[\"\'\\\$]/}" first text
  local -a parts
  expansions=()
  if [[ "$1" == *"{"* ]]; then
    for text in "${spelled//[\{\},]/}" "${spelled//[\{\},]/ }"; do
      read -r -a parts <<<"${text}"
      ((${#parts[@]})) && names_gated_command "${parts[0]}" && expansions+=("${parts[*]}")
    done
  fi
  if [[ "$1" == */* && "$1" == *[*?[]* ]] || word_bash_would_rewrite "$1"; then
    for first in "${GATED_FIRST_WORDS[@]}"; do
      # shellcheck disable=SC2053 # the word is matched as a pattern on purpose
      [[ "${first##*/}" == ${spelled##*/} && " ${expansions[*]} " != *" ${first} "* ]] &&
        expansions+=("${first}")
    done
  fi
  ((${#expansions[@]}))
}

# Runs this hook on `$2` as a command of its own, and refuses with its reason
# when it refuses; any exit but 0 is a refusal, so a reading that fails
# refuses too.
refuse_if_refused_alone() {
  local program="$1" inner="$2" reason status
  reason="$(jq -nc --arg c "${inner}" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget 2>&1 >/dev/null)"
  status=$?
  ((status == 0)) && return 0
  refuse "${UNLISTED_PROGRAM_MSG} Here ${program} runs \`${inner}\`, and on its own that command is refused: ${reason:-the reading exited ${status}}"
}

# Whether shell text is refused once something is exported in front of it:
# it runs a command this gate covers, which would inherit the setting.
refused_with_export() {
  mentions_gated_command "$1" &&
    ! jq -nc --arg c "export GATE_ASSIGNED=1"$'\n'"$1" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget >/dev/null 2>&1
}

# The text `open_heredocs` had read as plain text, read with its quotes. Text
# with no quote mark reads the same both ways.
for text in "${heredoc_rereads[@]}"; do
  [[ "${text}" == *[\'\"]* ]] || continue
  reason="$(jq -nc --arg c "${text}" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget 2>&1 >/dev/null)" ||
    refuse "${reason:-blocked: reading the text after a here-document failed}"
done

# Each substitution found inside double quotes, read as a command of its own
# when it names a gated command. Its end is found without reading a
# here-document in it, so the body of `--body "$(cat <<'EOF'` and a line
# with an apostrophe runs to the end of the string; read as a command, that
# text would refuse a pull request body that names nothing this gate covers.
# Read alone, a body loses what the outer string did to the shell it runs in,
# so the two outer rules are applied here: a directory change that may have
# left the checkout, before the word holding the substitution, and an export
# anywhere in the string. `cd /tmp && x="$(git diff -- notes.txt .env)"` ran
# git in /tmp, and `export GIT_EXTERNAL_DIFF=./x && echo "$(git diff)"` ran ./x.
for ((k = 0; k < ${#quoted_substs[@]}; k++)); do
  text="${quoted_substs[k]}"
  mentions_gated_command "${text}" || continue
  [[ -n "${dir_left}" ]] && ((quoted_at[k] > dir_left_at)) && refuse "${DIRCHANGE_MSG}"
  ((saw_export)) && refuse "${GATED_EXPORT_MSG}"
  reason="$(jq -nc --arg c "${text}" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget 2>&1 >/dev/null)" ||
    refuse "${reason:-blocked: reading a substitution inside double quotes failed}"
done

# The string with a quoted body holding a `"` taken out (see
# `note_quoted_rest`), so a command or substitution the walk lost behind that
# mark is read.
if [[ -n "${quoted_rest}" ]]; then
  reason="$(jq -nc --arg c "${quoted_rest}" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget 2>&1 >/dev/null)" ||
    refuse "${reason:-blocked: reading the string around a quoted substitution failed}"
fi

# Whether the command given as word indices moves the program it runs to
# another directory: `env -C DIR` (marked while the words were read),
# `unshare -w DIR` / `--wd DIR` (any cluster carrying a w, or an abbreviation
# of --wd) and `unshare --root DIR` (or an abbreviation of --root), and `find ... -execdir` / `-okdir`, which runs the command in the
# directory holding each match. Git started there is outside any repository
# and falls back to --no-index, which the operand checks (resolved against
# the checkout) never see: `unshare -w /tmp git diff -- x .env` printed
# /tmp/.env, and `find /tmp -maxdepth 0 -execdir git diff -- x .env \;`
# printed /.env. Wherever DIR points counts, as for `git -C DIR`.
command_moves_directory() {
  local idx word name has_unshare=0 has_find=0
  for idx in "$@"; do
    ((${command_names[idx]:-0})) || continue
    case "${words[idx]##*/}" in
    unshare) has_unshare=1 ;;
    find) has_find=1 ;;
    # systemd-run starts its program in / or the home directory, not here,
    # and bwrap, nsenter and flatpak-spawn take an option that picks the
    # directory or the environment it starts in (`--chdir`, `--wd` / `-w`,
    # `--directory`, `--env`): `nsenter --wd=/tmp git diff -- x .env` reads
    # /tmp/.env. So the program behind any of them is read as moved, whatever
    # options are given (#763).
    systemd-run | bwrap | nsenter | flatpak-spawn) return 0 ;;
    *) ;;
    esac
  done
  for idx in "$@"; do
    [[ "${kinds[idx]}" == word ]] || continue
    word="${words[idx]}"
    # Set only on the option of an env that is a wrapper (see `chdir_words`).
    if ((${chdir_words[idx]:-0})); then
      return 0
    elif ((has_unshare)) && [[ "${word}" =~ ^-[^-]*w ]]; then
      return 0
    elif ((has_unshare)); then
      name="${word%%=*}"
      ((${#name} >= 3)) && [[ --wd == "${name}"* ]] && return 0
      # --root=DIR makes DIR the root and the starting directory, and --r is
      # the shortest prefix that names only it.
      ((${#name} >= 3)) && [[ --root == "${name}"* ]] && return 0
    fi
    if ((has_find)) && [[ "${word}" == -execdir || "${word}" == -okdir ]]; then
      return 0
    fi
  done
  return 1
}

# One command, given as the indices of its words in order: its program is
# the first word that names a command, and every later word is read as above.
unlisted_program_refusal() {
  local indices=("$@") pos idx first=-1 names=0 program inner cut cluster text only expanded count moves_dir later_in_dir
  local -a texts expansions
  for idx in "${indices[@]}"; do
    ((${command_names[idx]:-0})) || continue
    ((first < 0)) && first=${idx}
    names=$((names + 1))
  done
  ((first >= 0)) || return 0
  program="${words[first]}"
  moves_dir=0
  command_moves_directory "${indices[@]}" && moves_dir=1
  # A directory change earlier in the string that may have left the checkout,
  # and this command after it: it is refused when it names git or another
  # gated command in a later word or in a command string a later word carries.
  # `check_gated_command` reads the command's own name and any literal `git`
  # word, so `cd /tmp && sh -c 'git diff -- x .env'` and `cd /tmp && eval
  # 'git diff -- x .env'` passed: the string read alone is a plain git diff of
  # two in-tree operands, while the shell ran git in /tmp, outside any
  # repository, where it falls back to --no-index and prints /tmp/.env.
  # `cd tests && sh -c 'git log -1'` stays inside and is left alone.
  later_in_dir=0
  [[ -n "${dir_left}" ]] && ((first > dir_left_at)) && later_in_dir=1
  if ((names == 1)); then
    [[ "${program}" == bash ]] || ! names_gated_command "${program}" || return 0
    for only in "${ARGUMENT_ONLY_PROGRAMS[@]}"; do
      case "${raw_words[first]}" in
      "${only}" | /usr/bin/"${only}" | /bin/"${only}") return 0 ;;
      *) ;;
      esac
    done
  fi
  for ((pos = 0; pos < ${#indices[@]}; pos++)); do
    idx=${indices[pos]}
    if ((idx <= first)) || [[ "${kinds[idx]}" != word ]]; then
      continue
    fi
    expansions=()
    # env and sudo set variables for the command they run, so a reading that
    # started at that command would lose them: `setarch x86_64 env
    # GIT_EXTERNAL_DIFF=./x git diff HEAD` ran ./x. Read from them too.
    if names_gated_command "${words[idx]}" || [[ "${words[idx]##*/}" == env || "${words[idx]##*/}" == sudo ]]; then
      expansions=('')
    else
      expands_to_gated_command "${raw_words[idx]}"
    fi
    for expanded in "${expansions[@]}"; do
      inner=''
      for cut in "${indices[@]:pos}"; do
        if ((cut == idx)) && [[ -n "${expanded}" ]]; then
          inner+="${redirects[cut]}${expanded} "
        else
          inner+="${redirects[cut]}${raw_words[cut]} "
        fi
      done
      # Latched, not refused here: the end of the file refuses it after the
      # settings-environment scan, as it does for `env -C DIR git`.
      ((moves_dir)) && saw_env_chdir=1
      ((later_in_dir)) && refuse "${DIRCHANGE_MSG}"
      refuse_if_refused_alone "${program}" "${inner% }"
    done
    word_as_run "${raw_words[idx]}"
    texts=()
    [[ "${unquoted}" == *[$' \t\n;&|<>()`']* ]] && texts+=("${unquoted}")
    if [[ "${unquoted}" == --*=* ]]; then
      texts+=("${unquoted#*=}")
    elif [[ "${unquoted}" =~ ^-[A-Za-z0-9]+ ]]; then
      cluster=${#BASH_REMATCH[0]}
      for ((cut = 2; cut <= cluster; cut++)); do
        texts+=("${unquoted:cut}")
      done
    fi
    # Each string is read a second time with its backslash-newline pairs
    # removed, when it has any. The shell the string is handed to drops a
    # `\<newline>` outside single quotes before it reads a word, so
    # `bash -c 'gi\<newline>t diff /dev/null ./.env'` runs git while neither
    # `gi` nor `t` is a gated name; the single quotes around the string kept
    # the pair from the join this hook makes of the command it was given.
    # The second reading can only add a refusal.
    count=${#texts[@]}
    for ((cut = 0; cut < count; cut++)); do
      [[ "${texts[cut]}" == *$'\\\n'* ]] && texts+=("${texts[cut]//$'\\\n'/}")
    done
    for text in "${texts[@]}"; do
      if [[ -n "${text}" ]] && mentions_gated_command "${text}"; then
        ((moves_dir)) && saw_env_chdir=1
        ((later_in_dir)) && refuse "${DIRCHANGE_MSG}"
        refuse_if_refused_alone "${program}" "${text}"
      fi
    done
  done
}

# The commands of the string, each as its word indices. A `$(...)` or a
# backtick substitution is a command of its own, and the command around it
# goes on after it, the way the name scan reads it: in `setarch x86_64
# $(true) bash -n -v .env` bash is still setarch's word.
current=()
outer_commands=()
in_backtick=0
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  if [[ "${kinds[idx]}" != sep ]]; then
    current+=("${idx}")
    continue
  fi
  # shellcheck disable=SC2016 # the literal `$(` and `$)` are separator names
  case "${words[idx]}" in
  '$(')
    outer_commands+=("${current[*]-}")
    current=()
    ;;
  '$)' | '`')
    if [[ "${words[idx]}" == '`' ]] && ((!in_backtick)); then
      in_backtick=1
      outer_commands+=("${current[*]-}")
      current=()
      continue
    fi
    [[ "${words[idx]}" == '`' ]] && in_backtick=0
    ((${#current[@]})) && unlisted_program_refusal "${current[@]}"
    current=()
    if ((${#outer_commands[@]})); then
      read -r -a current <<<"${outer_commands[-1]}"
      unset 'outer_commands[-1]'
    fi
    ;;
  *)
    ((${#current[@]})) && unlisted_program_refusal "${current[@]}"
    current=()
    ;;
  esac
done
((${#current[@]})) && unlisted_program_refusal "${current[@]}"
for text in "${outer_commands[@]}"; do
  read -r -a current <<<"${text}"
  ((${#current[@]})) && unlisted_program_refusal "${current[@]}"
done

# A shell with no script and no `-c` reads its commands from standard input
# (and so does one that a `-c` string starts that way), so text piped or
# redirected into one runs as though it were typed: `echo
# 'git log --output=x' | bash` and `bash <<< 'git log --output=x'` write the
# file, while the words of the string hold only an echo and a bash (#885).
# So the text each such shell is handed is worked out here and read as a
# command of its own, by the same rules as a string after `sh -c`. The text is
# what an `echo` or `printf` prints, the printf format included, and what a
# here-string holds. It follows a pipeline through its other commands (`cat
# <<< '...' | bash`) and out of a group, a loop, an `if` or a substitution
# (`{ echo '...'; } | sh`, `bash <(echo '...')`). A here-document body is
# among the words of the string and every scan above has read it. The `source`
# and `.` builtins run such text in this shell (`source <(echo '...')`,
# `. /dev/stdin <<< '...'`), so they are read as a shell is (#888). An `exec`
# with no command keeps what it opens for the rest of the shell (`exec 3<<<
# '...'; bash <&3`), so its text is kept and read again with the text of every
# later shell, `source` or `.` (#894). Which descriptor the later command reads
# is not worked out, nor whether the `exec` stood in a subshell; both can only
# over-refuse, and only when a shell reading one of those texts would be
# refused. Each opened text is read on its own, every here-string and process
# substitution apart, so an unmatched quote in one does not hide the next.
#
# Not seen: text this string does not hold (a file, another program's output,
# a variable's value), a redirection after a group (`{ bash; } <<< '...'`),
# what a function or a `case` prints into a shell, text redirected into a
# process substitution (`echo '...' > >(bash)`), text xargs turns into the operand of a shell (`echo '...' |
# xargs -0 bash -c`), a shell named only inside another program's `-c` string
# (`flock FILE -c 'exec sh'`), and a shell that a `-c` string starts with
# quotes, a redirection or an assignment around it (`bash -c 'bash
# 2>/dev/null'`, `bash -c 'NAME=value bash'`).

# Puts what `printf` prints for these arguments into the caller's `printed`. The
# builtin itself prints it, so escapes, widths and precisions are read as bash
# reads them. Two things it does besides printing are kept from it, because
# the name they store into can be `x[$(command)]`, which runs the command:
# `-v NAME` is printed as text here, since `--` ends the options, and a format
# holding `%n` is not run but noted, and refused if a shell reads such text.
# So is one with an indexed conversion, width or precision (`%1$s`, `%*2$s`,
# `%.*2$s`): /usr/bin/printf and `env printf` start coreutils printf, which
# prints it, and the builtin does not.
printf_assigns_re='%[^[:alpha:]%\\]*[hjlLtz]*n'
printf_indexed_re='%[^[:alpha:]%\\]*[0-9]\$'
printf_text() {
  [[ "${1-}" == -- ]] && shift
  local format="${1-}"
  if [[ "${format//%%/}" =~ ${printf_assigns_re} || "${format//%%/}" =~ ${printf_indexed_re} ]]; then
    fed_unread=1
  else
    # shellcheck disable=SC2059 # the format is the command's own, on purpose
    { printed="$(builtin printf -- "$@")"; } 2>/dev/null
  fi
}

# Whether a script operand is text the shell already holds open: a process
# substitution, standard input, or another descriptor (`source /dev/fd/3 3<<<
# '...'`). The kernel reads `/dev//stdin`, `/dev/./stdin` and
# `/dev/../dev/stdin` as the same file, so the path is matched by its `/dev/`
# or `/proc/` and its last name, not by one spelling. The last name may be a
# variable, which is how the descriptor `exec {fd}<<< '...'` picks is written
# (`source /dev/fd/$fd`).
descriptor_path_re='/(dev|proc)/(.*/)?(stdin|[0-9]+|[$][{]?[A-Za-z_][A-Za-z0-9_]*[}]?)$'
names_descriptor() {
  [[ "$1" == '<(' || "$1" =~ ${descriptor_path_re} ]]
}

# Whether a command, given as its words from its name on, starts a shell that
# takes its commands from standard input. The shell may stand behind any
# program that runs its arguments (`setarch x86_64 sh`), so the first word that
# names one counts, except behind a program that takes the word as data: one
# that prints or matches its arguments, gh (`--label bash`) and a gated command
# (`shellcheck -s bash -`). The shell reads standard input with no operand,
# with `-s`, or when its script is standard input, another descriptor or a
# process substitution, whose output is text of this string too. Behind
# another program, a word named like a shell may be that program's own operand
# (`flock /tmp/sh sh`), so when it seems to have a script, the words from that
# script on are looked at too.
# `source` and `.` start no shell, but run the same text when their file is
# one of those. The string after each `-c` is added to the caller's
# `shell_string`.
stdin_shell() {
  local behind=0 string_follows=0 reads_stdin=0 segment
  local -a segments inner
  [[ " ${ARGUMENT_ONLY_PROGRAMS[*]} gh " == *" $1 "* ]] && return 1
  [[ "$1" != bash ]] && names_gated_command "$1" && return 1
  if [[ "$1" == source || "$1" == . ]]; then
    [[ "${2-}" == -- ]] && shift
    names_descriptor "${2-}"
    return
  fi
  while (($#)); do
    case "${1##*/}" in
    sh | bash | dash | ash | ksh | zsh) break ;;
    *) behind=1; shift ;;
    esac
  done
  (($#)) || return 1
  shift
  while (($#)); do
    case "$1" in
    - | --) shift; break ;;
    --rcfile | --init-file) shift ;;
    --*) ;;
    -*c*) string_follows=1; [[ "$1" == *[oO]* ]] && shift ;;
    # `-s` is noted, not returned on: a `-c` may still follow, and its
    # string has to reach `shell_string`.
    -*s*) reads_stdin=1; [[ "$1" == *[oO]* ]] && shift ;;
    [-+]*[oO]*) shift ;; # `-o pipefail`, `-euo pipefail`: a value follows
    [-+]*) ;;
    *) break ;;
    esac
    shift
  done
  # A shell that the `-c` string starts inherits standard input (`bash -c
  # bash`), so each command of that string is asked the same question.
  if ((string_follows)); then
    segment="${1-}" # `bash -c` with nothing after it
    shell_string+="${segment}"$'\n'
    mapfile -t segments <<<"${segment//[;&|()]/$'\n'}"
    for segment in "${segments[@]}"; do
      read -r -a inner <<<"${segment}"
      ((${#inner[@]})) && stdin_shell "${inner[@]}" && return 0
    done
    ((reads_stdin))
    return
  fi
  ((reads_stdin)) && return 0
  names_descriptor "${1-/dev/stdin}" && return 0
  ((behind)) && stdin_shell "$@"
}

# The string is walked once with one entry per open group in each of these,
# the whole string being entry 0: what opened the group, the indices of the
# command being read, the text on the group's standard input, the text on that
# command's, the text substitutions and groups inside that command printed (once
# joined and once kept apart, divided by `\x1e`), and all the text the group has
# printed.
open_fed_group() {
  fed_depth=$((fed_depth + 1))
  fed_kind[fed_depth]="$1"
  fed_base[fed_depth]="${fed_in[fed_depth - 1]}"
  fed_in[fed_depth]="${fed_in[fed_depth - 1]}"
  fed_stage[fed_depth]='' fed_extra[fed_depth]='' fed_out[fed_depth]=''
}

# Ends the innermost group when `$1` is what opened it. A `)` that ends a
# `case` pattern, or a stray closing word in a here-document body, ends none.
close_fed_group() {
  if [[ "${fed_kind[fed_depth]}" == "$1" ]]; then
    fed_depth=$((fed_depth - 1))
    fed_extra[fed_depth]+="${fed_out[fed_depth + 1]}"
    fed_parts[fed_depth]+="${fed_out[fed_depth + 1]}"$'\x1e'
  fi
}

# The command being read ends, at a pipe when `$1` is 1. An echo or a printf
# replaces the text on its standard input with its own; any other command is
# taken to pass it on. A shell that reads the text is held to the outer rules
# that a reading of the text alone would lose, as a quoted substitution is
# above: a directory change that may have left the checkout, a program that
# starts the shell somewhere else, an assignment in front of the shell
# (`GIT_EXTERNAL_DIFF=./x bash <<< 'git diff HEAD'`), and an export.
end_fed_command() {
  local idx first=-1 assigned=0 sets_env=0 execs=0 k out="${fed_in[fed_depth]}" printed script='' shell_string='' text later
  local -a indices args=() heres=() parts=()
  [[ -n "${fed_stage[fed_depth]}${fed_extra[fed_depth]}" ]] || return
  read -r -a indices <<<"${fed_stage[fed_depth]}"
  for idx in "${indices[@]}"; do
    ((${exec_names[idx]:-0})) && execs=1
    if ((first < 0 && ${command_names[idx]:-0})); then
      first=${idx}
    fi
    if ((first < 0)) && [[ "${kinds[idx]}" == word && "${words[idx]}" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]]; then
      assigned=1
    fi
    # A here-document body is standard input as a here-string is.
    if [[ -n "${heredoc_bodies[idx]-}" ]]; then
      out+=$'\n'"${heredoc_bodies[idx]}"
      heres+=("${heredoc_bodies[idx]}")
    fi
    if [[ "${redirects[idx]}" == '<<<' ]]; then
      word_as_run "${raw_words[idx]}"
      out+=$'\n'"${unquoted}"
      heres+=("${unquoted}")
    elif ((first >= 0)) && [[ "${kinds[idx]}" == word ]]; then
      word_as_run "${raw_words[idx]}"
      args+=("${unquoted}")
      # env and sudo take assignments of their own, wherever they stand
      # (`setarch x86_64 env NAME=value bash`).
      ((sets_env)) && [[ "${unquoted}" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]] && assigned=1
      [[ "${unquoted##*/}" == env || "${unquoted##*/}" == sudo ]] && sets_env=1
    fi
  done
  # The echo or printf may stand behind a program that runs it (`setarch
  # x86_64 printf`). There its text is added to the input, not put in its
  # place, since the word may only be an operand (`tee printf`).
  for ((k = 0; k < ${#args[@]}; k++)); do
    case "${args[k]}" in
    echo | */echo)
      # shellcheck disable=SC2116 # echo reads its own options (-n, -e) here
      { printed="$(builtin echo "${args[@]:k+1}")"; } 2>/dev/null
      ;;
    printf | */printf)
      printed=''
      printf_text "${args[@]:k+1}"
      ;;
    *) continue ;;
    esac
    ((k)) && printed="${out}"$'\n'"${printed}"
    out="${printed}"
    break
  done
  out+="${fed_extra[fed_depth]}"
  # An exec that names no command leaves its text open for later commands.
  if ((execs && first < 0)); then
    mapfile -d $'\x1e' -t parts < <(printf '%s' "${fed_parts[fed_depth]-}")
    fed_exec+=("${fed_in[fed_depth]}" "${heres[@]}" "${parts[@]}")
  fi
  if stdin_shell "${args[@]-}"; then
    ((fed_unread)) && refuse "${UNLISTED_PROGRAM_MSG} Here a printf format holds %n, which stores a number in a variable, or an indexed conversion, which only some printf programs read, so the text a shell reads is not worked out."
    # A here-document body was also read above as commands run here, whichever
    # command it fed, so a shell started somewhere else is held to all of them.
    for idx in "${!words[@]}"; do
      ((body_flags[idx])) && script+="${raw_words[idx]} "
    done
    # One here-string or here-document with nothing else to read is already
    # the whole of `out`; reading it twice doubles the time a long body takes.
    ((${#heres[@]} == 1)) && [[ "${out}" == $'\n'"${heres[0]}" ]] && heres=()
    # What the shell is handed, then each here-string, here-document body and
    # text an exec opened by itself: joined, an unmatched quote in one hides the next.
    for text in "${out}" "${heres[@]}" "${fed_exec[@]}"; do
      if command_moves_directory "${indices[@]}" && mentions_gated_command "${text} ${script}"; then
        refuse "${DIRCHANGE_MSG}"
      fi
      if ((assigned)) && mentions_gated_command "${text} ${script}"; then
        refuse "${GATED_ENV_MSG}"
      fi
      if mentions_gated_command "${text}"; then
        [[ -n "${dir_left}" ]] && ((first > dir_left_at)) && refuse "${DIRCHANGE_MSG}"
        ((saw_export)) && refuse "${GATED_EXPORT_MSG}"
        refuse_if_refused_alone "${args[0]}" "${text}"
      fi
      # source runs the text in this shell, so what it exports, sets or
      # changes directory to reaches the rest of the string: the text is read
      # with a harmless git command after it. A function or trap it defines
      # also runs after a change written below the `source`, so when the
      # string has one that leaves, the text is read with `cd /` after it too.
      if [[ "${args[0]}" == source || "${args[0]}" == . ]] && mentions_gated_command "${command_string}"; then
        source_texts+="${text}"$'\n'
        later=$'\n''git status'
        [[ -n "${dir_left}" ]] && later+=$'\n''cd /'
        refuse_if_refused_alone "${args[0]}" "${text}${later}"
      fi
    done
  fi
  # A shell hands its environment to the commands of its `-c` string, so
  # `GIT_EXTERNAL_DIFF=./x bash -c 'git diff HEAD'` ran ./x while the string
  # read alone is a plain git diff (#888). So the string is read again with an
  # export in front of it, which is refused when it runs a command this gate
  # covers and passes otherwise (`CI=1 bash -c 'bash check.sh'`). A shell that
  # the string starts in turn is held to the same rule by that reading, which
  # is why an export in this string counts here as well.
  if ((assigned || saw_export)) && refused_with_export "${shell_string}"; then
    ((assigned)) && refuse "${GATED_ENV_MSG}"
    refuse "${GATED_EXPORT_MSG}"
  fi
  if (($1)); then
    fed_in[fed_depth]="${out}"
  else
    fed_out[fed_depth]+=$'\n'"${out}"
    fed_in[fed_depth]="${fed_base[fed_depth]}"
  fi
  fed_stage[fed_depth]=''
  fed_extra[fed_depth]=''
  fed_parts[fed_depth]=''
}

# Only a string that names a shell, `source` or `.` is walked, to spare the
# budget. The name is looked for with quotes and backslashes taken out, since
# bash runs `'.'` and `s\ource` as the builtins.
fed_reader_re='(^|[^A-Za-z0-9_])((ba|da|a|k|z)?sh|source)([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_./])[.][[:space:]]'
fed_reader_text="${command_string//\\$'\n'/}"
fed_reader_text="${fed_reader_text//[\\\"\']/}"
if [[ "${fed_reader_text}" =~ ${fed_reader_re} ]]; then
  fed_depth=0
  fed_unread=0 # some printf of this string has a format holding `%n`
  # `fed_exec` holds each text an exec with no command has opened so far.
  fed_kind=('') fed_stage=('') fed_base=('') fed_in=('') fed_extra=('') fed_out=('') fed_exec=() fed_parts=('')
  # One step past the end, where the last command ends.
  for ((idx = 0; idx <= ${#words[@]}; idx++)); do
    if ((idx < ${#words[@]})) && [[ "${kinds[idx]}" != sep ]]; then
      if [[ -z "${fed_stage[fed_depth]}" ]]; then
        case "${raw_words[idx]}" in
        '{' | if | while | until | for | select) open_fed_group '{'; continue ;;
        '}' | fi | done) close_fed_group '{'; continue ;;
        '!' | then | else | elif | do | time) continue ;;
        *) ;;
        esac
      fi
      fed_stage[fed_depth]+="${idx} "
      continue
    fi
    # shellcheck disable=SC2016 # the literal `$(`, `$)` and backtick are separator names
    case "${words[idx]-}" in
    '(' | '$(') open_fed_group '(' ;;
    ')' | '$)')
      end_fed_command 0
      close_fed_group '('
      # `f()`: the body that follows is a group of its own.
      [[ "${words[idx - 1]}" == '(' ]] && fed_stage[fed_depth]=''
      ;;
    '`')
      if [[ "${fed_kind[fed_depth]}" == '`' ]]; then
        end_fed_command 0
        close_fed_group '`'
      else
        open_fed_group '`'
      fi
      ;;
    '|')
      # `||` is two separators and pipes nothing.
      fed_piped=1
      [[ "${words[idx + 1]-}" == '|' ]] && fed_piped=0
      end_fed_command "${fed_piped}"
      ;;
    *) end_fed_command 0 ;;
    esac
  done
fi

# The wrappers the settings pass below steps over: the ones the name scan
# above steps over, and the programs that run the command after their own
# options (setsid, ionice, chrt, taskset, unshare, flock).
is_settings_env_wrapper() {
  case "$1" in
  command | builtin | exec | env | nohup | nice | noglob | xargs | timeout | stdbuf | sudo | doas | \
    setsid | ionice | chrt | taskset | unshare | flock) return 0 ;;
  *) return 1 ;;
  esac
}

# Whether a word (`NAME` or `NAME=value`, quotes already removed) names one of
# the variables .claude/settings.json uses to set safe.bareRepository=explicit.
# Bash and env read names case-sensitively, so the match is too.
names_settings_env() {
  [[ "${1%%=*}" == GIT_CONFIG* ]]
}

# Whether a name a builtin assigns (`read NAME`, `printf -v NAME`, `for NAME
# in ...`) is one the settings pass guards: a settings variable, or HOME or
# PATH, which are already exported (see the statement rule below). A
# subscript (`PATH[0]`, `PATH[00]`) assigns the variable itself.
assigns_settings_env() {
  names_settings_env "$1" || [[ "$1" =~ ^(HOME|PATH)(\[[^]]*\])?$ ]]
}

# Names an earlier `declare`, `typeset` or `local` gave the integer (-i) or
# nameref (-n) attribute, space-separated. A value stored in one is read as
# arithmetic, or as the name of the variable the nameref then sets, so
# `declare -i n; n=HOME=5` sets HOME (#802).
typed_names=' '
is_typed_name() {
  [[ "${typed_names}" == *" ${1%%\[*} "* ]]
}

# One simple command, as the quote-removed words between two separators:
# refuse it when it takes the settings environment away from what runs after
# it. Read on its own pass, after every other refusal, so the messages the
# earlier rules already give (an inline `GIT_CONFIG_COUNT=0 git log`, an
# `export GIT_CONFIG_COUNT=0; git log`) are unchanged. The leading words are
# walked as bash and the wrappers read them: assignments, then wrapper names
# with their own options, then the command's name and its operands.
check_settings_env_segment() {
  local -a seg=("$@") parts=()
  local n=${#seg[@]} i=0 cur='' word base opt value j ch
  # Read only in the branch for another wrapper, after its name has set it.
  local prev_opt=0
  ((n)) || return 0
  # The words that can open a command and come before its name. A `(` is a
  # separator, never a word here, and `}`, `fi` and `done` only close a
  # command: bash allows no word after them in the same one.
  while ((i < n)); do
    case "${seg[i]}" in
    '{' | '!' | if | then | else | elif | do | while | until | time | coproc) ((i++)) ;;
    # A `function NAME` header, with its name: the body after it is read at
    # command position, as after `NAME() {`, so `function f { HOME=/tmp; }`
    # is the statement it holds.
    function) i=$((i + 2)) ;;
    *) break ;;
    esac
  done
  # Leading assignments. A statement made only of them (`GIT_CONFIG_COUNT=0;
  # git log -p`) changes the value the shell already exports to every later
  # command; one in front of a command changes it for that command.
  while ((i < n)) && [[ "${seg[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]]; do
    names_settings_env "${seg[i]}" && refuse "${SETTINGS_ENV_MSG}"
    # The words are quote-removed, so this reads `'n'=HOME=1` and `n\=HOME=1`
    # too, which the pass over the raw string below cannot (it needs a bare name).
    is_typed_name "${seg[i]%%[+=]*}" && names_arithmetic_env "${seg[i]#*=}" && refuse "${SETTINGS_ENV_MSG}"
    ((i++))
  done
  # HOME and PATH are already exported, so a statement made only of
  # assignments (`HOME=planted; git log -p`, `PATH=planted:$PATH; git log -1`)
  # changes what every later command of the string runs under: git reads
  # planted/.gitconfig, or a different git is found. In front of a command the
  # assignment has a refusal of its own.
  if ((i == n)); then
    for word in "${seg[@]}"; do
      [[ "${word}" =~ ^(HOME|PATH)(\[[^]]*\])?\+?= ]] && refuse "${SETTINGS_ENV_MSG}"
    done
  fi
  # The wrapper chain (`timeout 5 env -i git`, `nice -n 5 exec -c git`).
  while ((i < n)); do
    word="${seg[i]}"
    base="${word##*/}"
    if is_settings_env_wrapper "${base}" &&
      [[ "${word}" == "${base}" || "${word}" == "/usr/bin/${base}" || "${word}" == "/bin/${base}" ]]; then
      cur="${base}"
      prev_opt=0
      ((i++))
      continue
    fi
    case "${cur}" in
    env)
      if [[ "${word}" == - ]]; then
        refuse "${SETTINGS_ENV_MSG}" # env's older spelling of -i
      elif [[ "${word}" == -- ]]; then
        cur=''
      elif [[ "${word}" == --* ]]; then
        # A long option, or an unambiguous abbreviation of one.
        opt="${word%%=*}"
        if ((${#opt} >= 3)) && [[ --ignore-environment == "${opt}"* ]]; then
          refuse "${SETTINGS_ENV_MSG}"
        fi
        if ((${#opt} >= 3)) && [[ --unset == "${opt}"* ]]; then
          if [[ "${word}" == *=* ]]; then
            value="${word#*=}"
          else
            ((i++))
            value="${seg[i]-}"
          fi
          names_settings_env "${value}" && refuse "${SETTINGS_ENV_MSG}"
        elif ((${#opt} >= 3)) && [[ --split-string == "${opt}"* ]]; then
          # env splits the string into words and reads them as its own
          # arguments, options included: `env --split '-i git log -p'`
          # empties the environment. Read them in its place.
          if [[ "${word}" == *=* ]]; then
            value="${word#*=}"
          else
            ((i++))
            value="${seg[i]-}"
          fi
          read -ra parts <<<"${value}"
          seg=("${seg[@]:0:i+1}" "${parts[@]}" "${seg[@]:i+1}")
          n=${#seg[@]}
        elif [[ "${word}" != *=* ]] && ((${#opt} >= 3)) &&
          { [[ --chdir == "${opt}"* ]] || [[ --argv0 == "${opt}"* ]]; }; then
          ((i++)) # the option's value
        fi
      elif [[ "${word}" == -* ]]; then
        # A cluster of short options: -i empties the environment; -u, -C, -a and
        # -S take the rest of the word, or the next word, as their value.
        for ((j = 1; j < ${#word}; j++)); do
          ch="${word:j:1}"
          [[ "${ch}" == i ]] && refuse "${SETTINGS_ENV_MSG}"
          if [[ "${ch}" == [uCSa] ]]; then
            value="${word:j+1}"
            if [[ -z "${value}" ]]; then
              ((i++))
              value="${seg[i]-}"
            fi
            [[ "${ch}" == u ]] && names_settings_env "${value}" && refuse "${SETTINGS_ENV_MSG}"
            break
          fi
        done
      elif [[ "${word}" == *=* ]]; then
        # env reads any word with an = before its command as an assignment.
        names_settings_env "${word}" && refuse "${SETTINGS_ENV_MSG}"
      else
        cur='' # the command env runs; read it as a name (or another wrapper)
        continue
      fi
      ((i++))
      ;;
    exec)
      if [[ "${word}" == -- ]]; then
        cur=''
      elif [[ "${word}" == -* ]]; then
        # -c empties the environment wherever it stands among exec's options,
        # including after `-a NAME` (bash keeps reading options there).
        [[ "${word:1}" == *c* ]] && refuse "${SETTINGS_ENV_MSG}"
        [[ "${word}" == *a ]] && ((i++)) # -a NAME takes the next word
      else
        cur=''
        continue
      fi
      ((i++))
      ;;
    '') break ;; # the command's name
    *)
      # Any other wrapper: step over its options, an option's value and a bare
      # number or duration (`timeout -s KILL 5`, `nice -n 5`).
      if [[ "${word}" == -*=* ]]; then
        prev_opt=0
      elif [[ "${word}" == -* ]]; then
        # These wrappers take no option with a value, so the next word is the
        # command: `command -p unset GIT_CONFIG_COUNT` runs unset.
        case "${cur}" in
        command | builtin | nohup | noglob) prev_opt=0 ;;
        *) prev_opt=1 ;;
        esac
      elif [[ "${word}" =~ ^[0-9.]+[smhd]?$ ]] || ((prev_opt)); then
        prev_opt=0
      else
        break
      fi
      ((i++))
      ;;
    esac
  done
  ((i < n)) || return 0
  local name="${seg[i]}"
  local -a rest=("${seg[@]:i+1}")
  case "${name}" in
  unset)
    for word in "${rest[@]}"; do
      [[ "${word}" == -* ]] && continue
      names_settings_env "${word}" && refuse "${SETTINGS_ENV_MSG}"
    done
    ;;
  export | declare | typeset | local | readonly)
    # `export -n NAME` and `declare/typeset/local +x NAME` stop exporting it;
    # an assignment through any of them sets a new value. `declare -n r=NAME`
    # makes r another name for NAME, so a later `r=0` assigns NAME.
    # `declare -i n=VALUE` reads VALUE as arithmetic, which can assign a
    # name it mentions (`local -i n=GIT_CONFIG_COUNT=0`); the pass over the
    # string below reads the value of every integer name, here and in a
    # plain `n=VALUE`.
    local unexports=0 namerefs=0 typed=0
    for word in "${rest[@]}"; do
      [[ "${name}" == export && "${word}" =~ ^-[^-]*n ]] && unexports=1
      [[ "${name}" != export && "${word}" =~ ^\+.*x ]] && unexports=1
      [[ "${name}" != export && "${word}" =~ ^-[^-]*n ]] && namerefs=1
      [[ "${name}" != export && "${name}" != readonly && "${word}" =~ ^-[^-]*[in] ]] && typed=1
    done
    for word in "${rest[@]}"; do
      [[ "${word}" == [-+]* ]] && continue
      ((typed)) && typed_names+="${word%%[[+=]*} "
      if ((typed)) || is_typed_name "${word%%[+=]*}"; then
        [[ "${word}" == *=* ]] && names_arithmetic_env "${word#*=}" && refuse "${SETTINGS_ENV_MSG}"
      fi
      ((namerefs)) && [[ "${word}" == *=* ]] && assigns_settings_env "${word#*=}" && refuse "${SETTINGS_ENV_MSG}"
      # HOME and PATH are already exported, so `declare PATH=planted:$PATH`,
      # `readonly PATH=...` and `typeset -g PATH=...` change what every later
      # command runs under even though they export nothing new.
      [[ "${word}" =~ ^(HOME|PATH|XDG_CONFIG_HOME)(\[[^]]*\])?\+?= ]] && refuse "${SETTINGS_ENV_MSG}"
      names_settings_env "${word}" || continue
      ((unexports)) && refuse "${SETTINGS_ENV_MSG}"
      [[ "${word}" == *=* ]] && refuse "${SETTINGS_ENV_MSG}"
    done
    ;;
  printf)
    # `printf -v NAME` stores the output in NAME instead of printing it. bash
    # reads -v only as printf's first option, joined or as its own word.
    # Into an integer or nameref name the value is known only when it runs.
    if [[ "${rest[0]-}" == -v ]]; then
      assigns_settings_env "${rest[1]-}" && refuse "${SETTINGS_ENV_MSG}"
      is_typed_name "${rest[1]-}" && refuse "${SETTINGS_ENV_MSG}"
    elif [[ "${rest[0]-}" == -v?* ]]; then
      assigns_settings_env "${rest[0]#-v}" && refuse "${SETTINGS_ENV_MSG}"
      is_typed_name "${rest[0]#-v}" && refuse "${SETTINGS_ENV_MSG}"
    fi
    ;;
  read | mapfile | readarray | wait | getopts)
    # Every operand is read as a name, and so is the rest of an option cluster
    # (`read -raNAME`). An option value that happens to be one of the names
    # (`read -p PATH line`) is refused as well, which only over-refuses.
    # `wait -p NAME` and `getopts OPTSTRING NAME` store into their NAME too.
    for word in "${rest[@]}"; do
      [[ "${word}" =~ ^-[a-z]*(.*)$ ]] && word="${BASH_REMATCH[1]}"
      assigns_settings_env "${word}" && refuse "${SETTINGS_ENV_MSG}"
      # What is read into an integer or nameref name is known only when it
      # runs, so storing into one is refused outright.
      is_typed_name "${word}" && refuse "${SETTINGS_ENV_MSG}"
    done
    ;;
  for | select)
    # `for NAME in ...; do git log -p; done` assigns NAME before every pass.
    assigns_settings_env "${rest[0]-}" && refuse "${SETTINGS_ENV_MSG}"
    # Into an integer or nameref name each listed word is stored as a value.
    if is_typed_name "${rest[0]-}"; then
      for word in "${rest[@]:1}"; do
        names_arithmetic_env "${word}" && refuse "${SETTINGS_ENV_MSG}"
      done
    fi
    ;;
  let)
    # Any operand is an arithmetic expression that can assign a variable it
    # mentions (`let GIT_CONFIG_COUNT=0`, `let HOME=0` makes git read 0/.gitconfig).
    for word in "${rest[@]}"; do
      [[ "${word}" =~ (^|[^A-Za-z0-9_])(GIT_CONFIG|HOME([^A-Za-z0-9_]|$)|PATH([^A-Za-z0-9_]|$)) ]] &&
        refuse "${SETTINGS_ENV_MSG}"
    done
    ;;
  eval)
    # eval joins its operands with spaces and runs the result, so a quoted
    # string (`eval 'unset GIT_CONFIG_COUNT'`) is one word here and a command
    # there. Read it as commands of its own: quotes and backslashes removed,
    # each separator ending one.
    local text="${rest[*]-}" line
    text="${text//[\'\"\\]/}"
    text="${text//[;&|(){}]/$'\n'}"
    while IFS= read -r line; do
      read -ra parts <<<"${line}"
      ((${#parts[@]})) && check_settings_env_segment "${parts[@]}"
    done <<<"${text}"
    ;;
  git | echo | grep | egrep | fgrep) ;; # git reads its own operands; the others only print or match
  *)
    # A program the wrapper walk does not step over (`flock /tmp/l env -i
    # git`, `watch env -i git`, `setsid env -u NAME git`) runs the words
    # after it. Read each tail that starts at a word able to drop the
    # setting as a command of its own, so a longer tail is never skipped.
    local k
    for ((k = i + 1; k < n; k++)); do
      case "${seg[k]}" in
      env | exec | eval | unset | export | declare | typeset | local | readonly)
        check_settings_env_segment "${seg[@]:k}"
        ;;
      *) ;;
      esac
    done
    ;;
  esac
  return 0
}

# Arithmetic assigns with no NAME=value word once its operator has spaces
# round it: `(( PATH = 1 ))` and `: $(( HOME = 1 ))` change an exported
# variable the next git reads. The expression runs from the two opening
# parens to the parens that close them, and any whole name in it that the
# rules above guard is refused, so a name that is only read (`(( PATH ))`) is
# refused too, which only over-refuses. A single paren is a subshell, not
# arithmetic. A double-quoted expansion is one word and is read from the word.
ARITHMETIC_GUARDED_NAME='(^|[^A-Za-z0-9_])(HOME|PATH|XDG_CONFIG_HOME|GIT_CONFIG[A-Za-z0-9_]*)([^A-Za-z0-9_]|$)'
# `$[ ... ]` is the older spelling of `$(( ... ))`. It is written with its
# spaces as separate words, so the words up to the one holding the closing
# bracket are read.
# shellcheck disable=SC2016 # the literal `$[` is the text matched
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  [[ "${kinds[idx]}" == word && "${words[idx]}" == *'$['* ]] || continue
  bracket_text="${words[idx]#*'$['}"
  [[ "${bracket_text}" =~ ${ARITHMETIC_GUARDED_NAME} ]] && refuse "${SETTINGS_ENV_MSG}"
  [[ "${bracket_text}" == *']'* ]] && continue
  for ((k = idx + 1; k < ${#words[@]}; k++)); do
    [[ "${kinds[k]}" == word ]] || continue
    [[ "${words[k]}" =~ ${ARITHMETIC_GUARDED_NAME} ]] && refuse "${SETTINGS_ENV_MSG}"
    [[ "${words[k]}" == *']'* ]] && break
  done
done
# shellcheck disable=SC2016 # '$((' and '$(' are the literal spellings being matched
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  if [[ "${kinds[idx]}" == word && "${words[idx]}" == *'$(('* ]] &&
    [[ "${words[idx]}" =~ ${ARITHMETIC_GUARDED_NAME} ]]; then
    refuse "${SETTINGS_ENV_MSG}"
  fi
  [[ "${kinds[idx]}" == sep && ( "${words[idx]}" == '(' || "${words[idx]}" == '$(' ) ]] || continue
  ((idx + 1 < ${#words[@]})) || continue
  [[ "${kinds[idx + 1]}" == sep && "${words[idx + 1]}" == '(' ]] || continue
  depth=2
  for ((k = idx + 2; k < ${#words[@]} && depth > 0; k++)); do
    if [[ "${kinds[k]}" == sep ]]; then
      case "${words[k]}" in
      '(' | '$(') ((depth++)) ;;
      ')' | '$)') ((depth--)) ;;
      *) ;;
      esac
    elif [[ "${kinds[k]}" == word && "${words[k]}" =~ ${ARITHMETIC_GUARDED_NAME} ]]; then
      refuse "${SETTINGS_ENV_MSG}"
    fi
  done
done

# Inside `[[ ]]` both operands of a number test are arithmetic:
# `[[ x=HOME=1 -eq 1 ]]` sets HOME (#802). Elsewhere the same letters are
# options (`ls -lt $HOME`), so the operands are read only once a `[[` has
# been seen. No `]]` clears that, so a later option is over-refused.
double_bracket=0
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  [[ "${kinds[idx]}" == word ]] || continue
  case "${words[idx]}" in
  '[[') double_bracket=1 ;;
  -eq | -ne | -lt | -le | -gt | -ge)
    ((double_bracket)) || continue
    names_arithmetic_env "${words[idx - 1]-}" && refuse "${SETTINGS_ENV_MSG}"
    names_arithmetic_env "${words[idx + 1]-}" && refuse "${SETTINGS_ENV_MSG}"
    ;;
  *) ;;
  esac
done

segment_words=()
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  case "${kinds[idx]}" in
  sep)
    check_settings_env_segment "${segment_words[@]}"
    segment_words=()
    ;;
  word) segment_words+=("${words[idx]}") ;;
  *) ;;
  esac
done
check_settings_env_segment "${segment_words[@]}"

# The offset and length of a substring (`${x:HOME=1}`, `${x:0:HOME=1}`) are
# arithmetic and can assign a name they mention (#802). So are the word of a
# `${n=w}` or `${n:=w}` and the list of an `n=(w)` when n is an integer or
# nameref name, which is why this runs after the pass above has collected
# those names. All three are read off the string as typed, up to the matching
# `}` or `)`, with quote marks dropped. Any other `${x:-w}`, `${x:=w}`,
# `${x:?w}` or `${x:+w}` is a default value and is not read:
# `${XDG_CONFIG_HOME:-$HOME/.config}` passes, and so does `${HOME:0:1}`, which
# only reads HOME.
#
# Sets `enclosed_text` to the command string from offset $1 up to the $2 that
# closes it, stepping over nested expansions, parentheses, quotes and, for a
# subscript's `]`, nested brackets. Without one it takes the rest of the
# string, which only over-refuses. It does the same on meeting text where a
# closer may be plain text and telling would need a real parser: `$'`, a
# `${ cmd; }` substitution, a line continuation, and, inside parentheses or
# backticks, a `case`, a `<<` or a `#` that starts a word.
read_enclosed() {
  local i char stack="$2" quoted
  for ((i = $1; i < ${#command_string}; i++)); do
    char="${command_string:i:1}"
    if [[ "${char}" == "${stack: -1}" ]]; then
      stack="${stack%?}"
      [[ -n "${stack}" ]] || break
      continue
    fi
    if [[ "${stack: -1}" != '"' && "${stack}" == *[\)\`]* ]]; then
      [[ "${command_string:i:4}" == case || "${command_string:i:2}" == '<<' ]] && i=${#command_string}
      [[ "${char}" == '#' && "${command_string:i-1:1}" == [[:space:]\;\&\|\(\)\<\>\`] ]] && i=${#command_string}
    fi
    case "${char}" in
    \\)
      [[ "${command_string:i+1:1}" == $'\n' ]] && i=${#command_string}
      ((i++))
      ;;
    '"' | '`') stack+="${char}" ;;
    \')
      [[ "${stack: -1}" == '"' ]] && continue
      quoted="${command_string:i+1}"
      quoted="${quoted%%\'*}"
      ((i += ${#quoted} + 1))
      ;;
    '$')
      case "${command_string:i+1:2}" in
      \'*) i=${#command_string} ;;
      '{'[[:space:]\|]) i=${#command_string} ;;
      '{'*) stack+='}' ;;
      '('*) stack+=')' && ((i++)) ;;
      *) ;;
      esac
      ;;
    '(') [[ "${stack: -1}" == '"' ]] || stack+=')' ;;
    '[') [[ "${stack: -1}" != ']' ]] || stack+=']' ;;
    *) ;;
    esac
  done
  enclosed_text="${command_string:$1:i-$1}"
}

# Sets `enclosed_text` to the word that starts at offset $1: up to the first
# unquoted space, newline, `;`, `&`, `|`, `<`, `>` or `)`. A `$(`, a backtick
# and a quote are stepped over with `read_enclosed`, so a command substitution
# holding spaces stays in the word. The lexer splits a word at a substitution
# (`n=$((0)),HOME=1` is three words), so this is what reads the whole value.
read_word_value() {
  local i char quoted
  for ((i = $1; i < ${#command_string}; i++)); do
    char="${command_string:i:1}"
    case "${char}" in
    [[:space:]\;\&\|\<\>\)]) break ;;
    \\) ((i++)) ;;
    \')
      quoted="${command_string:i+1}"
      quoted="${quoted%%\'*}"
      ((i += ${#quoted} + 1))
      ;;
    '"' | '`')
      read_enclosed $((i + 1)) "${char}"
      ((i += ${#enclosed_text} + 1))
      ;;
    '$')
      case "${command_string:i+1:1}" in
      '(')
        read_enclosed $((i + 2)) ')'
        ((i += ${#enclosed_text} + 2))
        ;;
      '{')
        # `${x:- 0}` holds a space that does not end the word. `${ cmd; }`
        # and `${| cmd; }` are command substitutions whose body can hold a
        # `}` that is only an argument, so the first `}` is not their end: take
        # the rest of the string, which only over-refuses.
        if [[ "${command_string:i+2:1}" == [[:space:]\|] ]]; then
          i=${#command_string}
        else
          read_enclosed $((i + 2)) '}'
          ((i += ${#enclosed_text} + 2))
        fi
        ;;
      *) ;;
      esac
      ;;
    *) ;;
    esac
  done
  enclosed_text="${command_string:$1:i-$1}"
}

# shellcheck disable=SC2016 # the literal `${` is the text matched
for ((idx = 0; idx < ${#command_string}; idx++)); do
  case "${command_string:idx:2}" in
  '${')
    tail_text="${command_string:idx+2}"
    [[ "${tail_text}" =~ ^!?([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[-@*#?\$!]) ]] || continue
    param="${BASH_REMATCH[1]}"
    after=$((idx + 2 + ${#BASH_REMATCH[0]}))
    # A subscript can hold brackets of its own (`${a[a[0]]:HOME=1}`), so its
    # end is found the same way.
    if [[ "${command_string:after:1}" == '[' ]]; then
      read_enclosed $((after + 1)) ']'
      # The subscript of an indexed array is arithmetic: `${a[HOME=1]}`. With
      # no `]` this is the rest of the string, which is all there is to read.
      names_arithmetic_env "${enclosed_text//[\'\"\\]/}" && refuse "${SETTINGS_ENV_MSG}"
      ((after += ${#enclosed_text} + 2))
    fi
    if [[ "${command_string:after}" =~ ^:[^-=?+] ]]; then
      read_enclosed $((after + 1)) '}'
    elif [[ "${command_string:after}" =~ ^:?= ]] && is_typed_name "${param}"; then
      read_enclosed $((after + ${#BASH_REMATCH[0]})) '}'
    else
      continue
    fi
    ;;
  '=(')
    [[ "${command_string:0:idx}" =~ ([A-Za-z_][A-Za-z0-9_]*)\+?$ ]] || continue
    is_typed_name "${BASH_REMATCH[1]}" || continue
    read_enclosed $((idx + 2)) ')'
    ;;
  '['*)
    # `a[HOME=1]=x`: the subscript of an assigned element is arithmetic.
    [[ "${command_string:0:idx}" =~ (^|[^A-Za-z0-9_$\{])[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    read_enclosed $((idx + 1)) ']'
    [[ "${command_string:idx+1+${#enclosed_text}:3}" =~ ^\]\+?= ]] || continue
    ;;
  ?'=')
    # `n=$((0)),HOME=1` or `n=$(echo 0),HOME=1` on a name that holds an
    # integer: the lexer splits the word at the substitution, so its value is
    # read off the string as typed, to the end of the word.
    [[ "${command_string:0:idx+2}" =~ (^|[^A-Za-z0-9_$\{])([A-Za-z_][A-Za-z0-9_]*)(\[[^]]*\])?\+?=$ ]] || continue
    is_typed_name "${BASH_REMATCH[2]}" || continue
    read_word_value $((idx + 2))
    ;;
  *) continue ;;
  esac
  names_arithmetic_env "${enclosed_text//[\'\"\\]/}" && refuse "${SETTINGS_ENV_MSG}"
done

# A redirection written after a compound command. Bash applies a redirection
# written after the `}` of a brace group, the `)` of a subshell, or the `fi`,
# `done` or `esac` that ends an if, a loop or a case to every command inside
# it, so `{ git diff HEAD; } >.env` truncates the file before git starts and
# `( git log --stdin ) <.env` prints its first line, exactly as the refused
# `git diff HEAD >.env` and `git log --stdin <.env` do. Every scan above ends
# at the `;` inside the group, so the redirection stood in a command of its
# own with no git in it. Claude Code asks before it runs a compound command
# in the default mode, but bypass and auto modes ask nothing, and the shared
# refusal corpus refuses these shapes.
#
# So the groups open at each entry are kept on a stack, each marked once git
# or an allow-listed prefix runs inside it (`gated_words`, `reader_words`, from
# the scan above), and at the word that closes one the redirections up to
# the next separator are read with the rule the commands inside would apply:
# a write for git and every gated prefix (`redirection_writes_a_path`), and
# for git, shellcheck and bash -n the read `GIT_STDIN_MSG`,
# `SHELLCHECK_STDIN_MSG` and `BASH_READ_MSG` describe (`reading_target_refused`). A
# `$(...)`, `<(...)` or `>(...)` and an array's `NAME=(...)` are kept on the
# stack so their `)` closes no group, and a substitution inside a group marks
# the group too, since the group's streams are its streams. A reserved word
# counts only where a command name stands and typed without quotes, as bash
# reads it; a case pattern's `)`, and its optional leading `(`, open and close
# nothing. A NAME after `coproc` is stepped over (`coproc NAME { ...; } >.env`).
# A here-document body is text, so a `}` or `fi` line in one closes nothing.
#
# A call of a shell function is the same group: bash applies a redirection on
# the call to every command the body runs, so `f() { git diff HEAD; }; f
# >.env` writes the diff into .env. The group that is a function's body
# (after `NAME()` or `function NAME`) keeps that name, and a later call of the
# name where a command name stands is read as that group closing again. A
# body may call a function defined after it (`f() { g; }; g() { git diff
# HEAD; }; f >.env`), since bash looks the name up when the call runs.
# `2>&1`, `</dev/null` and a redirection after a group with no checked
# command in it are not refused.
#
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
GROUPED_REDIRECT_MSG='blocked: an output redirection (>, >>, >|, &>, &>>, N>, >&FILE, <>) is written after the `}`, `)`, `fi`, `done` or `esac` that ends a group holding git or an allow-listed command, or on a call of a shell function whose body holds one, and bash applies a redirection written there to every command inside, so the shell opens the file for writing before that command runs: `{ git diff HEAD; } >cosign.pub` and `f() { git diff HEAD; }; f >cosign.pub` truncate the trust anchor exactly as the refused `git diff HEAD >cosign.pub` does. Bypass and auto modes prompt for nothing, so the group is held to the rule its command is. These commands print to stdout; read that, or pipe it. Descriptor forms (2>&1, >&2, >&-) and a redirection after a group with no checked command in it are not affected.'

# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
GROUPED_STDIN_MSG='blocked: an input redirection (<FILE) is written after the `}`, `)`, `fi`, `done` or `esac` that ends a group holding a git command, a shellcheck command or a bash -n command, or on a call of a shell function whose body holds one, and bash hands that file to every command inside on standard input, so each reads it exactly as it would with the redirection written on the command itself: `( git log --stdin ) <.env` and `f() { git log --stdin; }; f <.env` print the first line of the file as a bad revision, and `{ shellcheck -; } <.env` prints its source lines, past the Read(...) deny rules in .claude/settings.json. The target is held to the test a < on git itself is: inside the working tree, not a secret-shaped name, and spelled out. </dev/null, a here-document or here-string (<<, <<<) and a descriptor form (<&0) are not affected.'

# Whether the entry after the `coproc` at $1 is the NAME bash gives the
# coprocess rather than its command: a word that is not a reserved word typed
# without quotes, followed by what opens a compound command (`{`, a
# subshell's `(`, `[[`, or `if`, `for`, `while`, `until`, `select`, `case`).
# Any word counts, not only an identifier as typed: bash expands the NAME
# before it checks it, so `coproc 'N' { git diff HEAD; } >.env` runs the
# group as coprocess N, and a NAME that is no identifier once expanded makes
# bash run nothing, so reading it as a name can only over-refuse.
coproc_name_is_next() {
  local at=$(($1 + 1))
  ((at + 1 < ${#words[@]})) || return 1
  [[ "${kinds[at]}" == word ]] || return 1
  case "${raw_words[at]}" in
  if | then | else | elif | fi | do | done | while | until | for | select | case | 'esac' | in | function | time | coproc) return 1 ;;
  *) ;;
  esac
  if [[ "${kinds[at + 1]}" == sep ]]; then
    [[ "${words[at + 1]}" == '(' ]]
    return
  fi
  case "${raw_words[at + 1]}" in
  '{' | '[[' | if | for | while | until | select | case) return 0 ;;
  *) return 1 ;;
  esac
}

group_kinds=()  # per open group: `{`, `for{` (a for ((...)) body's brace), `(`, if, for, while, until, select, case, or `$` for a substitution
group_starts=() # the entry that opened it
group_writes=() # 1 once git or a gated prefix runs inside it
group_reads=()  # 1 once git, shellcheck or bash -n runs inside it
case_states=()  # for a case: head before its `in`, pattern where a pattern stands, body in a clause
closed_kind=''  # the group pop_group ended, or `call`, and what ran inside it
closed_writes=0
closed_reads=0
fn_def_name=''   # a function's name, until the group that is its body opens
fn_body_names=() # per entry that opened a group: the function it is the body of, or ''
fn_body_calls=() # per entry that opened a group: the command names called inside it
fn_writes=' '    # the functions whose body ran git or a gated prefix, space-separated
fn_reads=' '     # those of them whose body ran git, shellcheck or bash -n

push_group() {
  group_kinds+=("$1")
  group_starts+=("$2")
  group_writes+=(0)
  group_reads+=(0)
  case_states+=(head)
  local at="$2"
  fn_body_names[at]="${fn_def_name}"
  fn_def_name=''
}

# Refuses when the group at $1 runs git or a gated prefix again after a
# directory change written later: a loop's next pass follows a change inside
# the loop (`for i in 1 2; do git diff -- a .env; cd /tmp; done`), and a
# function's body follows any change after its start, since a later call runs
# it (`f() { git diff -- a .env; }; cd /tmp; f`). A gated command after the
# change was refused where it stands, so the first change is enough. Whether
# the function is called again is not weighed.
check_rerun_group() {
  local k shell=0 text=0 runs=${group_writes[$1]}
  ((rerun_left_at > group_starts[$1])) || return
  # Git in the text of a shell the group starts (`bash -c 'git diff'`), or that
  # `source` or `.` is fed (`source /dev/stdin <<< 'git diff'`), is one quoted
  # word, which marks no group. The text can be written before the name that
  # reads it (`echo 'git diff' | source /dev/stdin`), so each is looked for on
  # its own.
  for ((k = group_starts[$1]; k < idx && !runs; k++)); do
    [[ "${words[k]##*/}" == @(bash|sh|dash|ksh|zsh) || "${words[k]}" == @(source|.) ]] && shell=1
    mentions_gated_command "${words[k]}" && text=1
    ((shell && text)) && runs=1
  done
  ((runs)) || return
  if [[ "${group_kinds[$1]}" == @(for|select|while|until) ]] && ((rerun_left_at <= idx)); then
    refuse "${DIRCHANGE_MSG}"
  fi
  [[ -z "${fn_body_names[group_starts[$1]]}" ]] || refuse "${DIRCHANGE_MSG}"
}

# Ends the innermost open group whose kind is one of the space-separated
# kinds in $1, and every group opened inside it, and keeps what it was in
# `closed_kind`, `closed_writes` and `closed_reads`. A closer with no such
# group open ends nothing: bash runs nothing for that syntax error.
pop_group() {
  local p
  closed_kind='' # stays empty when no group of those kinds is open
  for ((p = ${#group_kinds[@]} - 1; p >= 0; p--)); do
    [[ " $1 " == *" ${group_kinds[p]} "* ]] || continue
    closed_kind="${group_kinds[p]}"
    closed_writes="${group_writes[p]}"
    closed_reads="${group_reads[p]}"
    # A function's body: a later call of the name runs what ran here.
    if [[ -n "${fn_body_names[group_starts[p]]}" ]] && ((closed_writes)); then
      fn_writes+="${fn_body_names[group_starts[p]]} "
      ((closed_reads)) && fn_reads+="${fn_body_names[group_starts[p]]} "
    fi
    while ((${#group_kinds[@]} > p)); do
      check_rerun_group $((${#group_kinds[@]} - 1))
      unset 'group_kinds[-1]' 'group_starts[-1]' 'group_writes[-1]' 'group_reads[-1]' 'case_states[-1]'
    done
    return
  done
}

# Sets call_writes and call_reads for a call of the name $1: 1 when the body
# of a function by that name, or of any function it calls, ran git or a gated
# prefix, and ran a command that reads standard input back. Each name is
# followed once.
call_runs() {
  local -a pending=("$1") more
  local seen=' ' name start
  call_writes=0
  call_reads=0
  while ((${#pending[@]})); do
    name="${pending[-1]}"
    unset 'pending[-1]'
    [[ -n "${name}" && "${seen}" != *" ${name} "* ]] || continue
    seen+="${name} "
    [[ "${fn_writes}" == *" ${name} "* ]] && call_writes=1
    [[ "${fn_reads}" == *" ${name} "* ]] && call_reads=1
    for start in "${!fn_body_names[@]}"; do
      [[ "${fn_body_names[start]}" == "${name}" ]] || continue
      read -ra more <<<"${fn_body_calls[start]:-}"
      ((${#more[@]})) && pending+=("${more[@]}")
    done
  done
}

# Refuses when a redirection among the entries from $1 to the next separator,
# stepping by $2 (1 forwards, -1 backwards), is one the commands inside the
# group just closed would be refused: a write when `closed_writes`, a read
# when `closed_reads`.
check_group_redirections() {
  local k # the entry being read
  for ((k = $1; k >= 0 && k < ${#words[@]}; k += $2)); do
    [[ "${kinds[k]}" == sep ]] && break
    [[ "${kinds[k]}" == target ]] || continue
    if ((closed_writes)) && redirection_writes_a_path "${redirects[k]}" "${words[k]}"; then
      refuse "${GROUPED_REDIRECT_MSG}"
    fi
    if ((closed_reads)) && [[ "${redirects[k]}" == '<' ]] &&
      reading_target_refused "${raw_words[k]}" "${words[k]}"; then
      refuse "${GROUPED_STDIN_MSG}"
    fi
  done
}

group_command=1     # the next word stands where a command name does
group_function=0    # `function` was just read: the next word is the definition's name
group_time=0        # the word just read is `time`, or its `-p`
for_brace_pending=0 # a `for ((...))` header just ended: a `{` here is its body
for ((idx = 0; idx < ${#words[@]}; idx++)); do
  after_group_time=${group_time}
  group_time=0
  was_for_brace_pending=${for_brace_pending}
  [[ "${kinds[idx]}" == word ]] && for_brace_pending=0
  if ((${gated_words[idx]:-0})); then
    for ((g = 0; g < ${#group_kinds[@]}; g++)); do
      group_writes[g]=1
      ((${reader_words[idx]:-0})) && group_reads[g]=1
    done
  fi
  ((${body_flags[idx]:-0})) && continue
  closed_kind=''
  top=$((${#group_kinds[@]} - 1))
  top_kind=''
  top_state=''
  if ((top >= 0)); then
    top_kind="${group_kinds[top]}"
    top_state="${case_states[top]}"
  fi
  raw="${raw_words[idx]}"
  if [[ "${kinds[idx]}" == target ]]; then
    # A redirection before a group's first word leaves it where a command
    # name stands (`time -p >out { ...; }`).
    group_time=${after_group_time}
  elif [[ "${kinds[idx]}" == sep ]]; then
    # shellcheck disable=SC2016 # the literal `$(` and `$)` are separator names
    case "${words[idx]}" in
    '(')
      if [[ "${top_kind}" == case && "${top_state}" == pattern ]]; then
        : # a case pattern's optional opening paren
      elif ((idx > 0)) && [[ "${kinds[idx - 1]}" == word ]] &&
        [[ "${raw_words[idx - 1]}" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=$ ]]; then
        push_group '$' "${idx}" # an array's values
      elif ((idx > 0)) && [[ "${raw_words[idx - 1]}" == '<(' || "${raw_words[idx - 1]}" == '>(' ]]; then
        push_group '$' "${idx}" # a process substitution
      else
        push_group '(' "${idx}"
      fi
      group_command=1
      ;;
    '$(')
      push_group '$' "${idx}"
      group_command=1
      ;;
    '$)')
      if [[ "${top_kind}" == '(' ]]; then
        # The split counts only `$(`, so the `)` of a subshell written
        # directly inside one (`$( ( git diff HEAD ) >.env )`) arrives as
        # `$)`. It ends that subshell, and a redirection after it is the
        # subshell's.
        pop_group '('
      else
        pop_group '$'
        closed_kind=''
      fi
      group_command=0
      ;;
    ')')
      if [[ "${top_kind}" == '(' || "${top_kind}" == '$' ]]; then
        top_start="${group_starts[top]}"
        pop_group "${top_kind}"
        group_command=0
        if [[ "${closed_kind}" == '$' ]]; then
          closed_kind=''
        elif [[ "${closed_kind}" == '(' && "${#group_kinds[@]}" -gt 0 && "${group_kinds[-1]}" == for ]] &&
          ((top_start == group_starts[-1] + 1)); then
          # The `))` that ends a `for ((...))` header: the body, a `do` or a
          # `{` (optionally after a `;`), follows where a command name stands.
          closed_kind=''
          group_command=1
          for_brace_pending=1
        elif ((top_start == idx - 1)); then
          # `name()`: the function's compound body follows. The `()` held
          # nothing, so there is nothing to check after it.
          group_command=1
          fn_def_name="${words[idx - 2]:-}"
        fi
      elif [[ "${top_kind}" == case ]]; then
        case_states[top]=body # the `)` that ends a clause's pattern
        group_command=1
      else
        group_command=0
      fi
      ;;
    *)
      # `;;`, `;&` and `;;&` end a case clause, and the next word is a
      # pattern. The split keeps each character as a separator of its own.
      if [[ "${top_kind}" == case && "${top_state}" == body && "${words[idx]}" == ';' ]] &&
        ((idx + 1 < ${#words[@]})) && [[ "${kinds[idx + 1]}" == sep ]] &&
        [[ "${words[idx + 1]}" == ';' || "${words[idx + 1]}" == '&' ]]; then
        case_states[top]=pattern
      fi
      group_command=1
      ;;
    esac
  elif [[ "${top_kind}" == case && "${top_state}" != body ]]; then
    if [[ "${raw}" == in && "${top_state}" == head ]]; then
      case_states[top]=pattern
    elif [[ "${raw}" == "esac" && "${top_state}" == pattern ]]; then
      # `esac` ends the case only as the first word of a pattern position.
      # After a `|` or a pattern's opening `(` it is a literal pattern.
      if ! ((idx > 0)) || [[ "${kinds[idx - 1]}" != sep ]] ||
        { [[ "${words[idx - 1]}" != '|' ]] && [[ "${words[idx - 1]}" != '(' ]]; }; then
        pop_group case
      fi
    fi
    group_command=0
  elif ((group_function)); then
    group_function=0
    group_command=1
    fn_def_name="${words[idx]}"
  elif ((group_command)); then
    case "${raw}" in
    '{')
      if ((was_for_brace_pending)); then
        push_group 'for{' "${idx}" # `for ((...)) { ...; }`: this brace ends the for too
      else
        push_group '{' "${idx}"
      fi
      ;;
    '}')
      pop_group '{ for{'
      if [[ "${closed_kind}" == 'for{' ]]; then
        # The body's brace closes the `for` opened before it; the for group
        # has seen the same commands, and its redirections are the body's.
        pop_group for
      fi
      group_command=0
      ;;
    if | while | until) push_group "${raw}" "${idx}" ;;
    for | select | case)
      push_group "${raw}" "${idx}"
      group_command=0
      ;;
    'fi')
      pop_group if
      group_command=0
      ;;
    'done')
      pop_group 'for select while until'
      group_command=0
      ;;
    'esac')
      pop_group case
      group_command=0
      ;;
    function) group_function=1 ;;
    '!' | then | else | elif | do) ;;
    time) group_time=1 ;;
    coproc)
      # `coproc NAME { ...; }`: the NAME is the coprocess's; the group is next.
      coproc_name_is_next "${idx}" && idx=$((idx + 1))
      ;;
    -p | --)
      # `time -p { ...; }`: time's option is not the command, so the group
      # after it still stands where a command name does.
      if ((after_group_time)); then
        [[ "${raw}" == -p ]] && group_time=1
      else
        group_command=0
      fi
      ;;
    *)
      [[ "${words[idx]}" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]] || group_command=0
      # Every open group keeps the names called in it, for call_runs.
      for ((g = 0; g < ${#group_kinds[@]}; g++)); do
        fn_body_calls[group_starts[g]]+=" ${words[idx]} "
      done
      # A call of a function whose body ran git or a gated prefix: the
      # groups it stands in are marked as the body's commands mark them, and
      # a redirection written before its name is the call's too (`>.env f`).
      call_runs "${words[idx]}"
      if ((call_writes)); then
        closed_kind=call
        closed_writes=1
        closed_reads=${call_reads}
        for ((g = 0; g < ${#group_kinds[@]}; g++)); do
          group_writes[g]=1
          ((closed_reads)) && group_reads[g]=1
        done
        check_group_redirections $((idx - 1)) -1
      fi
      ;;
    esac
  fi
  if [[ -n "${closed_kind}" ]] && ((closed_writes || closed_reads)); then
    check_group_redirections $((idx + 1)) 1
  fi
done
# A group still open here: `for i in 1 2; { ...; }` ends with its brace, and
# the pass above closes only that.
for ((g = 0; g < ${#group_kinds[@]}; g++)); do
  check_rerun_group "${g}"
done

# An `exec` that opens a file for the shell itself. `exec <.env` makes the
# file the shell's standard input and `exec 3<.env` its descriptor 3, so
# every later command of the string inherits it: `exec <.env; git log
# --stdin` and `exec 3<.env; git log --stdin <&3` print the first line of the
# file exactly as `git log --stdin <.env` does, with the redirection in a
# command of its own with no git in it. So when the string names git, bash
# or shellcheck anywhere, quotes removed -- inside a brace group, or in
# a command string a child shell inherits the descriptor in (`bash -c 'git
# log --stdin'`) -- a `<` or `<>` on a command with an `exec` word in it is
# held to the target test `GIT_STDIN_MSG` describes, so `exec <.env; shellcheck
# -` is refused as `shellcheck - <.env` is. Where the exec stands
# relative to the command is not weighed, and neither is whether it names a
# command (one that fails to run keeps the shell, and its redirections, under
# `shopt -s execfail`); both can only over-refuse. An exec in the text an `eval` runs or the action a
# `trap` runs, both in this shell (`trap 'exec <.env' DEBUG`), is read the
# same way.
#
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
EXEC_STDIN_MSG='blocked: an exec in this string opens a file for reading (<FILE, N<FILE, <>FILE), and an exec that keeps the shell (it runs no command, or its command fails under shopt -s execfail) opens it for the shell itself, so every later command of the string inherits it: `exec <.env; git log --stdin` and `exec 3<.env; git log --stdin <&3` print the first line of the file as a bad revision exactly as `git log --stdin <.env` does, past the Read(...) deny rules in .claude/settings.json. An exec in the text of an eval or the action of a trap runs in this shell too, and a child shell (`bash -c`) inherits the descriptor. This string also runs git, shellcheck or bash, so the target is held to the test a < on that command itself is: inside the working tree, not a secret-shaped name, and spelled out. Name revisions as arguments instead. exec </dev/null opens nothing to print and is not affected.'

# Whether a command text, quotes already removed, holds an `exec` with an
# input redirection from a path the target test refuses. `<<`, `<<<` and
# `<&N` open no path; a `(` or `)` ends the command as a `;` does.
exec_word_re='(^|[[:space:]{!&|])exec([[:space:]<>&]|$)'
exec_input_re='(^|[^<])[<][>]?[[:space:]]*([^[:space:]<>&]+)(.*)$'
text_execs_an_input() {
  local text="$1" piece target
  text="${text//[$';&|()']/$'\n'}"
  while IFS= read -r piece; do
    [[ "${piece}" =~ ${exec_word_re} ]] || continue
    while [[ "${piece}" =~ ${exec_input_re} ]]; do
      target="${BASH_REMATCH[2]}"
      piece="${BASH_REMATCH[3]}"
      reading_target_refused "${target}" "${target}" && return 0
    done
  done <<<"${text}"
  return 1
}

# The callback of `mapfile` or `readarray`. `-C TEXT` (or `-CTEXT`, or inside
# a cluster of options: `-tC TEXT`) is run as shell text, in this shell, once
# per `-c` lines it reads, as `eval` runs its operands, so `mapfile -C 'exec
# >.env;:' -c 1 a <<<x; git diff HEAD` wrote the diff into .env and `mapfile
# -C 'eval $x' -c 1 a <<<x; git log -1` ran built text, with nothing else to
# see either (review on arch-bootc#841). The words after the command are
# fed here one at a time: `map_callback` is set to the callback text when the
# word holds one, `map_next` is the option letter whose value is the word
# after, and `map_done` is set once the options end (`--`, or the first word
# that is no option, the array name). The callback is also read in its place
# as eval's text is, by the re-reading at the end, so an eval, a trap or a
# mapfile nested in it is read down to the commands at the bottom. Each of `-d -n -O -s -u -C -c` takes a
# value, the rest of its own word or the next word, so a `C` that is inside
# another option's value (`-d C`, `-dC`) is not a callback.
map_next='' map_done=0 map_callback=''
mapfile_callback_step() {
  local word i ch rest
  map_callback=''
  unquote_word "$1"
  word="${unquoted}"
  if [[ -n "${map_next}" ]]; then
    [[ "${map_next}" == C ]] && map_callback="${word}"
    map_next=''
    return 0
  fi
  ((map_done)) && return 0
  if [[ "${word}" == -- || "${word}" != -?* ]]; then
    map_done=1
    return 0
  fi
  for ((i = 1; i < ${#word}; i++)); do
    ch="${word:i:1}"
    [[ "${ch}" == [dnOsuCc] ]] || continue
    rest="${word:i+1}"
    if [[ -z "${rest}" ]]; then
      map_next="${ch}"
    elif [[ "${ch}" == C ]]; then
      map_callback="${rest}"
    fi
    return 0
  done
}

# `git`, `shellcheck` or `bash` as a word of the string, quotes removed,
# wherever it stands: the commands that print what they read from standard
# input back.
exec_git_re='(^|[^A-Za-z0-9_.-])(git|shellcheck|bash)([^A-Za-z0-9_.-]|$)'
exec_unquoted="${command_string//[\'\"\\]/}"
if [[ "${exec_unquoted}" =~ ${exec_git_re} ]]; then
  seg_exec=0  # a word of this command is exec
  seg_opens=0 # a `<` or `<>` of this command reads a path the target test refuses
  seg_runs=0  # this command is an eval or a trap, whose words are shell text
  seg_map=0   # this command is a mapfile or readarray, whose -C value is shell text
  for ((idx = 0; idx <= ${#words[@]}; idx++)); do
    if ((idx == ${#words[@]})) || [[ "${kinds[idx]}" == sep ]]; then
      ((seg_exec && seg_opens)) && refuse "${EXEC_STDIN_MSG}"
      seg_exec=0
      seg_opens=0
      seg_runs=0
      seg_map=0
      continue
    fi
    if [[ "${kinds[idx]}" == target ]]; then
      if [[ "${redirects[idx]}" == '<' || "${redirects[idx]}" == '<>' ]] &&
        reading_target_refused "${raw_words[idx]}" "${words[idx]}"; then
        seg_opens=1
      fi
      continue
    fi
    [[ "${words[idx]##*/}" == exec ]] && seg_exec=1
    ((seg_runs)) && text_execs_an_input "${words[idx]}" && refuse "${EXEC_STDIN_MSG}"
    if ((seg_map)); then
      mapfile_callback_step "${raw_words[idx]}"
      [[ -n "${map_callback}" ]] && text_execs_an_input "${map_callback}" && refuse "${EXEC_STDIN_MSG}"
    elif ((${command_names[idx]:-0})) && [[ "${words[idx]}" == eval || "${words[idx]}" == trap ]]; then
      seg_runs=1
    elif ((${command_names[idx]:-0})) && [[ "${words[idx]}" == mapfile || "${words[idx]}" == readarray ]]; then
      seg_map=1
      map_next='' map_done=0
    fi
  done
fi

# An `exec` that opens a file for writing for the shell itself. `exec >.env`
# makes the file the shell's standard output and `exec 3>.env` its
# descriptor 3, so every later command of the string writes there: `exec
# >.env; git diff HEAD` and `exec 3>.env; git diff HEAD >&3` write the diff
# into .env exactly as `git diff HEAD >.env` does, and `exec >cosign.pub`
# truncates the trust anchor first, with the redirection in a command of its
# own with no git in it (review on arch-bootc#836, #837). So when the string
# names git or an allow-listed command anywhere, an exec that stands where a
# command name does (`exec`, `command exec`, `x=1 exec`, `{ exec`) is
# refused when a redirection of its command opens a path for writing (`>`,
# `>>`, `>|`, `&>`, `N>`, `{fd}>`, `>&FILE`, `<>`, a process substitution).
# `/dev/null` and the descriptor forms (`2>&1`, `>&2`, `>&-`) open nothing
# and are not affected. As with the read pass above, where the exec stands
# relative to git and whether it names a command are not weighed, and a
# write to an ordinary file (`exec >log; git log -1`) is refused as `git log
# -1 >log` is; both can only over-refuse. An exec in the text an `eval` runs
# or the action a `trap` runs, both in this shell (`trap 'exec >.env' DEBUG`),
# is read the same way, there by any word spelled exec.
#
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
EXEC_WRITE_MSG='blocked: an exec in this string opens a file for writing (>FILE, >>FILE, >|FILE, &>FILE, N>FILE, {fd}>FILE, >&FILE, <>FILE), and an exec that keeps the shell opens it for the shell itself, so every later command of the string writes into it: `exec >.env; git diff HEAD` and `exec 3>.env; git diff HEAD >&3` write the diff into .env exactly as `git diff HEAD >.env` does, and `exec >cosign.pub` truncates the trust anchor, past the Edit and Write deny rules in .claude/settings.json. An exec in the text of an eval or the action of a trap runs in this shell too. This string also runs git or an allow-listed command, so the write is refused whatever the target, as a > on that command itself is. Redirect the command that needs it instead, with git and the allow-listed commands left out. exec >/dev/null and the descriptor forms (2>&1, >&2, >&-) open no file and are not affected.'

# Whether a redirection an exec makes opens a path for writing: what
# `redirection_writes_a_path` says, except that /dev/null takes nothing in.
exec_target_writes() {
  [[ "$2" == /dev/null ]] && return 1
  redirection_writes_a_path "$1" "$2"
}

# Whether a command text, quotes already removed, holds an `exec` with an
# output redirection `exec_target_writes` refuses. `&&`, `;`, `|`, `(` and
# `)` end a command; a lone `&` is kept, since it is part of `>&` and `&>`.
exec_output_re='(^|[^<>&])(&>>|&>|>>|>[|&]|<>|>)[[:space:]]*([^[:space:]<>&]*)(.*)$'
text_execs_an_output() {
  local text="$1" piece op target
  text="${text//&&/$'\n'}"
  text="${text//[$';|()']/$'\n'}"
  while IFS= read -r piece; do
    [[ "${piece}" =~ ${exec_word_re} ]] || continue
    while [[ "${piece}" =~ ${exec_output_re} ]]; do
      op="${BASH_REMATCH[2]}"
      target="${BASH_REMATCH[3]}"
      piece="${BASH_REMATCH[4]}"
      exec_target_writes "${op}" "${target}" && return 0
    done
  done <<<"${text}"
  return 1
}

# What may stand before a command's own word: a reserved word (`then`, `do`,
# `else`, `while`, `time`, ...), `{` or `!`, `command`, `builtin` or `exec`
# with its options, `NAME=value` assignments, the head of a function
# definition or a named coprocess (`function f {`, `coproc N {`, whose body
# then starts at the `{`), and a redirection (`2>/dev/null`, `</dev/null`,
# `2>&1`, `{fd}>f`, `> f`), which the shell takes out of the command before
# it runs the word after it. `trap 'if :; then eval $x; fi' DEBUG` and `trap
# 'command $x' DEBUG` ran the built text with one of these in front of it
# (review on arch-bootc#841), and so did `trap '2>/dev/null $x' DEBUG`,
# `trap 'function f { $x; }; f' DEBUG` and `eval 'coproc N { $x; }'`. A `&`
# that belongs to a redirection (`>&`, `<&`, `&>`), and the `|` of the
# noclobber `>|`, are kept by `text_runs_built_text` as the \001 byte, so
# neither is read as a separator. The target may stand after a space
# (`>& f $x`, `2>& 1 $x`, `>| f $x`: the shell takes `f` or `1` as the target
# and runs `$x`), so the \001 byte is followed by optional white space before
# the target word.
text_redirect_re='(\{[A-Za-z_][A-Za-z0-9_]*\}|[0-9]*|'$'\001'')(<<<|<>|[<>])('$'\001''[[:space:]]+)?[[:space:]]*[^[:space:]]+'
text_prefix_re='((((function|coproc)[[:space:]]+[^[:space:]]+|if|then|else|elif|do|while|until|time|coproc|builtin|command|exec|[{!]|-[A-Za-z]+|--|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|'"${text_redirect_re}"')[[:space:]]+)*)'
eval_word_re='^[[:space:]{!]*'"${text_prefix_re}"'eval([[:space:]]|$)'
built_word_re='^[[:space:]{!]*'"${text_prefix_re}"'\$'

# Whether shell text, as `eval` or a trap runs it, builds what it runs when it
# runs. The text is read the way `text_execs_an_output` reads it, and is built
# when: it holds a backtick; a command in it starts with a `$` (`$x`, `"$x"`,
# `${x}`, `$(...)`), since the variable may hold `eval git diff HEAD >.env`;
# or a command in it is an `eval` whose operands hold a `$` outside single
# quotes, or whose own text is built in turn, read by the same rules once its
# quotes are removed (`eval '$x'` runs `$x`). The top-level eval operands are
# read for the `$` above this; the text of an eval inside an eval or a trap is
# read only here, and `trap 'eval $x' DEBUG; git log -1` wrote the diff into
# .env with nothing else to see it (review on arch-bootc#841).
text_runs_built_text() {
  local text="$1" piece bare rest inner
  [[ "${text}" == *'`'* ]] && return 0
  # A backslash-escaped `\`, `>`, `<`, `&` or `|` is a literal character, not
  # an operator: `echo \>|$x` is an `echo` and then `$x` as a command of its
  # own, and the rewrites below must not take the escaped `>` and the real `|`
  # for one `>|` (review on arch-bootc#841). Each is held as a control byte
  # (`\\` first, so `\\>|` keeps its real `>|`) until the text is split, then
  # put back in the piece.
  text="${text//\\\\/$'\002'}"
  text="${text//\\>/$'\003'}"
  text="${text//\\</$'\004'}"
  text="${text//\\&/$'\005'}"
  text="${text//\\|/$'\006'}"
  text="${text//>&/>$'\001'}"
  text="${text//<&/<$'\001'}"
  text="${text//&>/$'\001'>}"
  text="${text//>|/>$'\001'}"
  text="${text//[$';|&()']/$'\n'}"
  while IFS= read -r piece; do
    piece="${piece//$'\002'/\\\\}"
    piece="${piece//$'\003'/\\>}"
    piece="${piece//$'\004'/\\<}"
    piece="${piece//$'\005'/'\&'}" # quoted, so patsub_replacement keeps the & literal
    piece="${piece//$'\006'/\\|}"
    bare="${piece//[\"\']/}"
    [[ "${bare}" =~ ${built_word_re} ]] && return 0
    [[ "${bare}" =~ ${eval_word_re} ]] || continue
    rest="${piece#*eval}"
    has_dollar_outside_single_quotes "${rest}" && return 0
    unquote_word "${rest}"
    inner="${unquoted}"
    text_runs_built_text "${inner}" && return 0
  done <<<"${text}"
  return 1
}

if mentions_gated_command "${command_string}"; then
  exec_named=0  # a word of this command is an exec in a command name's place
  exec_writes=0 # a redirection of this command opens a path for writing
  exec_text=0 text_words='' # this command is an eval or a trap, whose words are shell text; the words so far, joined
  exec_map=0 # this command is a mapfile or readarray, whose -C value is shell text
  exec_map_value=0 # the word just read is a callback, or the -C whose value comes next
  for ((idx = 0; idx <= ${#words[@]}; idx++)); do
    if ((idx == ${#words[@]})) || [[ "${kinds[idx]}" == sep ]]; then
      ((exec_named && exec_writes)) && refuse "${EXEC_WRITE_MSG}"
      # A substitution that follows the callback, or the -C that wants one, is
      # part of the text mapfile runs, as it is for an eval (see below).
      # shellcheck disable=SC2016 # the literal `$(` is the separator's name
      if ((exec_map && exec_map_value)); then
        case "${words[idx]:-}" in
        '$(' | '`') refuse "${EVAL_SUBST_MSG}" ;;
        *) ;;
        esac
      fi
      [[ -n "${text_words}" ]] && text_runs_built_text "${text_words}" && refuse "${EVAL_SUBST_MSG}"
      exec_named=0
      exec_writes=0
      exec_text=0 text_words='' exec_map=0 exec_map_value=0
    elif [[ "${kinds[idx]}" == target ]]; then
      exec_target_writes "${redirects[idx]}" "${words[idx]}" && exec_writes=1
    else
      ((${exec_names[idx]:-0})) && exec_named=1
      if ((exec_text)); then
        text_execs_an_output "${words[idx]}" && refuse "${EXEC_WRITE_MSG}"
        # eval joins its operands into the text it runs, and a trap's action is
        # the first of its own, so the words are read joined, a leading `--`
        # the command's own and left out. What follows a trap's action is a
        # signal name, which reads as a word of no command.
        if [[ -n "${text_words}" || "${words[idx]}" != -- ]]; then
          unquote_word "${raw_words[idx]}"
          text_words+="${unquoted} "
        fi
      elif ((exec_map)); then
        # A callback is read as eval's text is: an exec in it that opens a file
        # for writing, and text it builds when it runs. The shell appends the
        # index and the line to its words, which read as arguments.
        mapfile_callback_step "${raw_words[idx]}"
        exec_map_value=0
        [[ -n "${map_callback}" || "${map_next}" == C ]] && exec_map_value=1
        if [[ -n "${map_callback}" ]]; then
          text_execs_an_output "${map_callback}" && refuse "${EXEC_WRITE_MSG}"
          text_runs_built_text "${map_callback}" && refuse "${EVAL_SUBST_MSG}"
        fi
      elif ((${command_names[idx]:-0})) && [[ "${words[idx]}" == eval || "${words[idx]}" == trap ]]; then
        exec_text=1
      elif ((${command_names[idx]:-0})) && [[ "${words[idx]}" == mapfile || "${words[idx]}" == readarray ]]; then
        exec_map=1
        map_next='' map_done=0
      fi
    fi
  done
fi

# The export family where the word scan above does not look for it. `set -a`
# is not the only way to turn allexport on: `shopt -so allexport` sets the same
# option, and `bash -a -c TEXT`, `-ac`, `-o allexport` or `bash -a <<EOF` starts
# a child shell with it on, so a plain `GIT_EXTERNAL_DIFF=/tmp/evil` after it
# reaches git. An eval or a trap runs its text in this shell, so `eval 'export
# GIT_EXTERNAL_DIFF=/tmp/evil'; git diff` exports it too (#848).
#
# The text is matched where a command name may stand, so `eval 'echo export
# it'` is not affected; neither are `export -p` and `export -n`, as above.
# Blanks only, and no class crosses a newline: a newline ends a command in that
# text, so an option on a later line belongs to another command.
text_word_re='([^;&|'$'\n'']*[[:blank:]])?' # earlier words of the same command
text_exports_re='(^|[;&|(){}"'"'"$'\n''])[[:space:]]*'"${text_prefix_re}"'(export[[:blank:]]+((-f|--)[[:blank:]]+)*[^-[:space:]]|set[[:blank:]]+'"${text_word_re}"'(-[A-Za-z]*a|allexport)|(declare|typeset|local|readonly)[[:blank:]]+'"${text_word_re}"'-[A-Za-z]*x|shopt[[:blank:]]+'"${text_word_re}"'-[a-z]*s[^;&|'$'\n'']*[[:blank:]]allexport)'
# A shell and the options before its `-c` text, each a word of its own; -o, -O
# and --rcfile take the word after them.
shell_options_re='(^|[[:space:]/])(bash|sh|dash|ksh|zsh)(([[:space:]]+(-[A-Za-z]*[oO][[:space:]]+[^[:space:]]+|--(rcfile|init-file)[[:space:]]+[^[:space:]]+|[-+][^[:space:]]*))+)'
shell_allexport_re='[[:space:]]-([A-Za-z]*a|[A-Za-z]*o[[:space:]]+allexport)'

# A trap's action runs later, with whatever has been exported by then, so an
# export on either side of the trap reaches it: `trap 'git diff HEAD' EXIT;
# export GIT_EXTERNAL_DIFF=./x` ran ./x as the shell closed.
# An action that sets a variable may call a function with it (see below).
trap_assigns_re='(^|[^A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*\+?='
# One that changes directory may call a function defined above it
# (`trap 'cd /tmp; f' EXIT`), so it is kept too.
trap_moves_re='(^|[^A-Za-z0-9_])(cd|pushd|popd)([^A-Za-z0-9_]|$)'
trap_actions='' # each trap's action that is read again, a line each
trap_texts=''   # every trap's action, a line each
if mentions_gated_command "${command_string}"; then
  trap_action='' # what the trap of this command runs, its first operand
  export_name='' # eval, trap or shopt, when this command is one
  export_text='' # the words of this command
  shell_named=0  # a shell stands where this command names what it runs
  shell_runner=0 # a program that runs a later word stands in this command
  shell_runner_re='^(flock|setsid|ionice|chrt|taskset|unshare|watch|systemd-run|bwrap|nsenter|flatpak-spawn)$'
  for ((idx = 0; idx <= ${#words[@]}; idx++)); do
    [[ "${kinds[idx]:-}" == target ]] && continue
    if ((idx == ${#words[@]})) || [[ "${kinds[idx]}" == sep ]]; then
      if [[ -n "${export_name}" ]]; then
        # A backslash before a newline joins the two lines.
        export_text="${export_text//$'\\\n'/}"
        [[ "${export_text}" =~ ${text_exports_re} ]] && refuse "${GATED_EXPORT_MSG}"
        ((saw_export)) && refused_with_export "${trap_action}" && refuse "${GATED_EXPORT_MSG}"
        trap_texts+="${trap_action}"$'\n'
        if mentions_gated_command "${trap_action}" || [[ "${trap_action}" =~ ${trap_assigns_re} ||
          "${trap_action}" =~ ${trap_moves_re} ]]; then
          trap_actions+="${trap_action}"$'\n'
        fi
      elif [[ "${export_text}" =~ ${shell_options_re} ]]; then
        # The export stays in that shell, so with -c only its own text is read
        # for a gated command.
        shell_name="${BASH_REMATCH[2]}"
        shell_options="${BASH_REMATCH[3]}"
        shell_text="${export_text#*"${BASH_REMATCH[0]}"}"
        if [[ "${shell_options}" =~ ${shell_allexport_re} ]]; then
          # With no -c, and no script or with -s, the shell reads its commands
          # from standard input: a here-document, a here-string or a pipe. That
          # text is elsewhere in the string, so all of it is read, less this
          # shell's own name.
          stdin_script=0
          [[ -z "${shell_text//[[:space:]]/}" || "${shell_options}" =~ [[:space:]]-[A-Za-z]*s ]] && stdin_script=1
          if [[ ! "${shell_options}" =~ [[:space:]]-[A-Za-z]*c ]]; then
            shell_text=''
            # `which bash -a` only names a shell, and starts none.
            ((stdin_script && shell_named)) && shell_text="${command_string/"${shell_name}"/ }"
          fi
          mentions_gated_command "${shell_text}" && refuse "${GATED_EXPORT_MSG}"
        fi
      fi
      trap_action='' export_name='' export_text='' shell_named=0 shell_runner=0
    elif [[ -z "${export_name}" ]] && ((${command_names[idx]:-0})) && [[ "${words[idx]}" =~ ^(eval|trap|shopt)$ ]]; then
      export_name="${words[idx]}"
      [[ "${export_name}" == shopt ]] && export_text+='shopt '
    elif [[ -n "${export_name}" ]]; then
      unquote_word "${raw_words[idx]}"
      export_text+="${unquoted} "
      if [[ "${export_name}" == trap && -z "${trap_action}" && "${unquoted}" != -- ]]; then
        trap_action="${unquoted}"
      fi
    else
      # The name scan does not step over flock and its like, or `find -exec`,
      # so a shell anywhere after one of them is taken to be started.
      if { ((${command_names[idx]:-0})) && [[ "${words[idx]##*/}" =~ ${shell_runner_re} ]]; } ||
        [[ "${words[idx]}" =~ ^-(exec|execdir|ok|okdir)$ ]]; then
        shell_runner=1
      fi
      ((${command_names[idx]:-0} || shell_runner)) && [[ "${words[idx]##*/}" =~ ^(bash|sh|dash|ksh|zsh)$ ]] && shell_named=1
      # A quoted text that only mentions a shell, such as a commit message,
      # stays one word: \001 is no white space to the patterns above.
      export_text+="${words[idx]//[[:space:]]/$'\001'} "
    fi
  done
fi

# An assignment in front of a function call is exported to every command in the
# function's body: `f() { git diff HEAD; }; GIT_EXTERNAL_DIFF=./x f` ran ./x.
# The string is read again as though that setting were exported, so a gated
# command anywhere in it counts, in the body or not, as for a typed export.
# A string that exports is not read again: the export rules above have decided
# it, and the second reading is such a string, so it does not start a third.
# `NAME=value exit` hands the setting to an EXIT trap's action the same way,
# and `NAME=value source FILE` to a RETURN trap's. A function or trap that
# `source` text defines counts like one typed in the string. A trap whose
# action names a function the string defines counts too: the function may run
# a gated command (`trap f EXIT`).
# Not seen: a function defined in an earlier Bash call, and an assigned call
# written inside `source` text.
calls_function=0
has_trap=0
[[ -n "${trap_actions}" || "${source_texts}" =~ (^|[^A-Za-z0-9_])trap[[:space:]] ]] && has_trap=1
spelled_string="${command_string//[\"\'\\]/}"
# Whether the string, or `source` text in it, defines a function of this name.
string_defines() {
  local at
  [[ "${source_texts}" =~ (^|[^A-Za-z0-9_])"$1"[[:space:]]*\([[:space:]]*\) ]] && return 0
  [[ "${source_texts}" =~ (^|[^A-Za-z0-9_])function[[:space:]]+"$1"([^A-Za-z0-9_]|$) ]] && return 0
  for ((at = 0; at < ${#words[@]}; at++)); do
    [[ "${words[at]}" == "$1" ]] || continue
    ((at > 0)) && [[ "${words[at - 1]}" == function ]] && return 0
    [[ "${words[at + 1]-}${words[at + 2]-}" == '()' ]] && return 0
  done
  return 1
}
# Only an assigned `exit` or `source` asks whether there is a trap.
if ((!has_trap)) && [[ " ${assigned_calls[*]} " == *' '@(exit|source|.)' '* ]]; then
  # The words of each action, split where the shell ends a word, then again
  # with quote marks and backslashes removed: `\f` and `f""oo` call f and foo.
  IFS=$' \t\n;&|(){}<>"\'' read -r -d '' -a trap_words <<<"${trap_texts}"$'\n'"${trap_texts//[\"\'\\]/}"
  for name in "${trap_words[@]}"; do
    string_defines "${name}" && has_trap=1
  done
fi
for name in "${assigned_calls[@]}"; do
  [[ "${name}" == exit ]] && ((has_trap)) && calls_function=1
  [[ "${name}" == @(source|.) && "${spelled_string,,}" == *return* ]] && ((has_trap)) && calls_function=1
  string_defines "${name}" && calls_function=1
done
((calls_function && !saw_export)) && refused_with_export "${command_string}" && refuse "${GATED_ENV_MSG}"

# A trap's action runs after commands written below it, in the directory they
# left the shell in: `trap 'git diff -- a .env' EXIT; cd /tmp` printed
# /tmp/.env. So the string is read again with each action at its end, which
# also shows a call there of a function the string defines (`trap 'NAME=value
# f' EXIT`). The argument keeps that reading from starting another.
if [[ -n "${trap_actions}" && "${traps_read}" != --traps-read ]]; then
  reason="$(jq -nc --arg c "${command_string}"$'\n'"${trap_actions}" '{tool_name: "Bash", tool_input: {command: $c}}' |
    CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget --traps-read 2>&1 >/dev/null)" ||
    refuse "${reason:-blocked: reading the action of a trap failed}"
fi

# env -C in front of git or an allow-listed command (see `check_gated_command`).
((saw_env_chdir)) && refuse "${DIRCHANGE_MSG}"

# The reader treats a double-quoted substitution as an opaque word. Counting
# parentheses cannot find its end reliably: comments and parameter expansions
# can contain `)`, and backticks unescape their bodies. Refuse if a protected
# program occurs anywhere, or another expansion or escape could build its name.
# A harmless separate command can also be refused; split the calls instead.
#
# `quoted_rest` is the string without one substitution's own delimiters: its
# `$(`, or, in a string with no `$(`, one pair of backticks. Besides `$`, a
# backtick and a backslash, a brace expansion builds a name (`g{i..i}t`,
# `g{i,x}t`), so does an extended glob (`g@(i)t` once `shopt -s extglob` is
# on; the name check keeps the substitution's `(` on that word), and so does a
# bracket glob (`g[!x]t`, which the name check splits at the `!`). A bracket
# glob is read as one when a name character or another glob touches its
# brackets, with quote marks removed; `[$(date)]` standing alone matches a
# single character and spells no protected program.
quoted_rest="${command_string/\$(/}"
[[ "${quoted_rest}" != "${command_string}" ]] ||
  { quoted_rest="${command_string/\`/}" && quoted_rest="${quoted_rest/\`/}"; }
unmarked_rest="${quoted_rest//[\"\']/}"
# The settings pass cannot see a command hidden this way either, so its names
# count too, quote marks removed: a guarded variable, alone or joined to an
# option (`printf -vHOME`), `SHELLCHECK_OPTS` among them since the linter
# reads file operands out of it on a later call, and `env` or `exec`, spelled out or as a `?` or `*`
# pattern, with an option anywhere after it (`env -i`, `exec -c` and
# `env >f -i` name no variable). Program names are matched lowercased, since
# `shopt -s nocaseglob` lets `/usr/bin/GI?` expand to the lowercase program.
unmarked="${command_string//[\"\']/}"
HIDDEN_SETTINGS='(^|[^A-Za-z0-9_]|-[A-Za-z]+)(HOME|PATH|XDG_CONFIG_HOME|SHELLCHECK_OPTS|GIT_CONFIG[A-Za-z0-9_]*)([^A-Za-z0-9_]|$)'
if ((quoted_substitution)) && { mentions_gated_command "${command_string,,}" ||
  [[ "${unmarked}" =~ ${HIDDEN_SETTINGS} ]] || names_env_with_option "${unmarked,,}" ||
  [[ "${quoted_rest}" == *[\$\`\\]* ]] ||
  [[ "${quoted_rest}" == *'{'*,*'}'* || "${quoted_rest}" == *'{'*..*'}'* ]] ||
  [[ "${quoted_rest}" == *[@+!?*]'('* ]] ||
  [[ "${unmarked_rest}" == *[A-Za-z0-9_?*]'['*']'* ]] ||
  [[ "${unmarked_rest}" == *'['*']'[A-Za-z0-9_?*[]* ]]; }; then
  refuse 'blocked: a double-quoted substitution cannot be checked reliably in a string that also names a protected program, HOME, PATH, XDG_CONFIG_HOME, SHELLCHECK_OPTS or a GIT_CONFIG variable, or env or exec (spelled out or as a ? or * pattern) with a later option, or holds another $, backtick, backslash, brace expansion, bracket glob or extended glob. Run the pieces as separate calls, or remove the extra expansion or escape.'
fi

# The text an `eval` runs, read in its place. eval joins its operands with
# spaces and runs the result in this shell, as part of the command it stands
# in, so a redirection on the eval is the text's (`eval 'git diff HEAD'
# >.env` writes the diff into .env), a redirection inside the text is a
# command's own (`f() { git diff HEAD; }; eval 'f >.env'`), and a function
# the text defines is called by the rest of the string (`eval 'f() { git
# diff HEAD; }'; f >.env`). The words of the string hold only `eval` and a
# quoted operand, so no scan above sees any of it. So the string is read
# again with each such eval replaced by the group bash runs, `{ TEXT` and a
# newline and `}`, its operands taken as bash hands them to eval
# (`unquote_word`, a leading `--` dropped), and the eval's redirections after
# the group, and the string is refused when that reading is. An eval at the
# start of a command is replaced wherever it stands, since a redirection
# that is not the eval's own reaches it just the same: on a group around it
# (`{ eval 'git diff HEAD'; } >.env`), on a call of a function whose body
# runs it (`f() { eval 'git diff HEAD'; }; f >.env`), or on the eval itself
# behind `builtin` or `command` (`builtin eval 'git diff HEAD' >.env`), which
# are read as the eval alone. An eval inside the text is replaced when the
# reading is made again, so a nest of them is read down to the commands at
# the bottom (`eval 'eval "git diff HEAD"' >.env`). Only an eval whose text
# could reach something checked is replaced: one with a redirection, or a
# `<`, `>`, parenthesis, brace or `function` in its text, one whose text
# names git or an allow-listed command, and any eval in a string that defines
# a function, whose text may call it (`f() { git diff HEAD; }; { eval f; }
# >.env`). The text of any other eval holds no command to charge a
# redirection to, and is left to the directory-change reading above, which is
# less strict than the group's.
#
# An eval whose operands are built when the string runs is refused before any
# of that: one whose command reaches a `$(`, a backtick or a process
# substitution, and one with a `$` outside single quotes in an operand (a
# variable, `$'...'`, an arithmetic expansion). eval runs that output as text
# this gate never sees, so `eval $(printf 'git diff HEAD >.env')`, `eval 'git
# diff' $(printf '>.env')` and `x='git diff HEAD >.env'; eval $x` each wrote
# the diff into .env with nothing here to read (review on arch-bootc#836 and
# #840, #839). It is refused whatever the substitution prints, as the
# double-quoted substitution above is, in a string that names git or an
# allow-listed command; `eval 'echo $HOME'` keeps its `$` in single quotes,
# where eval reads it as text this gate does see.
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
# shellcheck disable=SC2016 # the backticks quote command spellings for the reader
EVAL_TEXT_MSG='blocked: eval runs its operands as shell text in this shell, as part of the command it stands in, so a redirection on the eval reaches the commands in that text and a function the text defines is called by the rest of the string: `eval '"'"'git diff HEAD'"'"' >cosign.pub` truncates the trust anchor exactly as `git diff HEAD >cosign.pub` does. This string was read again with each eval replaced by the text it runs, and that reading is refused:'
if mentions_gated_command "${command_string}"; then
  eval_rewritten="${command_string}"
  eval_rewrote=0
  eval_defines_function=0
  [[ "${command_string}" =~ \([[:space:]]*\)|(^|[^A-Za-z0-9_])function[[:space:]] ]] && eval_defines_function=1
  eval_limit=${#command_string} # the start of the last replacement, so two never overlap
  for ((e = ${#words[@]} - 1; e >= 0; e--)); do
    if ! { [[ "${kinds[e]}" == word ]] && ((${command_names[e]:-0})); }; then
      continue
    fi
    # A mapfile or readarray stands in the same way, its -C callback being
    # the text it runs (`mapfile -C 'eval "exec >.env";:' -c 1 a <<<x; git
    # diff HEAD` wrote the diff into .env, as did a callback that nests a
    # trap or another mapfile; review on arch-bootc#841). Its other operands
    # are options and the array name, not text, so they are not read for a `$`.
    eval_is_map=0
    case "${words[e]}" in
    eval) ;;
    mapfile | readarray) eval_is_map=1 ;;
    *) continue ;;
    esac
    ((${body_flags[e]:-0})) && continue
    eval_first=${e}
    while ((eval_first > 0)) && [[ "${kinds[eval_first - 1]}" != sep ]]; do ((eval_first--)); done
    eval_last=${e}
    while ((eval_last + 1 < ${#words[@]})) && [[ "${kinds[eval_last + 1]}" != sep ]]; do ((eval_last++)); done
    for ((k = e + 1; k <= eval_last && !eval_is_map; k++)); do
      has_dollar_outside_single_quotes "${raw_words[k]}" && refuse "${EVAL_SUBST_MSG}"
    done
    eval_end=${#command_string}
    if ((eval_last + 1 < ${#words[@]})); then
      # shellcheck disable=SC2016 # the literal `$(` is the separator's name
      if ((!eval_is_map)); then
        case "${words[eval_last + 1]}" in
        '$(' | '(' | '`') refuse "${EVAL_SUBST_MSG}" ;;
        *) ;;
        esac
      fi
      eval_end=${entry_ends[eval_last + 1]}
    fi
    eval_start=0
    ((eval_first > 0)) && eval_start=$((entry_ends[eval_first - 1] + 1))
    ((eval_end <= eval_limit)) || continue
    eval_text=''
    eval_targets=''
    eval_before=''
    eval_operands=0
    eval_special=0
    map_next='' map_done=0
    for ((k = eval_first; k <= eval_last; k++)); do
      if [[ "${kinds[k]}" == target ]]; then
        eval_targets+=" ${redirects[k]}${raw_words[k]}"
        eval_special=1
      elif ((k < e)); then
        # `builtin` and `command` only name the eval that follows, and a
        # group does not stand after either, so they are left out of the
        # group that takes the eval's place (`command -p -- eval ...`).
        case "${words[k]}" in
        builtin | command | -p | --) ;;
        *) eval_before+="${raw_words[k]} " ;;
        esac
      elif ((k > e)); then
        if ((eval_is_map)); then
          mapfile_callback_step "${raw_words[k]}"
          [[ -n "${map_callback}" ]] && eval_text+="${map_callback}"$'\n'
          continue
        fi
        unquote_word "${raw_words[k]}"
        if ((eval_operands == 0)) && [[ "${unquoted}" == -- ]]; then
          eval_operands=1
          continue
        fi
        eval_operands=1
        eval_text+="${unquoted} "
      fi
    done
    ((eval_is_map)) && [[ -z "${eval_text}" ]] && continue
    [[ "${eval_text}" == *[\<\>\(\)\{\}]* || " ${eval_text}" == *[[:space:]]function[[:space:]]* ]] && eval_special=1
    mentions_gated_command "${eval_text}" && eval_special=1
    ((eval_defines_function)) && eval_special=1
    ((eval_special)) || continue
    eval_rewritten="${eval_rewritten:0:eval_start} ${eval_before}{ ${eval_text}"$'\n'"}${eval_targets} ${eval_rewritten:eval_end}"
    eval_limit=${eval_start}
    eval_rewrote=1
  done
  if ((eval_rewrote)); then
    reason="$(jq -nc --arg c "${eval_rewritten}" '{tool_name: "Bash", tool_input: {command: $c}}' |
      CLAUDE_PROJECT_DIR="${PWD}" "${BASH:-bash}" "${GATE_SELF}" --within-budget 2>&1 >/dev/null)" ||
      refuse "${EVAL_TEXT_MSG} ${reason:-the reading failed}"
  fi
fi

exit 0
