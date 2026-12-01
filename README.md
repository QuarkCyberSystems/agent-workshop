# Agent workshop

Run **Claude Code** and **OpenAI Codex** on a small cloud server, on the subscriptions you already pay for, and steer them from your phone. The server has **no open ports**.

```
 phone                           small cloud server (no open ports)
 ─────                           ──────────────────────────────────
 Claude app ── vendor relay ──▶  claude remote-control  (systemd + tmux, user `agent`, no sudo)
                                   └─ one git worktree per session you start
                                   └─ Codex reviews from inside Claude (official plugin)
 GitHub app ◀──────────────────  branches, pull requests, CI ── a person merges ──▶ main
 Tailscale  ── private network ▶ SSH for the rare hands-on fix
                                 PostgreSQL 16 · Redis 7 · NATS  (rootless podman, 127.0.0.1)
```

One agent builds, the other reviews, and a person picks the work and merges. We call it a workshop rather than a "software factory" because the person is the point. The background is in [our blog post](https://quarkcs.com/blog/artificial-intelligence/how-we-set-up-a-software-factory-and-why-we-call-it-an-agent-workshop).

> **Status.** These scripts run our own workshop on Ubuntu 24.04 (DigitalOcean, 2 vCPU / 4 GB). They are a starting point, not a product: read them before you run them. The section "Not confirmed by vendor docs" lists the parts the vendors do not document.

## What's here

| File | What it does |
|---|---|
| `01-root-setup.sh` | Run once as root. Upgrades the system, adds a 4 GB swap file, installs gh, Node 24 and podman, creates the `agent` user (no sudo), sets SSH to keys only, turns on unattended upgrades, joins Tailscale with `--ssh` |
| `02-agent-setup.sh` | Run once as `agent`. Installs uv, Claude Code, Codex and pnpm in the home directory, starts the backing services, logs gh in with a fine-grained token, clones your repo, installs the systemd units |
| `compose.yml` | PostgreSQL 16, Redis 7 and NATS on `127.0.0.1`, with `restart: always` so they return after a reboot |
| `claude-settings.json` | Permission rules for Claude Code: routine git, gh and test commands pre-approved; pushing to `main`, force-pushing, merging and repo-settings commands denied |
| `bin/claude-rc-loop` | Keeps `claude remote-control --spawn worktree` running and restarts it if it exits |
| `bin/workshop-codex` | `workshop-codex issue-42` opens Codex in its own worktree, inside tmux |
| `bin/workshop-status` | One-screen health check, readable on a phone |
| `systemd/` | `claude-rc.service`, plus a timer that fast-forwards the main checkout every 30 minutes |

## You need

- Claude Pro, Max, Team or Enterprise, for Remote Control.
- ChatGPT Plus or higher, for Codex.
- A Tailscale account (the personal plan is free).
- A GitHub repository you can create a fine-grained token for.
- An Ubuntu 24.04 server: 2 vCPU / 4 GB is the smallest that works for us.

## Setup (about an hour, mostly waiting)

**1. Create the server.** Ubuntu 24.04 with your SSH key. Attach a cloud firewall that allows SSH only from your current IP. That rule is temporary.

**2. Root setup.**
```sh
scp -r agent-workshop root@<server-ip>:/root/
ssh root@<server-ip> 'bash /root/agent-workshop/01-root-setup.sh'
```
Open the Tailscale link it prints and approve the server. Install Tailscale on your phone and laptop with the same account. Then check: `ssh agent@workshop` should work with no key or password prompt.

**3. A fine-grained GitHub token.** One repository only. Grant read/write on Contents, Pull requests and Issues, and read on Actions and Commit statuses. Leave out Administration, so it can't change visibility or settings or delete the repo, and Workflows, so it can't edit CI. This [template URL](https://github.com/settings/personal-access-tokens/new?name=agent-workshop&expires_in=90&contents=write&pull_requests=write&issues=write&actions=read&statuses=read) pre-fills everything except the owner and the repository, which you choose on the form.

**4. Agent setup (as `agent`, on the server).**
```sh
ssh agent@workshop
REPO=your-org/your-repo GIT_NAME="Your Name" GIT_EMAIL="you@users.noreply.github.com" \
  bash ~/agent-workshop/02-agent-setup.sh
exec bash -l
```
Optionally add `REPO_CHECK="make test"` to smoke-test the clone. The script refuses to run as anyone but `agent`.

**5. One-time logins, interactively.**
```sh
cd ~/work/repo && claude          # /login, trust the folder, /status shows your plan, /exit
claude remote-control --name agent-workshop --spawn worktree   # answer y, then Ctrl-C
codex login --device-auth         # enable device-code login in ChatGPT security settings first
```
Don't use `claude setup-token` here: those tokens cannot start Remote Control sessions.

**6. Start Remote Control and reboot to prove it comes back.**
```sh
systemctl --user enable --now claude-rc.service
workshop-status
```
`agent-workshop` now appears in the Claude app under **Code**. Reboot the server and check it returns by itself.

**7. Close the door.** Delete the inbound SSH rule from the cloud firewall. Tailscale still works, because the server connects out to it.

**8. Optional: Codex inside Claude.** As `agent`:
```sh
claude plugin marketplace add openai/codex-plugin-cc
claude plugin install codex@openai-codex --scope user
systemctl --user restart claude-rc.service
```
Then, in any Claude session, you can run `/codex:review --base main`, `/codex:adversarial-review`, or `/codex:rescue <task>`. Leave the plugin's stop-time review gate off unless you are watching: it can loop and use up your limits.

## A day from the phone

1. **GitHub app:** pick the next ready issue.
2. **Claude app:** start a session on `agent-workshop`: "Pick up issue #42." It gets its own worktree.
3. Approve the occasional command and answer the occasional question, then lock the phone.
4. "Run `/codex:review --base main` and address anything serious, then open the PR."
5. **GitHub app:** read the pull request and CI. A person merges.

## Guardrails, and where they stop

- **The agents' user has no sudo.** The token reaches one repository and can't touch settings or CI.
- **Claude's deny rules match command text, so they are not a security boundary.** `git -C . push origin main` slips past them. Protect `main` with a GitHub ruleset. On private repositories, GitHub enforces rulesets only on paid plans.
- **Billing stays on the subscription.** If `ANTHROPIC_API_KEY` is set, Claude Code bills that key instead. The loop unsets it, and so does `.bashrc`.
- **Every session shares one PostgreSQL.** Give each branch its own database for anything that migrates.
- **Usage limits are the throttle.** Two or three parallel sessions is realistic.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `claude: command not found` right after setup | Run `exec bash -l`: the new PATH is in `.bashrc` |
| Phone doesn't see the workshop | `tmux -L claude-rc attach` shows what it's waiting for; detach with Ctrl-B then D |
| `already served by a terminal claude remote-control` after a restart | Wait: the loop retries in 20 seconds while the old process exits |
| Locked out (Tailscale down) | Temporarily re-add the inbound SSH rule for your IP in the cloud firewall |

## Not confirmed by vendor docs

- **Remote Control under systemd.** The docs recommend tmux, and the service wraps tmux. Do the reboot test in step 6.
- **Where Remote Control puts worktrees.** The setup excludes `.claude/worktrees/` from git locally; `git worktree list` shows the real location.
- **Prompts returning after an update.** A Claude Code update may bring back the trust or enable prompts after a restart; if it does, the phone stops seeing the workshop.
- **Codex phone control.** At the time of writing, OpenAI's phone control of a machine needs their desktop app on macOS or Windows, which is why Codex runs here through the plugin, or over SSH in tmux.

## Licence

MIT. See [LICENSE](LICENSE).
