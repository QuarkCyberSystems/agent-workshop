#!/usr/bin/env bash
# 02-agent-setup.sh: run as the `agent` user, over SSH (not `sudo -u`), so the
# systemd user session exists:
#
#   ssh agent@workshop        (over Tailscale)
#   REPO=your-org/your-repo GIT_NAME="Your Name" GIT_EMAIL="you@users.noreply.github.com" \
#     bash ~/agent-workshop/02-agent-setup.sh
#
# Installs uv, Claude Code and Codex in the user's home, starts the backing
# services, logs gh in with your fine-grained token, clones the private repo and
# installs (but does not start) the Remote Control service. Safe to re-run.
set -euo pipefail

REPO="${REPO:?set REPO=owner/name (the GitHub repo the agents build)}"
WORK="$HOME/work"
CLONE="$WORK/repo"
SRC="$(cd "$(dirname "$0")" && pwd)"
: "${GIT_NAME:?set GIT_NAME (commit author name)}"
: "${GIT_EMAIL:?set GIT_EMAIL (use your GitHub noreply address)}"

[[ $EUID -ne 0 ]] || { echo "Run as the agent user, not root." >&2; exit 1; }
[[ "$(id -un)" == "${WORKSHOP_USER:-agent}" ]] \
  || { echo "This is $(id -un)@$(hostname), not ${WORKSHOP_USER:-agent} on the workshop server. SSH in first: ssh ${WORKSHOP_USER:-agent}@workshop" >&2; exit 1; }
systemctl --user show-environment >/dev/null 2>&1 \
  || { echo "No systemd user session. Log in over SSH as this user instead of using sudo/su." >&2; exit 1; }

mkdir -p "$HOME/.local/bin" "$HOME/.config/workshop" "$HOME/.local/state/workshop" \
         "$HOME/.config/systemd/user" "$WORK/wt"

echo "== PATH"
if ! grep -q 'workshop PATH' "$HOME/.bashrc"; then
  cat >> "$HOME/.bashrc" <<'EOF'
# workshop PATH and stack env
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"
set -a; [ -f "$HOME/.config/workshop/stack.env" ] && . "$HOME/.config/workshop/stack.env"; set +a
unset ANTHROPIC_API_KEY OPENAI_API_KEY   # agents must run on the subscriptions
EOF
fi
export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"

echo "== uv"
command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh

echo "== Claude Code (native installer, auto-updates)"
command -v claude >/dev/null || curl -fsSL https://claude.ai/install.sh | bash

echo "== Codex CLI and pnpm (user-level npm prefix, no sudo)"
npm config set prefix "$HOME/.npm-global"
command -v codex >/dev/null || npm install -g @openai/codex
command -v pnpm  >/dev/null || npm install -g pnpm

echo "== helper scripts"
install -m 755 "$SRC"/bin/* "$HOME/.local/bin/"

echo "== backing services (Postgres 16, Redis 7, NATS)"
ENVF="$HOME/.config/workshop/stack.env"
if [[ ! -f "$ENVF" ]]; then
  PW="$(openssl rand -hex 16)"
  umask 077
  cat > "$ENVF" <<EOF
PGPASSWORD=$PW
DATABASE_URL=postgresql+asyncpg://postgres:$PW@127.0.0.1:5432/app
REDIS_URL=redis://127.0.0.1:6379/0
NATS_URL=nats://127.0.0.1:4222
EOF
  umask 022
fi
install -m 644 "$SRC/compose.yml" "$HOME/.config/workshop/compose.yml"
set -a; . "$ENVF"; set +a
podman-compose -f "$HOME/.config/workshop/compose.yml" up -d
systemctl --user enable --now podman-restart.service

echo "== GitHub login (fine-grained token, this repo only)"
if ! gh auth status >/dev/null 2>&1; then
  read -rsp "Paste the fine-grained GitHub token (input hidden): " GH_TOKEN_IN; echo
  printf '%s' "$GH_TOKEN_IN" | gh auth login --hostname github.com --with-token
  unset GH_TOKEN_IN
fi
gh auth setup-git
git config --global user.name  "$GIT_NAME"
git config --global user.email "$GIT_EMAIL"
git config --global pull.ff only
git config --global init.defaultBranch main

echo "== clone $REPO"
[[ -d "$CLONE/.git" ]] || gh repo clone "$REPO" "$CLONE"
# Agent worktrees must never be committed; keep this local rather than editing the repo.
grep -qx '.claude/worktrees/' "$CLONE/.git/info/exclude" || echo '.claude/worktrees/' >> "$CLONE/.git/info/exclude"
# Optional smoke test of the clone, e.g. REPO_CHECK="make test" or "python3 -m pytest -q".
if [[ -n "${REPO_CHECK:-}" ]]; then
  ( cd "$CLONE" && bash -c "$REPO_CHECK" ) \
    || echo "WARNING: REPO_CHECK failed on main. Look before letting agents loose." >&2
fi

echo "== Claude Code permission rules (user level, this server only)"
mkdir -p "$HOME/.claude"
if [[ -f "$HOME/.claude/settings.json" ]]; then
  echo "   ~/.claude/settings.json exists, leaving it alone (compare with $SRC/claude-settings.json)"
else
  install -m 644 "$SRC/claude-settings.json" "$HOME/.claude/settings.json"
fi

echo "== systemd user units (installed, not started yet)"
install -m 644 "$SRC"/systemd/* "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now workshop-sync.timer

cat <<EOF

Done. First reload your shell so the new PATH applies:  exec bash -l
Next, runbook step 5 (one-time interactive logins):
  cd $CLONE && claude            # /login, trust the folder, then /exit
  claude remote-control --name agent-workshop --spawn worktree
                                 # answer 'y' to Enable Remote Control, then Ctrl-C
  codex login --device-auth      # needs device-code login enabled in ChatGPT security settings
Then:
  systemctl --user enable --now claude-rc.service
  workshop-status
EOF
