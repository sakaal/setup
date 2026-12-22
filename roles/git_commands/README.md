# git_commands

Installs Git subcommands: scripts named `git-<name>`, which Git runs as
`git <name>` when their directory is on `PATH`.

| Command | Does |
|---|---|
| `git branch-cleanup` | deletes merged branches once each is proven merged; `-h` is the reference |
| `git pull-all` | pulls a repository and the ones directly inside it; `--help` opens its man page |

## Variables

| Variable | Default |
|---|---|
| `git_commands_bin_dir` | `~/bin` |
| `git_commands_man_dir` | `~/.local/share/man` |

To add a command, put the script in `files/` and its name in
`git_commands_scripts` in `defaults/main.yml`; a man page goes in
`git_commands_man_pages`. Its test goes in the repository's `tests/`.
