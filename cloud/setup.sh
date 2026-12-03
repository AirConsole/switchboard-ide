#!/bin/bash
# What the cloud machine is, as a script rather than as an image.
#
# cloud-init drops this at /etc/switchboard/setup.sh and runs it once; the unit
# it installs runs it again on every boot. It is therefore idempotent
# throughout -- every step asks whether it has already been done. Re-running it
# by hand over ssh is the supported way to debug a machine, which is the whole
# reason the work is here and not in the cloud-config.
#
# Measured on a throwaway VM before any of this was written:
#   - Ubuntu 24.04's GCP image runs cloud-init from the `user-data` metadata
#     key. Debian's images do not ship cloud-init at all, which is why this
#     repository is developed on Debian and its machines run Ubuntu.
#   - Caddy 2.11.4 gets a Let's Encrypt certificate for a bare IP address under
#     the `shortlived` profile, over HTTP-01, on the first try. That profile is
#     not optional: Let's Encrypt issues IP certificates under no other.
#
# Two rules this file exists to keep:
#   - The boot disk holds nothing of the user's. /home is a LUKS volume whose
#     key is derived from the IDE password and never stored anywhere.
#   - Nothing listens on a public address except Caddy. Test services bind
#     loopback and Caddy fronts them, which is also what stops a service
#     reaching the internet without going through it.
set -euo pipefail

IDE_DIR=/opt/switchboard
DATA_DEV=${SWB_DATA_DEV:-/dev/disk/by-id/google-switchboard-data}
MAPPER=switchboard-data
IDE_PORT=7999
UNLOCK_PORT=7998
PORT_LO=8000
PORT_HI=8099
# Written by cloud-init from what `provision-gcp.sh` was told. A machine pinned to
# a branch is how this file gets tested before it is the one everybody boots.
#
# The file is absent on a machine somebody set up by hand, and that is fine:
# the defaults below are the public repository's own master.
if [ -f /etc/switchboard/env ]; then
  . /etc/switchboard/env
fi
REPO_URL=${SWB_REPO_URL:-https://github.com/AirConsole/switchboard-ide.git}
REPO_REF=${SWB_REPO_REF:-master}

# The person this machine is for. Named after them rather than after the
# program, because it is their shell, their files and their prompt -- `/opt`,
# `/etc/switchboard` and `switchboard.service` name the software, and keep that
# name. It arrives from provision-gcp.sh, which keeps it as a label on the data disk
# so a rebuilt machine is always the same person's. A machine built before there
# was a name, or by hand, is `switchboard`, which is what those always were.
SWB_USER=${SWB_USER:-switchboard}
# Pinned, because ownership on the encrypted volume is a *number*: a user who
# comes back with a different uid after `recreate` owns none of their own home.
# It used to be whatever useradd picked next -- 1001 on Ubuntu, because the
# image's own `ubuntu` holds 1000 -- which is luck, and a future image that adds
# an account would have spent it. Empty on the older machines, which keep
# useradd's choice rather than being moved under a volume that expects it.
SWB_UID=${SWB_UID:-}

log() { printf '[setup] %s\n' "$*"; }

# --- who this machine is, from the outside ----------------------------------
# GCP first, then the shape other providers use, then a public echo. The name
# in the certificate and the name the browser types are both this, so a wrong
# answer here is a machine that never gets a certificate.
public_ip() {
  curl -fsS --max-time 3 -H 'Metadata-Flavor: Google' \
    'http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip' 2>/dev/null && return 0
  curl -fsS --max-time 3 'http://169.254.169.254/latest/meta-data/public-ipv4' 2>/dev/null && return 0
  curl -fsS --max-time 3 'https://api.ipify.org' 2>/dev/null && return 0
  return 1
}

internal_ip() { hostname -I | awk '{print $1}'; }

IP=$(public_ip) || { log "no public IP; cannot configure TLS"; exit 1; }
INTERNAL_IP=$(internal_ip)
# A domain, if one was associated. The machine answers to both from then on:
# the address never stops working, which matters the day the DNS is wrong.
DOMAIN=${SWB_DOMAIN:-}
if [ -n "$DOMAIN" ]; then
  NAMES="$IP,$DOMAIN"
  log "public $IP (also $DOMAIN), internal $INTERNAL_IP"
else
  NAMES="$IP"
  log "public $IP, internal $INTERNAL_IP"
fi

# --- packages ---------------------------------------------------------------
apt_install() {
  local missing=()
  for p in "$@"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
  [ ${#missing[@]} -eq 0 ] && return 0
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

# Node's security fixes, as they ship, on a machine that may run for months.
# Setting a Node up once left every machine on the release it first booted
# with, through every security release since. Unattended-upgrades already patches Ubuntu's own packages daily; this adds
# NodeSource's, matched by site because its Release file names its origin
# ". nodistro" (measured with unattended-upgrade's own matcher). The repository
# is one major's, so this moves 26.x to the newest 26.x and never further --
# which is why the version below is a major and not a release: no number here
# has to be raised by hand when a fix ships.
cat > /etc/apt/apt.conf.d/52switchboard-nodesource <<'EOF'
Unattended-Upgrade::Origins-Pattern:: "site=deb.nodesource.com";
EOF

# Caddy too, for the same reason: it holds the public side of every port, and
# a machine set up by hand was found running a Caddy seven releases old.
# Its repository names itself "cloudsmith/caddy/stable", which matches this
# and nothing else cloudsmith hosts (measured with unattended-upgrade's own
# matcher).
cat > /etc/apt/apt.conf.d/52switchboard-caddy <<'EOF'
Unattended-Upgrade::Origins-Pattern:: "origin=cloudsmith/caddy/stable";
EOF

# Replacing /usr/bin/node does not patch what is running it: a process keeps
# the binary it started with, which /proc shows as "/usr/bin/node (deleted)"
# (measured by replacing a running node the way dpkg does, by rename). So after
# every dpkg run, the public unlock page is restarted if it is on the old one --
# it holds nothing, so at any hour. The IDE is not restarted here: it has
# people's sockets on it, and restarts itself once nobody is typing
# (`server/src/update.ts`). Written before Node is installed below, so the
# upgrade from 22 to 26 is followed by the same restart as a patch release.
mkdir -p /etc/switchboard
cat > /etc/switchboard/node-replaced.sh <<'EOF'
#!/bin/sh
pid=$(systemctl show -p MainPID --value switchboard-unlock.service 2>/dev/null)
[ "${pid:-0}" != 0 ] || exit 0
case "$(readlink "/proc/$pid/exe" 2>/dev/null)" in
  *" (deleted)") systemctl restart switchboard-unlock.service ;;
esac
exit 0
EOF
chmod 755 /etc/switchboard/node-replaced.sh
cat > /etc/apt/apt.conf.d/52switchboard-node-replaced <<'EOF'
DPkg::Post-Invoke { "/etc/switchboard/node-replaced.sh || true"; };
EOF

# needrestart restarts every service whose binary a package replaced, and on
# Ubuntu 24.04 it does so unattended -- the IDE included, with nobody asked and
# whoever is typing cut off. Measured on a throwaway VM moving 22 to 26: it
# restarted switchboard.service in the gap between NodeSource removing
# corepack and the line below putting it back, so `/usr/bin/pnpm start` failed
# with 203/EXEC and the IDE stayed down after setup said "done". Left alone,
# the IDE runs on the old binary until it restarts itself once nobody is
# typing (`watchNode` in server/src/update.ts), which is the rule for every
# restart here. The unlock page holds nothing and may be restarted any time.
mkdir -p /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/switchboard.conf <<'EOF'
$nrconf{override_rc}->{qr(^switchboard\.service$)} = 0;
EOF
# And should anything still stop it here, it is started again below.
IDE_WAS_ACTIVE=$(systemctl is-active switchboard.service 2>/dev/null || true)

# Node 26, the LTS line until April 2029. A machine on an older major is moved
# to it here: a check that only installed a missing Node left every machine on
# the major it first booted with. Patch releases within 26 are unattended-
# upgrades' job, above.
node_major() {
  local v
  v=$(node -v 2>/dev/null | sed 's/^v//; s/\..*//')
  case "$v" in ''|*[!0-9]*) echo 0 ;; *) echo "$v" ;; esac
}
if [ "$(node_major)" -lt 26 ]; then
  log "installing node 26"
  # A machine that already has a Node finishes booting when this fails and tries
  # again at the next boot; one without cannot run the IDE, so it stops here.
  if ! { curl -fsSL https://deb.nodesource.com/setup_26.x | bash - &&
         DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs; }; then
    hash -r
    command -v node >/dev/null || exit 1
    log "node upgrade failed; trying again at the next boot"
  fi
  hash -r # paths cached from the package just replaced, such as corepack's
fi
# Node 25 and newer no longer bundle corepack: a machine moved to 26 lost it, and
# with it the pnpm that the IDE unit and `pnpm pull` run.
command -v corepack >/dev/null || npm install -g corepack ||
  log "corepack install failed; pnpm is missing until the next boot"
corepack enable pnpm >/dev/null 2>&1 || true
if [ "$IDE_WAS_ACTIVE" = active ] && ! systemctl is-active --quiet switchboard.service; then
  log "the IDE stopped while node was replaced; starting it again"
  systemctl start switchboard.service || log "the IDE did not start; see journalctl -u switchboard"
fi

if ! command -v caddy >/dev/null; then
  log "installing caddy"
  curl -1fsSL 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
    | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1fsSL 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
    > /etc/apt/sources.list.d/caddy-stable.list
  apt-get update
  apt_install caddy
fi

if ! command -v gh >/dev/null; then
  log "installing gh"
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update
  apt_install gh
fi

if ! command -v docker >/dev/null; then
  log "installing docker"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# A published port must not escape the machine. Docker installs its own iptables
# rules, so `-p 8042:80` would otherwise be reachable from the internet directly
# -- past Caddy, and past the rule that a test service is only public because
# Caddy chose to front it. `ip` makes `-p` mean loopback, like everything else.
mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ] || ! grep -q '"ip"' /etc/docker/daemon.json; then
  printf '{\n  "ip": "127.0.0.1",\n  "data-root": "/home/%s/.docker-data"\n}\n' "$SWB_USER" > /etc/docker/daemon.json
  systemctl restart docker 2>/dev/null || true
fi
# Docker's data root is on the encrypted volume, so it must wait for it.
mkdir -p /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/10-switchboard.conf <<'EOF'
[Unit]
RequiresMountsFor=/home
EOF

# --- Caddy -------------------------------------------------------------------
# `default_sni` is load-bearing and looks like a nicety. A browser sends no SNI
# for a bare IP address -- the TLS RFC forbids it -- so without this Caddy finds
# no matching site and answers the handshake with an internal error. Measured on
# the spike: the certificate was obtained fine and *every* connection failed.
#
# The IDE is one site; each test port is its own, bound to the internal address
# so a service can hold the same port number on loopback. Pre-binding all of
# them is what makes a port work the moment something listens, and it is also
# what stops a service publishing itself: 0.0.0.0 is already taken.
render_caddyfile() {
  # A site block takes several addresses separated by commas, and one
  # certificate covers them all -- which is why the domain costs nothing here
  # beyond the name itself.
  SITE_ALSO=""
  HTTP_ALSO=""
  PORT_ALSO=""
  if [ -n "$DOMAIN" ]; then
    SITE_ALSO=", https://$DOMAIN"
    HTTP_ALSO=", http://$DOMAIN"
  fi
  cat <<EOF
{
  default_sni $IP
  # Declared once, globally, and not per site. Every site here is the same
  # hostname -- the machine's IP, on 101 ports -- and a tls block in each of
  # them is 101 automation policies for one name, which Caddy refuses outright:
  # "hostname appears in more than one automation policy". Measured: the
  # machine came up with no web server at all.
  #
  # The profile is not a preference: Let's Encrypt issues certificates for an
  # IP address under shortlived and under no other. They last six days, which
  # is why nothing here has a renewal cron -- Caddy does it.
  #
  # (No backticks anywhere in this heredoc. It is unquoted, so $IP expands --
  #  and so would a backtick, as a command, while rendering the config.)
  cert_issuer acme {
    profile shortlived
  }
}

https://$IP$SITE_ALSO {
  # While /home is locked the IDE is not running, so the unlock page answers
  # instead. It is a fallback rather than a route, so that unlocking needs no
  # separate URL to remember.
  reverse_proxy 127.0.0.1:$IDE_PORT
  handle_errors {
    @down expression {err.status_code} == 502
    handle @down {
      reverse_proxy 127.0.0.1:$UNLOCK_PORT
    }
  }
}

http://$IP$HTTP_ALSO {
  redir https://{host}{uri} permanent
}
EOF
  local port
  for ((port = PORT_LO; port <= PORT_HI; port++)); do
    if [ -n "$DOMAIN" ]; then PORT_ALSO=", https://$DOMAIN:$port"; fi
    cat <<EOF

https://$IP:$port$PORT_ALSO {
  bind $INTERNAL_IP
  reverse_proxy 127.0.0.1:$port
}
EOF
  done
} # end render_caddyfile

render_caddyfile > /etc/caddy/Caddyfile.new
if ! cmp -s /etc/caddy/Caddyfile.new /etc/caddy/Caddyfile; then
  mv /etc/caddy/Caddyfile.new /etc/caddy/Caddyfile
  systemctl reload caddy || systemctl restart caddy
else
  rm -f /etc/caddy/Caddyfile.new
fi

# --- hardening --------------------------------------------------------------
# Password SSH and root SSH are off: the only way in is the IAP tunnel with a
# key, and the only way to the data is the IDE password.
sed -i 's/^#\?PasswordAuthentication .*/PasswordAuthentication no/; s/^#\?PermitRootLogin .*/PermitRootLogin no/' /etc/ssh/sshd_config
systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
dpkg-reconfigure -f noninteractive unattended-upgrades >/dev/null 2>&1 || true

# Swap is zram -- compressed, in RAM. A swapfile on the boot disk would put
# pages of the decrypted volume in the clear on the one disk that is not
# encrypted, which is the whole thing this machine is arranged to avoid.
if ! systemctl is-enabled systemd-zram-setup@zram0.service >/dev/null 2>&1; then
  apt_install systemd-zram-generator
  printf '[zram0]\nzram-size = ram / 2\n' > /etc/systemd/zram-generator.conf
  systemctl daemon-reload
  systemctl start systemd-zram-setup@zram0.service 2>/dev/null || true
fi

# --- the user ---------------------------------------------------------------
# Passwordless sudo, because this is a dev machine and agents install things.
# It costs little: anyone past the IDE password is already this user, and this
# user owns the repos, the Claude credentials and the gh token. The VM holds no
# cloud credentials, and the firewall is enforced outside it.
if ! id "$SWB_USER" >/dev/null 2>&1; then
  if [ -n "$SWB_UID" ]; then
    groupadd -g "$SWB_UID" "$SWB_USER"
    useradd -m -u "$SWB_UID" -g "$SWB_UID" -s /bin/bash "$SWB_USER"
  else
    useradd -m -s /bin/bash "$SWB_USER"
  fi
elif [ -n "$SWB_UID" ] && [ "$(id -u "$SWB_USER")" != "$SWB_UID" ]; then
  # An account by that name the image already had. Taking it over would hand
  # the person's files to whatever it was for; stop and say so instead.
  log "refusing: $SWB_USER already exists here with uid $(id -u "$SWB_USER"), not $SWB_UID"
  exit 1
fi
if [ "${SWB_NO_SUDO:-0}" = 1 ]; then
  rm -f /etc/sudoers.d/switchboard
else
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$SWB_USER" > /etc/sudoers.d/switchboard
  chmod 0440 /etc/sudoers.d/switchboard
fi
usermod -aG docker "$SWB_USER" 2>/dev/null || true

# --- the IDE, on the boot disk ----------------------------------------------
# In the clear on purpose: it has to be able to run in order to ask for the
# password that decrypts everything else.
# The build happens before there is a /home: the volume that becomes it is
# still shut, and it is the IDE being built here that will ask for the password
# to open it. So the build gets a home of its own on the boot disk. Measured --
# without it corepack fails with EACCES on the user's not-yet-existing cache,
# and the machine comes up with no IDE.
BUILD_HOME=/var/lib/switchboard
install -d -o "$SWB_USER" -g "$SWB_USER" "$BUILD_HOME"
as_swb() { sudo -u "$SWB_USER" env HOME="$BUILD_HOME" PATH=/usr/local/bin:/usr/bin:/bin "$@"; }

# Cloning and building are separate questions, because a machine interrupted
# during the build -- a reboot, a dropped ssh session -- has a checkout and no
# `dist`. Keyed on the checkout alone, every later boot skipped the build and
# the machine stayed broken with no sign of why. Measured: exactly that, on the
# first machine built with this script.
if [ ! -d "$IDE_DIR/.git" ]; then
  log "cloning the IDE into $IDE_DIR"
  mkdir -p "$IDE_DIR"
  chown "$SWB_USER:$SWB_USER" "$IDE_DIR"
  as_swb git clone --branch "$REPO_REF" "$REPO_URL" "$IDE_DIR"
fi
if [ ! -f "$IDE_DIR/server/dist/index.js" ] || [ ! -f "$IDE_DIR/web/dist/index.html" ]; then
  # Fast, and worth saying so because the first version of this line promised
  # several minutes: node-pty ships prebuilt binaries, so nothing is compiled
  # here. Measured at 40 seconds for install and build together.
  log "building the IDE"
  as_swb bash -c "cd $IDE_DIR && pnpm install && pnpm build"
fi
# A new Node major can leave node-pty unloadable. Every boot rather than only the
# one that upgraded, which may have stopped before reaching this line; it is a
# load check that rebuilds only when the load fails.
if [ -d "$IDE_DIR/node_modules" ]; then
  as_swb bash -c "cd $IDE_DIR && pnpm ensure-native" || log "node-pty does not load; the IDE will not start"
fi

if ! command -v claude >/dev/null; then
  log "installing the claude CLI"
  npm install -g @anthropic-ai/claude-code >/dev/null 2>&1 || log "claude install failed; terminals work, agents do not"
fi

# --- what runs later needs to know the machine's name ------------------------
mkdir -p /etc/switchboard
printf '%s\n' "$IP" > /etc/switchboard/public-ip

# Every explicitly installed package, recorded on the *encrypted volume* so a
# rebuilt boot disk can replay it.
#
# The capture runs a few seconds *after* apt, not inside it: apt-mark needs the
# dpkg lock, which apt is holding for as long as its own hook runs, so a hook
# that calls it directly fails every time -- silently, in the version of this
# that shipped first. A transient unit outlives apt and gets the lock.
cat > /etc/switchboard/record-packages.sh <<'EOF'
#!/bin/sh
# What an agent has installed, so `provision-gcp.sh recreate` can put it back.
set -eu
mountpoint -q /home || exit 0
[ -f /etc/switchboard/env ] && . /etc/switchboard/env
U=${SWB_USER:-switchboard}
DIR=/home/$U/.switchboard
install -d -o "$U" -g "$U" "$DIR"
# A tmp file of its own per run: two captures can overlap -- apt installing
# several things in a row schedules several -- and with one shared name the
# second run moves the first one's file out from under it and fails.
TMP=$(mktemp "$DIR/packages.XXXXXX")
apt-mark showmanual > "$TMP"
chown "$U:$U" "$TMP"
mv "$TMP" "$DIR/packages"
EOF
chmod 0755 /etc/switchboard/record-packages.sh

cat > /etc/apt/apt.conf.d/99switchboard-packages <<'EOF'
DPkg::Post-Invoke { "systemd-run --quiet --on-active=5s --unit=switchboard-record-packages /etc/switchboard/record-packages.sh >/dev/null 2>&1 || true"; };
EOF

# The unlock service and the post-unlock steps are the checkout's, so
# `pnpm pull` updates them like anything else.
if [ -f "$IDE_DIR/cloud/unlocked.sh" ]; then
  install -m 0755 "$IDE_DIR/cloud/unlocked.sh" /etc/switchboard/unlocked.sh
fi
# And so is this file: a machine that has pulled a newer definition uses it on
# the next boot. Copied rather than re-executed -- a setup script that reruns
# itself mid-run is a loop waiting for a bad merge.
if [ -f "$IDE_DIR/cloud/setup.sh" ] && ! cmp -s "$IDE_DIR/cloud/setup.sh" /etc/switchboard/setup.sh; then
  install -m 0755 "$IDE_DIR/cloud/setup.sh" /etc/switchboard/setup.sh
fi

# --- units ------------------------------------------------------------------
cat > /etc/systemd/system/switchboard-setup.service <<EOF
[Unit]
Description=Configure the Switchboard machine
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/etc/switchboard/setup.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/switchboard-unlock.service <<EOF
[Unit]
Description=Unlock the Switchboard data volume
After=network.target

[Service]
ExecStart=/usr/bin/node $IDE_DIR/cloud/unlock/server.js
Restart=always
RestartSec=2
Environment=SWB_UNLOCK_PORT=$UNLOCK_PORT
Environment=SWB_DATA_DEV=$DATA_DEV
Environment=SWB_MAPPER=$MAPPER

[Install]
WantedBy=multi-user.target
EOF

# `pnpm start` detaches and `pnpm stop` stops it, so this is oneshot rather
# than a supervised process: swb goes on owning the process, exactly as on a
# laptop, and `pnpm pull` keeps working. The explicit PATH is the reason
# systemd was avoidable before -- without it the unit cannot find `claude`, and
# terminals work while agents do not.
cat > /etc/systemd/system/switchboard.service <<EOF
[Unit]
Description=Switchboard IDE
After=network.target
RequiresMountsFor=/home

[Service]
Type=oneshot
RemainAfterExit=yes
User=$SWB_USER
WorkingDirectory=$IDE_DIR
Environment=PATH=/home/$SWB_USER/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=HOME=/home/$SWB_USER
ExecStart=/usr/bin/pnpm start --host $NAMES
ExecStop=/usr/bin/pnpm stop
EOF

# Everything that needs the volume open. Started by the unlock service once the
# mount is there, never enabled -- at boot there is nothing to run it on.
cat > /etc/systemd/system/switchboard-unlocked.service <<EOF
[Unit]
Description=Switchboard: what can only be done once /home is open
RequiresMountsFor=/home

[Service]
Type=oneshot
ExecStart=/etc/switchboard/unlocked.sh
EOF

systemctl daemon-reload
# Enabled, not started: this script *is* that unit, so `--now` starts a second
# copy of itself doing the same work concurrently -- and when the first copy is
# an ssh session that then ends, the unit goes down with it, leaving a machine
# half built and nothing saying so. The unit is for the next boot.
systemctl enable switchboard-setup.service >/dev/null 2>&1 || true
systemctl enable --now switchboard-unlock.service

log "done"
