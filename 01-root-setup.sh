#!/usr/bin/env bash
# 01-root-setup.sh: run ONCE as root on a fresh Ubuntu 24.04 cloud server (tested on DigitalOcean).
#
#   scp -r agent-workshop root@<server-public-ip>:/root/
#   ssh root@<server-public-ip> 'bash /root/agent-workshop/01-root-setup.sh'
#
# Creates the unprivileged `agent` user the agents run as (no sudo), installs the
# system packages, hardens SSH, enables unattended security upgrades and joins
# the server to your tailnet. Safe to re-run.
set -euo pipefail

WORKSHOP_USER="${WORKSHOP_USER:-agent}"
TS_HOSTNAME="${TS_HOSTNAME:-workshop}"
HERE="$(cd "$(dirname "$0")" && pwd)"

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
. /etc/os-release
[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] \
  || echo "WARNING: written for Ubuntu 24.04, this is $PRETTY_NAME. Continuing." >&2

export DEBIAN_FRONTEND=noninteractive

echo "== packages"
apt-get update -q
apt-get -y -q upgrade
apt-get install -y -q --no-install-recommends \
  git tmux curl ca-certificates gnupg jq unzip openssl build-essential \
  python3 python3-venv python3-pip python3-dev libpq-dev \
  podman podman-compose uidmap slirp4netns fuse-overlayfs \
  unattended-upgrades

echo "== GitHub CLI (official apt repo)"
if ! command -v gh >/dev/null; then
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -q && apt-get install -y -q gh
fi

echo "== Node.js 24 (NodeSource), needed for Codex CLI and most frontend toolchains"
if ! command -v node >/dev/null || [[ "$(node -v)" != v24.* ]]; then
  curl -fsSL https://deb.nodesource.com/setup_24.x | bash -
  apt-get install -y -q nodejs
fi

echo "== 4 GB swap (a 4 GB server; builds and several agent sessions can spike)"
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo 'vm.swappiness=10' > /etc/sysctl.d/90-workshop-swap.conf && sysctl -q --system
fi

echo "== unattended security upgrades"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

echo "== agent user (no sudo: the agents cannot become root)"
if ! id "$WORKSHOP_USER" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "Agent workshop" "$WORKSHOP_USER"
fi
# Rootless podman needs subordinate id ranges; adduser normally creates them.
grep -q "^$WORKSHOP_USER:" /etc/subuid || usermod --add-subuids 100000-165535 "$WORKSHOP_USER"
grep -q "^$WORKSHOP_USER:" /etc/subgid || usermod --add-subgids 100000-165535 "$WORKSHOP_USER"
# Keep the user's systemd services (Remote Control, containers) running without a login.
loginctl enable-linger "$WORKSHOP_USER"

FHOME="$(getent passwd "$WORKSHOP_USER" | cut -d: -f6)"
install -d -m 700 -o "$WORKSHOP_USER" -g "$WORKSHOP_USER" "$FHOME/.ssh"
if [[ -f /root/.ssh/authorized_keys ]]; then
  # Same laptop key as root, for the first login. Add your phone's key later (runbook step 8).
  install -m 600 -o "$WORKSHOP_USER" -g "$WORKSHOP_USER" /root/.ssh/authorized_keys "$FHOME/.ssh/authorized_keys"
fi
rm -rf "$FHOME/agent-workshop"
cp -r "$HERE" "$FHOME/agent-workshop"
chown -R "$WORKSHOP_USER:$WORKSHOP_USER" "$FHOME/agent-workshop"

echo "== SSH: keys only"
cat > /etc/ssh/sshd_config.d/10-workshop.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
sshd -t && systemctl reload ssh

echo "== Tailscale"
if ! command -v tailscale >/dev/null; then
  curl -fsSL https://tailscale.com/install.sh | sh
fi
if ! tailscale status >/dev/null 2>&1; then
  echo
  echo ">>> Open the URL below on your laptop or phone and approve this machine."
  tailscale up --ssh --hostname "$TS_HOSTNAME"
fi

echo
echo "Done. Tailscale address of this server: $(tailscale ip -4 2>/dev/null || echo '?')"
echo "Next (runbook step 4), from your laptop:  ssh $WORKSHOP_USER@$TS_HOSTNAME"
echo "then:  bash ~/agent-workshop/02-agent-setup.sh"
