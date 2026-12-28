#!/usr/bin/env bash
# Self-hosted GitHub Actions runner for the PRIVATE repositories of one organization, or for one private repository.
#
# For one DEDICATED machine: a VPS, a VM or an unprivileged Proxmox LXC with Ubuntu 24.04 or AlmaLinux 9, x86_64.
# Never install it on a server that hosts anything else, or on a Proxmox host.
#
# Every job runs in a fresh container that is removed when the job ends. Known limits:
#   - A job can read the identity of its own worker, so only let people you trust push to these repositories.
#   - Jobs have no Docker: "services:", "container:" and "docker build" do not work here.
#
#   sudo bash install-runner.sh install --url https://github.com/YOUR-ORG [--label my-runner] [--workers 1] [--php "8.3 8.4"]
#   sudo ci-runner status | update | re-register <worker> | firewall | uninstall
#
# The registration token is typed at a prompt. It is never written to a file, an argument or a container's settings.
#
# Published by Computing ID (https://computing.id). MIT License, provided without any warranty.
set -Eeuo pipefail
umask 022

ETC=/etc/ci-runner
LIB=/opt/ci-runner
BIN=/usr/sbin/ci-runner   # sudo on AlmaLinux does not search /usr/local/sbin
IMAGE=ci-runner
NET=cir-           # prefix of the Docker network and bridge that each worker gets for itself (at most 15 characters)

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND" >&2' ERR

load_config() {
  URL="" LABEL="" MACHINE="" WORKERS="" PHP_VERSIONS="" MEMORY="" CPUS="" BLOCK_NETS=""
  [ ! -f "$ETC/config" ] || . "$ETC/config"
}

save_config() {
  cat > "$ETC/config.new" <<EOF
URL="$URL"
LABEL="$LABEL"
# Start of the runner names on GitHub.
MACHINE="$MACHINE"
WORKERS="$WORKERS"
# PHP versions preinstalled in the image. After a change: sudo ci-runner update
PHP_VERSIONS="$PHP_VERSIONS"
# Limits per worker. MEMORY is calculated again when you add workers.
MEMORY=$MEMORY
CPUS=$CPUS
# Public IPs of your other servers that jobs must not reach, separated by spaces. After a change: sudo ci-runner firewall
BLOCK_NETS="$BLOCK_NETS"
EOF
  mv "$ETC/config.new" "$ETC/config"   # a full disk must not leave half a config
}

worker_ok() { [[ "$1" =~ ^worker-[1-9]$ ]] || die "invalid worker name: $1"; }

# ---------------------------------------------------------------- GitHub address

check_url() {
  URL=${URL%/}; URL=${URL%.git}
  [[ "$URL" =~ ^https://github\.com/[A-Za-z0-9][A-Za-z0-9-]*(/[A-Za-z0-9._-]+)?$ ]] \
    || die "invalid address: '$URL'. Use https://github.com/YOUR-ORG or https://github.com/OWNER/REPOSITORY."
}

# Without a login, GitHub answers 200 for a public repository and 404 for a private one.
repo_code() { curl -sSL --retry 3 --max-time 30 -o /dev/null -w '%{http_code}' "https://api.github.com/repos/${URL#https://github.com/}"; }

# Anyone can open a pull request on a public repository and run code on this machine with it, so refuse one.
check_private() {
  local path=${URL#https://github.com/} out code
  command -v curl >/dev/null || die "install curl first."
  if [[ "$path" == */* ]]; then
    code=$(repo_code) || die "could not reach api.github.com."
    case "$code" in
      404) ;;
      200) die "$URL is a public repository. Strangers could run code on this machine through a pull request, so use GitHub's own runners for it." ;;
      *) die "could not check whether $URL is private (GitHub answered $code). Try again in an hour." ;;
    esac
  else
    out=$(curl -sSL --retry 3 --max-time 30 "https://api.github.com/users/$path") || die "could not reach api.github.com."
    if grep -qE '"type": *"User"' <<<"$out"; then
      die "$URL is a personal account, and GitHub only allows runners per repository there. Use https://github.com/$path/REPOSITORY."
    fi
    info "Keep 'Allow public repositories' switched off in the organization's settings: Actions > Runner groups > Default"
  fi
}

runners_page() {
  local path=${URL#https://github.com/}
  case "$path" in */*) echo "$URL/settings/actions/runners" ;; *) echo "https://github.com/organizations/$path/settings/actions/runners" ;; esac
}

# ---------------------------------------------------------------- host checks

LXC_HELP="Check on the Proxmox host, then restart the container with 'pct reboot <CTID>':
  1. The host is up to date: lxc-pve 6.0.5-2 or later on Proxmox VE 9, 6.0.0-2 or later on Proxmox VE 8 (pveversion -v | grep lxc-pve).
  2. The features are on: pct set <CTID> --features nesting=1,keyctl=1
Never fix this with a privileged container or 'lxc.apparmor.profile: unconfined'. Both weaken the barrier between jobs and the Proxmox host."

# In a privileged container, root is root on the Proxmox host, and jobs have root inside their containers.
check_lxc() {
  if awk '$2 == 0 {found = 1} END {exit !found}' /proc/self/uid_map; then
    die "this LXC is privileged, so its root user is root on the Proxmox host. Create an unprivileged one (pct create ... --unprivileged 1)."
  fi
}

# Docker can be running and still be unable to start containers in an LXC, so try one before building the image.
check_lxc_docker() {
  local out driver
  driver=$(docker info --format '{{.Driver}}')
  case "$driver" in overlay*) ;; *) die "Docker uses the storage driver '$driver' here, which is too slow and too large for this. Put the container's disk on LVM-thin, ext4 or ZFS 2.2 or later." ;; esac
  docker pull -q ubuntu:24.04 >/dev/null || die "could not download the Ubuntu image from Docker Hub."
  out=$(docker run --rm ubuntu:24.04 true 2>&1) || die "Docker cannot start containers in this LXC. It said:
$out
$LXC_HELP"
}

check_host() {
  [ "$(uname -m)" = x86_64 ] || die "only x86_64 is supported."
  . /etc/os-release
  case "$ID $VERSION_ID" in
    "ubuntu 24.04"|"almalinux 9"|"almalinux 9."*) OS=$ID ;;
    *) die "this script requires Ubuntu 24.04 or AlmaLinux 9, found ${PRETTY_NAME:-an unknown OS}." ;;
  esac
  [ ! -d /etc/pve ] || die "this is a Proxmox host. Create a dedicated VM or unprivileged LXC and run the script inside it."
  local d disk mem
  for d in /usr/local/cpanel /usr/local/lsws /usr/local/directadmin /usr/local/psa /usr/local/CyberCP /etc/virtualizor /usr/local/virtualizor /www/server/panel /usr/local/hestia; do
    [ ! -e "$d" ] || die "found $d. This server has another purpose; the runner needs a dedicated machine."
  done
  # Web and database servers. SSH and the local DNS resolver are fine.
  command -v ss >/dev/null || die "install the package iproute2 (Ubuntu) or iproute (AlmaLinux) first."
  d=$(ss -Hltn '( sport = :80 or sport = :443 or sport = :3306 or sport = :5432 or sport = :6379 )' | awk '{print $4}' | sort -u | xargs)
  [ -z "$d" ] || die "another service already listens on $d. This server has another purpose; the runner needs a dedicated machine."
  case "$(uname -n)" in localhost|localhost.*) die "set a hostname first, for example: sudo hostnamectl set-hostname gh-runner-1" ;; esac
  case "$(systemd-detect-virt --container || true)" in
    none) LXC="" ;;
    lxc) LXC=1; check_lxc ;;
    *) die "this container type is not supported. Use a VM or an unprivileged Proxmox LXC." ;;
  esac
  if [ "$OS" = almalinux ] && rpm -q podman-docker >/dev/null 2>&1; then die "podman-docker conflicts with Docker. Remove it first: sudo dnf remove podman-docker"; fi
  if command -v docker >/dev/null && docker ps -a --format '{{.Label "ci-runner"}}' 2>/dev/null | grep -cx '' >/dev/null; then
    die "other Docker containers exist on this host. The runner needs a dedicated machine."
  fi
  docker image inspect "$IMAGE:current" >/dev/null 2>&1 && return   # re-install
  mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  [ "$mem" -ge 1700 ] || die "only $mem MB of memory, at least 2 GB is required."
  disk=$(df --output=avail -BG /var/lib | tail -1 | tr -dc 0-9)
  [ "$disk" -ge 20 ] || die "only ${disk} GB of free disk space in /var/lib, at least 20 GB is required."
}

# The checks above cannot recognize every kind of server, so say what will change before changing it.
confirm_host() {
  local answer
  echo
  echo "This will change $(uname -n), which must be a machine that you use for nothing else:"
  echo "  - install Docker and turn on automatic system updates"
  [ -n "$LXC" ] || echo "  - restart the machine at night, between 04:00 and 05:00, when an update needs it"
  echo "  - run the jobs of $URL here"
  read -rp "Type 'yes' to continue: " answer; [ "$answer" = yes ] || die "cancelled, nothing was changed."
}

# A new machine is often still running its own updates, so wait for the package manager lock and retry.
pkg() {
  local i
  for i in 1 2 3 4 5 6; do
    if [ "$OS" = ubuntu ]; then apt-get -qq -o DPkg::Lock::Timeout=300 "$@" >/dev/null && return; else dnf -q "$@" >/dev/null && return; fi
    sleep 20
  done
  return 1
}

DOCKER_PACKAGES="docker-ce docker-ce-cli containerd.io docker-buildx-plugin"

# Docker and the kernel update automatically too, because they separate the jobs from this machine.
packages_ubuntu() {
  export DEBIAN_FRONTEND=noninteractive
  info "Installing base packages"
  pkg update
  pkg install -y ca-certificates curl jq iptables unattended-upgrades
  printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
  cat > /etc/apt/apt.conf.d/52ci-runner <<'EOF'
Unattended-Upgrade::Allowed-Origins { "Docker:${distro_codename}"; };
EOF
  # An LXC uses the kernel of the Proxmox host, so a reboot here would not activate a new one.
  [ -n "$LXC" ] || cat >> /etc/apt/apt.conf.d/52ci-runner <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF
  # Without this, library updates restart the workers in the middle of a job.
  install -d /etc/needrestart/conf.d
  echo '$nrconf{override_rc}{qr(^ci-runner)} = 0;' > /etc/needrestart/conf.d/ci-runner.conf
  command -v dockerd >/dev/null && return
  info "Installing Docker from its official repository"
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list
  pkg update
  pkg install -y $DOCKER_PACKAGES
}

packages_almalinux() {
  info "Installing base packages"
  # curl is not listed: AlmaLinux ships curl-minimal, which conflicts with the full package and is sufficient.
  pkg install -y ca-certificates dnf-automatic hostname iproute iptables-nft jq
  grep -q '^# Written by ci-runner' /etc/dnf/automatic.conf || cp /etc/dnf/automatic.conf /etc/dnf/automatic.conf.before-ci-runner
  cat > /etc/dnf/automatic.conf <<'EOF'
# Written by ci-runner
[commands]
upgrade_type = default
download_updates = yes
apply_updates = yes
reboot = when-needed

[emitters]
emit_via = stdio
EOF
  # An LXC uses the kernel of the Proxmox host, so a reboot here would not activate a new one.
  [ -z "$LXC" ] || sed -i 's/^reboot = .*/reboot = never/' /etc/dnf/automatic.conf
  install -d /etc/systemd/system/dnf-automatic-install.timer.d
  cat > /etc/systemd/system/dnf-automatic-install.timer.d/ci-runner.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 04:00
RandomizedDelaySec=30m
EOF
  systemctl daemon-reload
  systemctl enable --now dnf-automatic-install.timer >/dev/null 2>&1
  command -v dockerd >/dev/null && return
  info "Installing Docker from its official repository"
  cat > /etc/yum.repos.d/docker-ce.repo <<'EOF'
[docker-ce-stable]
name=Docker CE Stable
baseurl=https://download.docker.com/linux/centos/9/x86_64/stable
enabled=1
gpgcheck=1
gpgkey=https://download.docker.com/linux/centos/gpg
EOF
  pkg install -y $DOCKER_PACKAGES
}

install_packages() {
  "packages_$OS"
  systemctl enable --now docker >/dev/null 2>&1 || true   # the check below explains a failure
  if ! docker info >/dev/null; then
    [ -z "$LXC" ] || echo "$LXC_HELP" >&2
    die "Docker is not running. Check: journalctl -u docker"
  fi
  [ -z "$LXC" ] || check_lxc_docker
}

# ---------------------------------------------------------------- job container

write_files() {
  install -d -m 700 "$ETC" "$ETC/workers"
  install -d -m 755 "$LIB"
  cat > "$LIB/Dockerfile" <<'EOF'
FROM ubuntu:24.04
LABEL ci-runner-image=1
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
RUN apt-get update && apt-get install -y --no-install-recommends \
      autoconf automake build-essential ca-certificates curl file git gnupg jq \
      libatomic1 lsb-release openssh-client pkg-config procps python3 python3-pip python3-venv rsync \
      software-properties-common sqlite3 sudo tzdata unzip xz-utils zip zstd \
 && install -d -m 755 /etc/apt/keyrings \
 && rm -rf /var/lib/apt/lists/*

# Optional: PHP versions that are preinstalled to keep PHP jobs fast. If the PHP repository is down, the image
# still builds and setup-php installs PHP inside the job.
ARG PHP_VERSIONS
COPY php.sh /tmp/php.sh
RUN if [ -n "$PHP_VERSIONS" ]; then bash /tmp/php.sh $PHP_VERSIONS || { echo "PHP was not installed in the image"; rm -f /etc/apt/sources.list.d/php.list; }; fi; rm -rf /tmp/php.sh /var/lib/apt/lists/*

RUN useradd -m -u 1001 -s /bin/bash runner \
 && echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner && chmod 440 /etc/sudoers.d/runner \
 && install -d -o runner -g runner /opt/hostedtoolcache /home/runner/actions-runner

ARG RUNNER_VERSION
ARG RUNNER_SHA256
RUN cd /home/runner/actions-runner \
 && curl -fsSL -o /tmp/r.tgz "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
 && echo "${RUNNER_SHA256}  /tmp/r.tgz" | sha256sum -c - \
 && tar xzf /tmp/r.tgz && rm /tmp/r.tgz \
 && ./bin/installdependencies.sh && rm -rf /var/lib/apt/lists/* \
 && ln -s "$(ls -d "$PWD"/externals/node*/bin/node | grep -v alpine | sort -V | tail -1)" /usr/local/bin/node \
 && chown -R runner:runner /home/runner

COPY entrypoint.sh /usr/local/bin/entrypoint
ENTRYPOINT ["bash", "/usr/local/bin/entrypoint"]
EOF
  cat > "$LIB/php.sh" <<'EOF'
set -e
curl -fsSL https://packages.sury.org/php/apt.gpg -o /etc/apt/keyrings/sury-php.gpg
echo "deb [signed-by=/etc/apt/keyrings/sury-php.gpg] https://packages.sury.org/php/ noble main" > /etc/apt/sources.list.d/php.list
apt-get update
for v in "$@"; do
  pkgs=()
  for e in cgi cli common curl dev fpm intl json mbstring mysql opcache pgsql xml zip bcmath gd sqlite3; do
    if apt-cache show --no-all-versions "php$v-$e" 2>/dev/null | grep -q '^Architecture: amd64$'; then pkgs+=("php$v-$e"); fi
  done
  apt-get install -y --no-install-recommends "${pkgs[@]}"
done
apt-get install -y --no-install-recommends php-pear
EOF
  cat > "$LIB/entrypoint.sh" <<'EOF'
# Runs as root for setup only; the runner and the jobs run as the user "runner".
set -euo pipefail
R=/home/runner/actions-runner
IDENTITY=".runner .credentials .credentials_rsaparams"
as_runner() { setpriv --reuid=runner --regid=runner --init-groups env HOME=/home/runner USER=runner LOGNAME=runner "$@"; }
cd "$R"

case "${1:?}" in
  register)   # name, label; the token comes from standard input, because Docker stores environment variables on disk
    IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN; export ACTIONS_RUNNER_INPUT_TOKEN
    as_runner ./config.sh --unattended --url "$RUNNER_URL" --name "$2" --labels "$3" --work _work --replace --disableupdate
    for f in $IDENTITY; do install -m 600 "$f" "/identity/$f"; done ;;
  remove)
    IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN; export ACTIONS_RUNNER_INPUT_TOKEN
    for f in $IDENTITY; do install -o runner -g runner -m 600 "/identity/$f" "$f"; done
    as_runner ./config.sh remove ;;
  run)
    for f in $IDENTITY; do install -o runner -g runner -m 600 "/identity/$f" "$f"; done
    # The weekly rebuild updates PHP in the image, so setup-php does not need to update it in every job.
    ! ls /usr/bin/php[0-9]* >/dev/null 2>&1 || export update=false
    export AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache RUNNER_TOOL_CACHE=/opt/hostedtoolcache
    # Runner.Listener directly, not run.sh: a job could modify that script to loop in the same container.
    exec setpriv --reuid=runner --regid=runner --init-groups env HOME=/home/runner USER=runner LOGNAME=runner ./bin/Runner.Listener run --once ;;
  *) echo "unknown container command: $1" >&2; exit 64 ;;
esac
EOF
  cat > /etc/systemd/system/ci-runner-firewall.service <<EOF
[Unit]
Description=Restrict GitHub runner container networking
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN firewall
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target docker.service
EOF
  cat > /etc/systemd/system/ci-runner@.service <<EOF
[Unit]
Description=GitHub runner %i
After=docker.service ci-runner-firewall.service network-online.target
Wants=network-online.target
Requires=docker.service ci-runner-firewall.service
StartLimitIntervalSec=0

[Service]
Type=exec
ExecStartPre=-/usr/bin/docker rm -f -v ci-runner-%i
ExecStart=$BIN run %i
ExecStop=-/usr/bin/docker stop -t 60 ci-runner-%i
TimeoutStopSec=90
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target docker.service
EOF
  cat > /etc/systemd/system/ci-runner-update.service <<EOF
[Unit]
Description=Update the GitHub runner image
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN update
EOF
  cat > /etc/systemd/system/ci-runner-update.timer <<EOF
[Unit]
Description=Update the GitHub runner image weekly

[Timer]
OnCalendar=Sun 01:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

# ---------------------------------------------------------------- image

# Identifies what the image is made from, so that a newer version of this script rebuilds it.
build_id() { { cat "$LIB/Dockerfile" "$LIB/entrypoint.sh" "$LIB/php.sh"; echo "$PHP_VERSIONS"; } | sha256sum | cut -d' ' -f1; }

clean_images() {
  docker image rm "$IMAGE:new" >/dev/null 2>&1 || true   # left over from a failed build
  docker image prune -f --filter label=ci-runner-image >/dev/null
  docker builder prune -f >/dev/null
}

build_image() {
  local json version sha disk
  clean_images
  disk=$(df --output=avail -BG /var/lib | tail -1 | tr -dc 0-9)
  [ "$disk" -ge 8 ] || die "only ${disk} GB of free disk space in /var/lib, building the image needs 8 GB."
  json=$(curl -fsSL --retry 3 https://api.github.com/repos/actions/runner/releases/latest) || die "could not read the latest runner release from GitHub."
  version=$(jq -r '.tag_name | ltrimstr("v")' <<<"$json")
  sha=$(jq -r --arg n "actions-runner-linux-x64-$version.tar.gz" '.assets[] | select(.name == $n) | .digest // "" | ltrimstr("sha256:")' <<<"$json")
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected runner version: $version"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "GitHub published no checksum for runner $version, so it was not installed."
  info "Building the image for runner $version (this can take several minutes)"
  docker build --pull --no-cache -q -t "$IMAGE:new" \
    --build-arg RUNNER_VERSION="$version" --build-arg RUNNER_SHA256="$sha" --build-arg PHP_VERSIONS="$PHP_VERSIONS" "$LIB" >/dev/null
  [ "$(docker run --rm --entrypoint /home/runner/actions-runner/bin/Runner.Listener --user runner "$IMAGE:new" --version)" = "$version" ] \
    || die "the new image failed its check, the previous image stays in use."
  [ -z "$PHP_VERSIONS" ] || docker run --rm --entrypoint bash "$IMAGE:new" -c "for v in $PHP_VERSIONS; do command -v php\$v php-config\$v >/dev/null || exit 1; done" \
    || echo "WARNING: PHP is incomplete in the image. Jobs still run, but slower, because each job installs PHP itself."
  docker tag "$IMAGE:new" "$IMAGE:current"
  docker rmi "$IMAGE:new" >/dev/null
  echo "$version" > "$LIB/version"
  build_id > "$LIB/build"
}

cmd_update() {
  local w
  load_config
  exec 9>/run/ci-runner.lock; flock -n 9 || die "another update is already running."
  if [[ "${URL#https://github.com/}" == */* ]] && [ "$(repo_code || true)" = 200 ]; then   # checked again every week
    for w in $WORKERS; do systemctl disable --now "ci-runner@$w" >/dev/null 2>&1 || true; done
    die "$URL is public now, so strangers could run code on this machine. All workers were stopped. Make it private and run the install command again, or uninstall."
  fi
  build_image
  for w in $WORKERS; do
    # A busy worker picks up the new image by itself once its job ends.
    if docker exec "ci-runner-$w" pgrep -f Runner.Worker >/dev/null 2>&1; then info "$w is busy and will switch after its current job"; continue; fi
    systemctl restart "ci-runner@$w"
  done
  clean_images
  info "Done, runner version $(cat "$LIB/version")"
}

# ---------------------------------------------------------------- network

# Jobs may only reach the internet: not this machine, not private networks, not its neighbours and not BLOCK_NETS.
# 168.63.129.16 and 192.0.0.0/24 belong to the internal services of some clouds.
# Where you can, repeat these rules in a firewall outside of this machine.
ipv4_ok() {
  local a b c d m n='(0|[1-9][0-9]{0,2})'
  [[ "$1" =~ ^$n\.$n\.$n\.$n(/$n)?$ ]] || return 1
  IFS=./ read -r a b c d m <<<"$1"
  (( a <= 255 && b <= 255 && c <= 255 && d <= 255 && ${m:-32} <= 32 ))
}

cmd_firewall() {
  load_config
  local n lan w
  for n in $BLOCK_NETS; do ipv4_ok "$n" || die "invalid address in BLOCK_NETS ($ETC/config): $n"; done
  # One network per worker keeps the workers apart without br_netfilter, which an LXC cannot load.
  for w in $WORKERS; do
    docker network inspect "$NET$w" >/dev/null 2>&1 || docker network create -o com.docker.network.bridge.name="$NET$w" "$NET$w" >/dev/null
  done
  # Networks directly connected to this machine, such as the public IP block it lives in.
  lan=$(ip -4 -o route show scope link | awk '$1 ~ /^[0-9]/ && $3 !~ /^(docker0|br-|cir-)/ {print $1}')
  {   # replaces all rules in one step, so running jobs never see half of them
    echo '*filter'; echo ':CI-RUNNER - [0:0]'
    for n in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 168.63.129.16 192.0.0.0/24 $lan $BLOCK_NETS; do
      echo "-A CI-RUNNER -d $n -j REJECT"
    done
    echo COMMIT
  } | iptables-restore -w --noflush
  iptables -w -C DOCKER-USER -i "$NET+" -j CI-RUNNER 2>/dev/null || iptables -w -I DOCKER-USER -i "$NET+" -j CI-RUNNER
  iptables -w -C INPUT -i "$NET+" -j REJECT 2>/dev/null || iptables -w -I INPUT -i "$NET+" -j REJECT
  if [ -e /proc/net/if_inet6 ]; then   # the container network is IPv4 only
    for n in INPUT FORWARD; do ip6tables -w -C "$n" -i "$NET+" -j DROP 2>/dev/null || ip6tables -w -I "$n" -i "$NET+" -j DROP; done
  fi
}

# Another program can remove the rules after boot, so look before every job.
firewall_ok() {
  iptables -w -C DOCKER-USER -i "$NET+" -j CI-RUNNER 2>/dev/null && iptables -w -C INPUT -i "$NET+" -j REJECT 2>/dev/null \
    && iptables -w -C CI-RUNNER -d 169.254.0.0/16 -j REJECT 2>/dev/null
}

# ---------------------------------------------------------------- worker

cmd_run() {
  load_config; worker_ok "$1"
  firewall_ok || cmd_firewall
  exec docker run --rm --init --name "ci-runner-$1" --hostname "$1" --label ci-runner="$1" --log-driver none \
    --stop-signal SIGINT --network "$NET$1" --memory "$MEMORY" --cpus "$CPUS" --pids-limit 4096 \
    -v "$ETC/workers/$1:/identity:ro" --cap-drop NET_RAW "$IMAGE:current" run
}

ask_token() {
  echo
  echo "$1"
  read -rsp "Paste the token here (input is hidden), then press Enter: " TOKEN; echo
  [ -n "$TOKEN" ]
}

register() {
  local w=$1 dir="$ETC/workers/$1"
  info "Registering $MACHINE-$w with label $LABEL"
  rm -rf "$dir.tmp"; install -d -m 700 "$dir.tmp"
  docker run --rm -i -e RUNNER_URL="$URL" --log-driver none -v "$dir.tmp:/identity" "$IMAGE:current" \
    register "$MACHINE-$w" "$LABEL" <<<"$TOKEN" || die "registration was rejected. A token is valid for 1 hour; generate a new one and run this command again."
  [ -s "$dir.tmp/.credentials" ] || die "registration returned no credentials. Run 'sudo ci-runner update' to rebuild the image, then try again."
  rm -rf "$dir"; mv -T "$dir.tmp" "$dir"
}

token_help() { echo "Open $(runners_page)/new and copy only the token shown after --token."; }

# For a worker that was removed on GitHub, for example after it was offline for a long time.
cmd_reregister() {
  load_config; worker_ok "$1"
  [[ " $WORKERS " == *" $1 "* ]] || die "worker $1 is not installed here."
  ask_token "$(token_help)" || die "the token is empty."
  register "$1"
  unset TOKEN
  systemctl restart "ci-runner@$1"
  info "$1 is registered again"
}

cmd_install() {
  local url="" label="" count="" php="" i w list="" need="" mem new=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --url) url=${2:?} ;; --label) label=${2:?} ;; --workers) count=${2:?} ;; --php) php=${2:?} ;; *) die "unknown option: $1" ;;
    esac; shift 2
  done
  [ -f "$0" ] || die "download this script to a file first, then run: sudo bash install-runner.sh install ..."
  load_config
  if compgen -G "$ETC/workers/*/.credentials" >/dev/null; then   # already registered: a re-run can only add workers
    [ -z "$label" ] || [ "$label" = "$LABEL" ] || die "the label is already '$LABEL'. To change it, uninstall first."
    [ -z "$php" ] || [ "$php" = "$PHP_VERSIONS" ] || die "to change PHP, edit PHP_VERSIONS in $ETC/config, then run: sudo ci-runner update"
    [ -n "$count" ] || count=$(wc -w <<<"$WORKERS")
    [ "$count" = "$(wc -w <<<"$WORKERS")" ] || MEMORY=""   # share the memory again
    i=$URL; URL=${url:-$URL}; check_url
    [ "$URL" = "$i" ] || die "this machine already serves $i. To change it, uninstall first."
  else
    [ -n "$url" ] || read -rp "GitHub address of your organization or private repository: " url
    URL=$url LABEL=${label:-my-runner} PHP_VERSIONS=$php WORKERS="" MEMORY="" new=1
    # A few random characters keep a cloned machine from taking over the runners of the original.
    MACHINE="$(hostname -s | cut -c1-40)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
    check_url
  fi
  count=${count:-1}
  [[ "$LABEL" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "a label may only contain lowercase letters, digits and hyphens."
  [[ "$PHP_VERSIONS" =~ ^([5-9]\.[0-9]( [5-9]\.[0-9])*)?$ ]] || die "invalid PHP versions: '$PHP_VERSIONS'. Example: --php \"8.3 8.4\""
  [[ "$count" =~ ^[1-9]$ ]] || die "the number of workers must be between 1 and 9."
  for ((i=1; i<=count; i++)); do list+=" worker-$i"; done
  for w in $WORKERS; do
    [[ " $list " == *" $w "* ]] || die "worker $w is already installed. To reduce the number of workers, uninstall first."
  done
  check_host
  check_private
  if [ -z "$MEMORY" ]; then   # share the memory, keep 512 MB for the system
    mem=$(( ($(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo) - 512) / count ))
    [ "$mem" -ge 1000 ] || die "not enough memory for $count workers. Use fewer with --workers."
    [ "$mem" -le 4096 ] || mem=4096
    MEMORY=${mem}m
  fi
  [ -n "$CPUS" ] || { CPUS=$(nproc); [ "$CPUS" -le 2 ] || CPUS=2; }
  [ -z "$new" ] || confirm_host
  install_packages
  if [ "$(readlink -f "$0")" != "$BIN" ]; then install -m 755 "$0" "$BIN"; fi
  write_files
  [ -z "$new" ] || save_config
  if ! docker image inspect "$IMAGE:current" >/dev/null 2>&1 || [ "$(cat "$LIB/build" 2>/dev/null)" != "$(build_id)" ]; then build_image; fi
  for w in $list; do [ -f "$ETC/workers/$w/.credentials" ] || need+=" $w"; done
  if [ -n "$need" ]; then
    ask_token "$(token_help)" || die "the token is empty."
    for w in $need; do   # a worker counts as installed once GitHub has accepted it
      register "$w"
      [[ " $WORKERS " == *" $w "* ]] || WORKERS="${WORKERS:+$WORKERS }$w"
      save_config
    done
    unset TOKEN
  fi
  systemctl daemon-reload
  systemctl enable --now ci-runner-firewall.service >/dev/null 2>&1 || die "the network rules could not be set. Check: journalctl -u ci-runner-firewall"
  cmd_firewall   # not a unit restart, because that would also stop running jobs
  systemctl enable --now ci-runner-update.timer >/dev/null 2>&1
  for w in $list; do systemctl enable --now "ci-runner@$w" >/dev/null 2>&1; done
  sleep 5
  cmd_status
}

cmd_status() {
  load_config
  [ -n "$WORKERS" ] || die "not installed yet."
  local w s
  echo "Serves: $URL (runs-on: $LABEL)"
  echo "Runner version: $(cat "$LIB/version" 2>/dev/null || echo '?')"
  for w in $WORKERS; do
    if ! systemctl is-active -q "ci-runner@$w"; then s="DOWN, check: journalctl -u ci-runner@$w -n 50"
    elif docker exec "ci-runner-$w" pgrep -f Runner.Worker >/dev/null 2>&1; then s="running a job"
    elif docker exec "ci-runner-$w" pgrep -f Runner.Listener >/dev/null 2>&1; then s="ready"
    else s="starting. If this persists, check: journalctl -u ci-runner@$w -n 50 (if the runner was removed on GitHub: sudo ci-runner re-register $w)"; fi
    printf '%-10s %s\n' "$w" "$s"
  done
  firewall_ok || echo "WARNING: the network rules are missing, so running jobs can reach this machine and its network. Run: sudo ci-runner firewall"
  [ -n "$BLOCK_NETS" ] || echo "Tip: to keep jobs away from your other servers, set BLOCK_NETS in $ETC/config, then run: sudo ci-runner firewall"
  if systemctl is-failed -q ci-runner-update.service; then echo "WARNING: the weekly update failed, check: journalctl -u ci-runner-update"; fi
  df -h --output=avail /var/lib | tail -1 | xargs echo "Free disk space:"
}

cmd_uninstall() {
  load_config
  local w
  read -rp "Remove all workers from this machine? Type 'uninstall' to confirm: " w; [ "$w" = uninstall ] || die "cancelled."
  systemctl disable --now ci-runner-update.timer 2>/dev/null || true
  for w in $WORKERS; do systemctl disable --now "ci-runner@$w" 2>/dev/null || true; done
  if ask_token "Open $(runners_page), open any runner, choose Remove, and copy the token shown after --token. Leave it empty to remove the runners on GitHub yourself."; then
    for w in $(cd "$ETC/workers" && ls); do
      [ -f "$ETC/workers/$w/.credentials" ] || continue
      docker run --rm -i --log-driver none -v "$ETC/workers/$w:/identity:ro" "$IMAGE:current" remove <<<"$TOKEN" \
        || echo "WARNING: $w was not removed on GitHub, remove it on the Runners page."
    done
    unset TOKEN
  else
    echo "Also remove these runners on $(runners_page) (Remove, then Force remove)."
  fi
  systemctl disable --now ci-runner-firewall.service 2>/dev/null || true
  iptables -w -D DOCKER-USER -i "$NET+" -j CI-RUNNER 2>/dev/null || true
  iptables -w -D INPUT -i "$NET+" -j REJECT 2>/dev/null || true
  for w in INPUT FORWARD; do ip6tables -w -D "$w" -i "$NET+" -j DROP 2>/dev/null || true; done
  iptables -w -F CI-RUNNER 2>/dev/null || true; iptables -w -X CI-RUNNER 2>/dev/null || true
  for w in $WORKERS; do docker network rm "$NET$w" >/dev/null 2>&1 || true; done
  docker image rm "$IMAGE:current" >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/ci-runner@.service /etc/systemd/system/ci-runner-firewall.service \
        /etc/systemd/system/ci-runner-update.service /etc/systemd/system/ci-runner-update.timer \
        /etc/needrestart/conf.d/ci-runner.conf
  systemctl daemon-reload
  rm -rf /etc/ci-runner /opt/ci-runner
  rm -f /usr/sbin/ci-runner
  echo "The runner was removed from this machine. Docker and the automatic system updates stay in place, on a VM including the nightly reboots."
}

main() {
  [ "$(id -u)" = 0 ] || die "run this script with sudo."
  local c=${1:-}; [ $# -eq 0 ] || shift
  case "$c" in
    install) cmd_install "$@" ;;
    status) cmd_status ;;
    update) cmd_update ;;
    re-register) [ $# -gt 0 ] || die "worker name required, for example: ci-runner re-register worker-1"; cmd_reregister "$1" ;;
    uninstall) cmd_uninstall ;;
    firewall) cmd_firewall ;;
    run) cmd_run "${1:?}" ;;
    *) die "usage: install-runner.sh install --url https://github.com/YOUR-ORG [--label NAME] [--workers N] [--php \"8.3 8.4\"], then ci-runner status | update | re-register <worker> | firewall | uninstall" ;;
  esac
}
main "$@"
