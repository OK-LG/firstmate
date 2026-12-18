# Boat runtime backend

The `boat` backend runs a ship or scout worker inside its own fresh [boat.dev](https://boat.dev) machine instead of a local worktree pane.
The machine holds the task's only copy of the project, runs the worker's agent in a tmux session, and runs the task's required checks.
Firstmate keeps supervising the worker from its home through the boat.dev API.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.

## Setup

Pick boat when routine worktrees, builds, reviews and typechecks must not run on the Firstmate machine.

Prerequisites on the Firstmate machine:

- `curl`, `jq` and `base64`.
- A boat.dev account with billing enabled and an API key.
- One or more boat environments that give a machine a GitHub token (`GH_TOKEN`) able to clone and push the project, and that route model logins through the boat AI credentials proxy.

Three local, gitignored files in the home's `config/` directory configure the backend:

| File | Content |
| --- | --- |
| `config/boat.env` | One line `BOAT_API_KEY=<key>`, mode `600`. |
| `config/boat-allowed-accounts` | The account allow-list: `<credential>:<full account id>` entries separated by commas, blanks or lines, with `#` comments. |
| `config/boat` | `key=value` settings, listed below. |

The API key is parsed from `config/boat.env`, never executed, never printed, and never sent into a machine; a file readable by group or others is refused.
A machine gets its GitHub token and its model login only from the boat environment it starts in; Firstmate copies no credential into it.

The allow-list credentials are `claude-subscription` (the `claude` harness) and `chatgpt-subscription`.
`chatgpt-subscription` entries are read but back no launch, because a `codex` launch refuses before any machine starts.
Each entry names a full account id as boat.dev reports it; a short hexadecimal id is refused as a likely prefix.

`config/boat` keys:

| Key | Default | Meaning |
| --- | --- | --- |
| `environment` | none (required) | The boat environment a task machine starts in. |
| `environment.<project>` | none | The same, for one project directory name. |
| `scout_environment` | `environment` | The environment for scout tasks, such as independent reviews, for example one with a read-only repository token. |
| `scout_environment.<project>` | none | The same, for one project. |
| `type` | `large` | The boat machine type. |
| `ttl_hours` | none (required) | The machine's time to live in whole hours; boat.dev ends the machine when it runs out. |
| `max_live` | none (required) | The most machines this home may have at once, a whole number; a launch beyond it refuses. |
| `daily_stop_usd` | none (required) | No new machine starts once the boat spend since 00:00 UTC reaches this many US dollars. |

`ttl_hours`, `max_live` and `daily_stop_usd` are the home's approved boat allowances, so Firstmate has no default for them.
A launch whose `config/boat` lacks one of them, or holds a value that is not a positive number, refuses before any machine starts and names the key.
Firstmate never writes `config/boat`.

Check the setup with `FM_HOME=<home> bin/fm-boat.sh doctor`.
It reads the three allowances, the key and the allow-list, checks each configured environment's active Claude account, and prints this home's live machine count and today's spend.
It names each missing or invalid allowance.

## Selection

Boat is never auto-detected.
Select it for one task with `--backend boat` under that task's own authority, or for a home with `boat` in local `config/backend` or `FM_BACKEND=boat`.
The default backend stays unchanged.

## What a launch does

`bin/fm-spawn.sh` hands a boat task to `bin/fm-boat.sh launch`, which works in this order:

1. It refuses any task kind other than ship and scout, a ship whose delivery mode is not `direct-PR`, a raw launch command, the `codex` harness, and a `config/boat` without a valid `ttl_hours`, `max_live` or `daily_stop_usd`.
2. It checks the account guard: the environment exists exactly once, its credential profile has the AI proxy on, and the harness's credential has exactly one active account, which is on the allow-list.
   It never switches an account.
3. It takes the home-wide create lock `state/.boat-create.lock`, so two launches never pass `max_live` together.
   Under that lock it checks the cost guards (fewer than `max_live` machines carry this home's label, and today's spend is below `daily_stop_usd`), then creates the machine.
4. It creates one fresh machine, never from a saved snapshot, labelled `managed-by=firstmate`, `fm-home=<home tag>` and `fm-task=<id>`.
5. It waits until the machine runs, the boat-provided `GH_TOKEN` and model login are present, and `tmux`, `git`, `gh`, `jq`, `base64` and the harness are installed.
6. It clones the project's GitHub origin over https at the task's base branch into `/home/user/work/<repo>`, detached, with the project's own git user name and email.
7. It places the launch brief, with every path in this home rewritten to the machine's mirror `/home/user/fm-home`, and starts the harness in the tmux session `fm-<id>`.
8. It reads the agent's screen for 60 seconds (`FM_BOAT_START_WATCH`) and refuses on a usage-limit or login line, a dialog it cannot answer, or an agent that exits.

Every refusal names its exact reason, such as a billing error from boat.dev, a missing GitHub token, a missing model login or a usage limit.
A refusal after step 4 deletes the machine it created; nothing ever falls back to a local worktree.
`bin/fm-boat.sh relaunch` starts a replacement agent in the task's recorded machine and never deletes it.

## Task shape and metadata

A boat task record holds:

- `backend=boat`, `boat_vm=<sandbox id>`, `boat_environment=` and `boat_account=<credential>:<account id>`.
- `window=<sandbox id>:fm-<id>`, the machine and the tmux session that holds the agent.
- `worktree=boat://<sandbox id>/home/user/work/<repo>`, the copy inside the machine.

`state/<id>.boat-sync` holds the sync position and the copy's last read facts; [`bin/fm-boat-lib.sh`](../bin/fm-boat-lib.sh)'s header owns its fields and the machine layout.

## Supervision

The watcher runs `bin/fm-boat.sh sync-all` in the background, at most once every 15 seconds (`FM_BOAT_SYNC_INTERVAL`), while any boat task exists.
One sync round per task reads the machine once and brings home:

- New whole status lines, appended to the task's ordinary `state/<id>.status`, so crew state and the watcher read them like local ones.
- Busy and idle events from the Claude hooks in the machine, applied to the task's busy record.
- The worker's steering-inbox acknowledgements.
- Task material from `data/<id>/` in the machine, such as `report.md`, each file up to 4 MiB.
- The copy's head, branch, uncommitted-path count and the remote branch that contains its head.

Status lines therefore reach the home within one sync interval and one watcher poll after the worker writes them.
The round reads the status bytes in the machine first, then the facts and the task material list.
At home it pulls the task material and records the facts before it appends the status lines.
A `done` line is therefore never judged against facts older than the line, and a scout's `done` line never arrives before its report.

- `bin/fm-send.sh` stores the steer in the home inbox as usual; the adapter copies every unsent message into the machine's inbox before it types the doorbell.
- `bin/fm-peek.sh` shows the agent's tmux screen.
- `bin/fm-control.sh` interrupts, exits and relaunches the agent with the keys Escape, Enter, `C-c` and `C-u`.
- Liveness comes from the machine's process tree under the tmux pane; a machine that is gone, stopped or failed reads as a missing agent.
- A ship's done line is accepted when the last sync read its head on a remote branch of the machine's copy.

## Checks and reviews

The worker runs every required check, such as typecheck, lint and tests, in its own machine; the launch brief tells it so.
An independent review runs as a scout on its own machine, started in `scout_environment`.
Its instructions name the pull request and its exact head revision; the reviewer fetches that revision, runs the required checks there, and writes its findings to its report.
A boat task keeps its task record in this home until cleanup, so a passing boat review or a boat ship is merged through `bin/fm-pr-merge.sh` with its own task id, as a local one is.
That merge records `pr=` and `pr_head=`, reading the head from the forge by the pull request URL because the task has no local copy, and a boat ship's merge is refused while its last sync shows the head unpushed.

## Cleanup and cost

boat.dev bills a machine per second while it exists.
These bounds keep idle machines short-lived:

- `bin/fm-teardown.sh` deletes the machine as soon as the task's work is safe.
  It first syncs the task once more, so a scout's report reaches `data/<id>/report.md` before the report check.
  For a ship it then fetches in the machine and requires a clean copy with no stash whose head is on a remote branch or in a merged PR.
  Only then does it stop the machine, delete it, and prove it gone (a not-found answer or a deleted state).
  A refused cleanup keeps the machine and the task record; `--force` is the explicit discard.
- `ttl_hours` ends every machine at a fixed age, whatever happens to its task.
- `max_live` and `daily_stop_usd` stop new launches.
- A worker whose agent stops or stalls is reported like any other worker, and its machine stays billed until it is relaunched or cleaned up.
- `bin/fm-boat.sh sweep` lists the machines that carry this home's label but have no task record, for example after a launch whose delete also failed.
  `sweep --delete` deletes such a machine only when every copy in it is landed, and names each machine it keeps.
  Run it at session start and whenever `doctor` shows more machines than boat tasks.

`bin/fm-boat.sh delete <id>` deletes one task's machine after the same landed-work test; `--discard` skips the test and is for an explicitly approved discard only.

## Active limits

- A ship must use the `direct-PR` delivery mode: a machine has no no-mistakes daemon, and `local-only` needs a local copy.
  The boat backend refuses a ship whose delivery mode is `no-mistakes` before any machine starts.
  That ship keeps running locally under the full no-mistakes pipeline, so it loses no protection.
  A `direct-PR` ship on Boat gets an independent review of the pull request's exact head revision, by a review scout on its own Boat machine.
  Its merge goes through the `bin/fm-pr-merge.sh --expected-head` guard that this project already uses for direct-PR work.
- Boat runs Claude workers, and never a secondmate.
- A Codex launch refuses before any machine starts, because interactive Codex does not start on the boat AI proxy: `account/read failed: workspace backend must use an HTTPS origin without credentials (code -32603)`.
  The refusal comes from the backend's harness check and from `bin/fm-boat.sh launch` and `relaunch`, so no boat.dev machine is created or billed.
  [The verification record](verification/runtime-backends.md#boat) holds the live proxy error.
  Nothing falls back to another harness.
- Follow-up, not built: a Codex turn mode could run the first turn as `codex exec` and each later steer as a `codex exec resume <session>` turn while the agent is idle.
- The project's origin must be a GitHub repository.
- Paths in the launch brief that point into Firstmate's code root, rather than its home, are not rewritten.

## Regression entry points

```sh
tests/fm-backend-boat.test.sh
FM_BOAT_LIVE=1 tests/fm-backend-boat-live-e2e.test.sh
```

The first runs every launch, refusal, sync, steer, peek and cleanup path against a fake boat.dev API.
The second starts one real machine with this home's boat configuration, so it costs money and model quota.
It launches a ship (or a scout with `FM_BOAT_LIVE_KIND=scout`) whose worker makes no commit, then checks the status sync, a refused cleanup of the unfinished task, a steer and its acknowledgement, the report, and a cleanup that passes the landed-work test and deletes the machine.
[`verification/runtime-backends.md`](verification/runtime-backends.md#boat) records the live evidence.
