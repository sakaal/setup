# Cloud-session scenario

Status: accepted.

Setup serves two operating scenarios. The **local host** is the operator's own
Mac or Linux machine, bootstrapped by the `setup.sh` one-liner in the README. A
**cloud session** is a hosted AI agent's container whose platform runs an
operator-supplied setup script before the agent starts (Claude Code on the web
is one such platform); the agent's tool, enrolled in `agent-map.json`, is the
container's **owning tool**. This document specifies the cloud-session
scenario: what it delivers, its entry point, how it shares the wiring engine
with the local host, and where the operator's personal settings live.

## Scope

**CLOUD-SCOPE**: A cloud session receives the operator's AI-assistant
configuration and nothing else: the workspace repo, the `~/.config/ai/` hub
linked into its `ai/`, and user-scope wiring for every enrolled tool present in
the container, MCP servers excepted (CLOUD-MCP). Everything else the local host
receives — SSH keys, the GitHub PAT, the vault password, packages, shell
environment, the repos listed in `workspace.repos` — stays with the local host,
because the platform already provides the container's tooling and GitHub
access, and the session's own repos are the ones the platform attaches.

The two scenarios are separate deliverables, each with its own scope, audience
and threat model:

| | Local host | Cloud session |
|---|---|---|
| Entry | `setup.sh` one-liner, run by the operator | one-liner in the platform's setup-script field |
| Runs | on demand, operator present | at environment build and each session start, unattended |
| Secrets | Proton Pass, then Ansible Vault | none consumed |
| GitHub access | SSH key and PAT from Pass | the platform's authenticated proxy |
| Installs | tools, packages, credentials | nothing |
| On divergence | halts and reports | reports and continues; `cloud.sh` exits 0 |
| Delivers | the full environment | AI-assistant configuration only |

## Entry point

**CLOUD-ENTRY**: The platform's setup-script field holds a one-liner that
fetches `cloud.sh` from this repo at a pinned ref, mirroring the local host's
fully pinned one-liner:

```bash
SETUP_REF=vX.Y.Z /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sakaal/setup/vX.Y.Z/cloud.sh)"
```

It takes no workspace argument: the workspace is the repo attached to the
session (CLOUD-WORKSPACE-REPO). A positional argument left in an older one-liner
is reported as ignored.

The logic lives in the repo and evolves with `agent-map.json`; the one-liner
changes only to move to a newer tag.

**CLOUD-STEPS**: `cloud.sh` performs, in order:

1. Clone this repo at `SETUP_REF` into `$SETUP_DIR` (default `~/setup`), or
   fast-forward an existing clone of it; any other content at that path is
   reported and left alone.
2. Find the workspace repo among the session's attached checkouts
   (CLOUD-WORKSPACE-REPO); it is never cloned, so the session holds one copy.
   With none found, or more than one, it reports why and wires no hub.
3. Deploy `agent-map.json` into the hub and run the shared wiring engine
   (CLOUD-WIRING) from the setup clone; the wiring includes the session-start
   hook (CLOUD-REFRESH). It runs even when no workspace was found, without
   the hub, so the hook is registered and the next session start retries.
4. Check the expected variables (CLOUD-ENV-VARS).
5. Report each outcome as `→` / `!` / `✗` lines, and exit 0 on every path so no
   problem blocks the session. A failed clone's `✗` line carries the first line
   of git's error, with any credentials in a URL removed.

**CLOUD-REFRESH**: Every session start runs `cloud.sh` again from the setup
clone, through the owning tool's session-start hook. The platform runs the
setup script only when it builds an environment, and may reuse a built
environment across sessions; without the refresh, the setup clone lags its
ref. The refresh is the same idempotent sequence: it fast-forwards the setup
clone (which stays at `SETUP_REF`), finds the attached workspace checkout again,
re-applies the wiring and re-checks the variables, with network steps bounded
by a timeout so a slow host delays the session only briefly. The workspace
checkout is the platform's and is never fetched or moved: the hub links into
it, so the agent's edits to its `ai/` take effect at once, committed or not. Instructions a tool loads before its
session-start hook runs take effect from the following session; files the agent
reads on demand, such as the rules, are current at once.

The hook is registered by a distribute entry per tool in `agent-map.json`:
class `session-start`, method `generate`, whose shared source is the refresh
command rather than a hub file, with an `ai-sync` emitter for the tool's
settings format (for Claude Code, a `SessionStart` hook matching `startup` and
`resume` in `~/.claude/settings.json`). The entry carries `scenarios:
["cloud"]`. The `scenarios` field names the scenarios an entry applies to —
`local` for the local host, `cloud` for a cloud session — and an entry without
it applies to both. The refresh hook is cloud-only because on the local host
the workspace clone is the operator's working copy. A platform that skips
session-start hooks still gets the build-time run; Claude Code on the web
documents, as read on 2026-09-26, that it skips them in sessions with more than
one repository.

The owning tool honors user-level settings written inside the container. On
Claude Code on the web, as observed on 2026-09-26, the platform launches Claude
Code with its own settings file (`--settings`) and without restricting the
setting sources, so `~/.claude/settings.json` is loaded; in that container, a
`SessionStart` hook written there fired at startup, and the agent received its
`additionalContext`.

**CLOUD-SUMMARY**: Every run ends with one summary line of what it put in place
beyond a default session: the setup clone's absolute path with its tag or
branch and commit; the workspace checkout's absolute path with its commit, or that
it is not loaded; the tools wired; and the expected environment variables that
are set. Each path names its repo, so the line repeats no repo name. It carries
paths, commit ids and names only, never a value, so an agent finds the clones
without guessing from its working directory, which is the platform's own
checkout. A field that cannot be determined is left out:

```
loaded: /root/setup vX.Y.Z@1a2b3c4; /root/workspace 3882397; tools: claude-code; env: GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL, GIT_COMMITTER_NAME, GIT_COMMITTER_EMAIL
```

A build-time run prints it last, as `→ loaded: …`, in the setup log. A
session-start run returns it on every start, followed by any warnings and
errors, both as the user-facing message and as the agent's context, so a clean
start is told apart from a hook that did not run. The agent's context carries
it because a client need not display the message: as observed on 2026-10-02,
the Claude app shows nothing of it. On a clean start the context is the summary
line alone, with no instruction, so the agent can say what was loaded when
asked; the instruction to tell the operator comes only with warnings or errors.
The tools come from `ai-sync --report-tools`, which names each tool with an
entry changed or already in place.

## Shared wiring engine

**CLOUD-WIRING**: The hub build and every distribute-lane wiring method run in
one engine, `ai-sync`, shared by both scenarios. At v2.6.0 the work is split:

- stage 09 (Ansible) links the hub (`09-ai-config.yml`) and applies the `link`
  and `import` entries (`09-ai-wire-one.yml`);
- `ai-sync` (stdlib Python) applies the `generate` and `wrap` entries.

`ai-sync` absorbs the hub build and the `link`/`import` methods with the same
decision table stage 09 applies: an absent path, or an empty file, is created;
the correct link or stub is a no-op; anything else is a conflict, reported and
never touched. Such a wiring conflict makes `ai-sync` exit 2; a render conflict
(a divergent MCP server, say) is reported without changing the exit status.
Stage 09 keeps installing the tools and deploying `ai-sync`, `ai-harvest`,
`ai-distill` and the manifest, then calls `ai-sync` and halts on a wiring
conflict. `cloud.sh` calls the same `ai-sync` and reports its conflicts, still
exiting 0.

Tool selection stays data-driven: an entry applies when its tool's `detect`
directory exists and its `scenarios` include the running one, so a container is
wired for whichever enrolled tools it has. The container needs no Ansible,
since `ai-sync` depends only on Python's standard library.

**CLOUD-MCP**: The MCP entries (class `mcp`) carry `scenarios: ["local"]`, so a
cloud session starts without the servers in `mcp.json`. Those servers are
configured for the local host and may depend on binaries or credentials a
container lacks, and a server that cannot start fails again in every session.
The hub still links `mcp.json`; no tool in a cloud session is wired to it.

Workspace-scope entries do not apply in a cloud session: the platform checks
out the session's repos side by side, not inside the workspace repo, so no
workspace-root
instruction file sits above them. The user-scope instruction entry carries
`AGENTS.md`, which points the agent at the rules under `~/.config/ai/rules/`.

## Operator settings

**CLOUD-IDENTITY**: The git author and committer identity is set per cloud
environment, through the platform's environment variables:

```
GIT_AUTHOR_NAME=<name>
GIT_AUTHOR_EMAIL=<email>
GIT_COMMITTER_NAME=<name>
GIT_COMMITTER_EMAIL=<email>
```

These variables take precedence over every git configuration file, so they
survive the platform's own git configuration: on Claude Code on the web, as
observed on 2026-09-26, the container rewrites `~/.gitconfig` with the
platform's identity at container start and again when a session resumes, and a
resume does not re-run the setup script. The precedence also scopes the
identity to the environment, which matches how an operator separates identity
contexts: one environment per context (personal, each employer), each authoring
under its own name.

On the local host, stage 07 applies the identity the workspace manifest
declares (`config.user` in `workspace.repos`) to git's configuration files; in
a cloud session the platform's rewrite would undo that, so the environment
carries the identity instead.

The values are personal content, so this repo names the variables and nothing
more; the README's cloud section shows them with placeholders. The four are
always expected variables (CLOUD-ENV-VARS), since commits made without them
carry the platform's identity.

**CLOUD-ENV-VARS**: Each run names every expected variable the environment
lacks, so that before making a request the operator knows which requests will
fail for want of access, and which variable to add. The expected set is the
four identity variables (CLOUD-IDENTITY) and the credential variables the
workspace repo names in a `.env.example` at its root, the dotenv convention for
listing a project's variables. The file is never loaded as a `.env` file: the
values live only in the platform's environment facility, and the file documents
the variables expected there; that field takes the same `NAME=value` format, so
the file doubles as the checklist for filling it in. Each declaration is a
`NAME=` line, and the comment line directly above it states what the credential
grants:

```
# GitHub API for the gh CLI (read-only token)
GH_TOKEN=
```

A variable counts as present when it is set and non-empty. The check reads
presence only; no value is printed or logged. Each missing variable is reported
as `! missing environment variable NAME — <purpose>`, the purpose taken from
its comment. A declaration line carrying a value is reported as an error,
without echoing the value, because the file is committed; a line whose name is
not a valid variable name is reported and skipped. An environment whose
one-liner names a different workspace repo checks that repo's declarations, so
each identity context declares its own expected set.

The report reaches the operator by two paths. The build-time run writes it to
the platform's setup log. The session-start run returns it to the owning tool
as context for the agent — the documented channel (for Claude Code, the hook's
`additionalContext`) — and, after the summary line (CLOUD-SUMMARY), as a
user-facing message where the client displays one. With the missing names in
context, the agent tells the operator at the start of the session and names the
missing variable when a request depends on it. A variable added in the
environment's settings reaches sessions started afterwards, whose check then
passes.

**CLOUD-WORKSPACE-REPO**: The operator attaches the workspace repo to each
session, beside the repo worked in; the platform checks the attached repos out
side by side in one directory, after which it runs the setup script there. The
workspace repo is the attached checkout with `workspace.repos` at its root
(WORKSPACE-DIR in `AGENTS.md`), whatever the repo is named; neither its name
nor its origin is compared, so `workspace_repo` in `setup.yml` does not apply.
The directory searched is the one `cloud.sh` starts in — or, when it starts
inside a git checkout, as the session-start hook does, that checkout's parent.
Only its immediate subdirectories are searched. A private repo not attached
cannot be reached at all: the platform's proxy authenticates git only for
attached repos (as observed on 2026-10-02).

## Invariants

How the cloud-session scenario keeps each invariant in `AGENTS.md`:

1. **Single source for secrets** — it consumes no secrets; GitHub access is the
   platform's, and the credential check reads only whether a variable is set.
2. **Non-destructive & idempotent** — the same detect → decide → never-clobber
   decision table; re-running changes only what is missing or stale.
3. **Anchor only upstream** — it depends on the git host and the hosting
   platform, neither of which it configures.
4. **No fixed home** — `SETUP_DIR` applies as on the local host, and the
   workspace is found wherever the platform checks it out.
5. **Public mechanism, private content** — `cloud.sh` and the one-liner are
   mechanism; the workspace repo and the values of the identity and credential
   variables stay private.
6. **Cross-platform, side by side** — containers are Linux, and `cloud.sh`
   installs nothing.
7. **Personal scale** — severity-tagged console output only.
8. **Data-driven where open-ended** — tools and their wiring come from
   `agent-map.json`; no tool is named in `cloud.sh`.
9. **Complete, lane-categorized coverage** — each tool's session-start hook
   joins the distribute lane as a cloud-only entry, the MCP entries are
   local-only, and every other entry applies to both scenarios. Harvest has
   nothing to collect in a cloud session, since the container, with every store
   the tools kept in it, is discarded when the session ends.

The mission statement in `AGENTS.md` and the README's overview widen from "a
fresh personal Mac or Linux machine" to include cloud sessions.

## Changes

- `cloud.sh` — the cloud entry point, beside `setup.sh`.
- `files/ai-sync` — hub build, the `link`/`import` methods, a session-start
  hook emitter, and scenario selection; a wiring conflict exits 2.
- `files/agent-map.json` — the `session-start` class and the `scenarios` field
  in the legend, a hook entry per tool that offers one, and `scenarios:
  ["local"]` on the MCP entries.
- `tasks/09-ai-config.yml`, `tasks/09-ai-sync.yml`, `tasks/09-ai-wire-one.yml`
  — hub and wiring replaced by a call to `ai-sync`; tool installs and deploys
  unchanged.
- `tests/test-ai-sync.sh` — the decision table, the hub build, scenario
  selection and the hook emitter, in a mktemp home, alongside the existing
  script tests.
- `tests/test-cloud.sh` — the credential check (missing, present, a committed
  value, an invalid name) with no value ever in the output.
- `AGENTS.md` and `README.md` — the two scenarios, the cloud one-liner, the
  identity variables and `.env.example`, and the verification commands for the
  new tests.
- The workspace repo — a `.env.example` naming its expected variables, and
  its whitelist entry in `.gitignore`.
