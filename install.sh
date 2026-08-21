#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_VERSION="1.0.0"
INSTALL_DIR="/opt/neko"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
ENV_FILE="${INSTALL_DIR}/.env"
STATE_FILE="${INSTALL_DIR}/state.env"
MARKER_FILE="${INSTALL_DIR}/.oneclick-managed"
ACTION="${1:-install}"

log() {
  printf '[neko-oneclick] %s\n' "$*"
}

warn() {
  printf '[neko-oneclick] WARNING: %s\n' "$*" >&2
}

die() {
  printf '[neko-oneclick] ERROR: %s\n' "$*" >&2
  exit 1
}

on_error() {
  local exit_code=$?
  printf '[neko-oneclick] Failed with exit code %s at line %s.\n' "$exit_code" "${BASH_LINENO[0]:-unknown}" >&2
  exit "$exit_code"
}
trap on_error ERR

usage() {
  cat <<'EOF'
Usage: install.sh [install|update|status|credentials|reset-passwords|uninstall]

Environment overrides:
  NEKO_HTTP_PORT=18080
  NEKO_WEBRTC_START=56000
  NEKO_WEBRTC_END=56100
  NEKO_SCREEN=1280x1024@20
  NEKO_IMAGE=ghcr.io/m1k1o/neko/firefox:latest
  NEKO_MEMORY_LIMIT=2500m
  NEKO_MEMORY_RESERVATION=1g
  NEKO_SHM_SIZE=1g
  NEKO_CPU_LIMIT=2.0
  NEKO_PUBLIC_IP=203.0.113.10
  NEKO_NAT1TO1=auto        # auto, off, or an IPv4 address
  NEKO_ADOPT_EXISTING=1    # adopt an existing /opt/neko deployment
  NEKO_ALLOW_LOW_MEMORY=1  # allow hosts below 1.75 GiB RAM
  NEKO_REMOVE_IMAGE=1      # remove the Neko image during uninstall
EOF
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run this script as root or with sudo."
}

is_ipv4() {
  local ip="$1"
  local part
  local -a parts

  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a parts <<< "$ip"
  for part in "${parts[@]}"; do
    (( part >= 0 && part <= 255 )) || return 1
  done
}

validate_number() {
  local name="$1"
  local value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$name must be an integer, got: $value"
}

validate_settings() {
  validate_number "NEKO_HTTP_PORT" "$HTTP_PORT"
  validate_number "NEKO_WEBRTC_START" "$WEBRTC_START"
  validate_number "NEKO_WEBRTC_END" "$WEBRTC_END"
  (( HTTP_PORT >= 1 && HTTP_PORT <= 65535 )) || die "NEKO_HTTP_PORT is out of range."
  (( WEBRTC_START >= 1 && WEBRTC_START <= 65535 )) || die "NEKO_WEBRTC_START is out of range."
  (( WEBRTC_END >= WEBRTC_START && WEBRTC_END <= 65535 )) || die "Invalid WebRTC port range."
  [[ "$SCREEN" =~ ^[0-9]+x[0-9]+@[0-9]+$ ]] || die "NEKO_SCREEN must look like 1280x1024@20."
  [[ "$MEMORY_LIMIT" =~ ^[0-9]+([.][0-9]+)?[bkmgBKMG]?$ ]] || die "Invalid NEKO_MEMORY_LIMIT."
  [[ "$MEMORY_RESERVATION" =~ ^[0-9]+([.][0-9]+)?[bkmgBKMG]?$ ]] || die "Invalid NEKO_MEMORY_RESERVATION."
  [[ "$SHM_SIZE" =~ ^[0-9]+([.][0-9]+)?[bkmgBKMG]?$ ]] || die "Invalid NEKO_SHM_SIZE."
  [[ "$CPU_LIMIT" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "Invalid NEKO_CPU_LIMIT."
  [[ "$IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "Invalid NEKO_IMAGE."
}

apt_install() {
  command -v apt-get >/dev/null 2>&1 || die "Automatic dependency installation currently supports Debian/Ubuntu only."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y "$@"
}

ensure_base_dependencies() {
  local -a packages=()

  command -v curl >/dev/null 2>&1 || packages+=(curl)
  command -v openssl >/dev/null 2>&1 || packages+=(openssl)
  command -v ip >/dev/null 2>&1 || packages+=(iproute2)
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)

  if (( ${#packages[@]} > 0 )); then
    log "Installing base dependencies: ${packages[*]}"
    apt_install "${packages[@]}"
  fi
}

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    log "Docker is not installed; installing it with Docker's official convenience script."
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker
  elif command -v service >/dev/null 2>&1; then
    service docker start
  fi

  docker info >/dev/null 2>&1 || die "Docker daemon is not available."

  if ! docker compose version >/dev/null 2>&1; then
    log "Docker Compose plugin is missing; installing it."
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update
      apt-get install -y docker-compose-plugin || apt-get install -y docker-compose-v2
    else
      die "Docker Compose v2 is required."
    fi
  fi

  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required."
}

detect_public_ip() {
  local candidate="${NEKO_PUBLIC_IP:-}"

  if [[ -z "$candidate" ]]; then
    candidate="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  fi
  if [[ -z "$candidate" ]]; then
    candidate="$(curl -4 -fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true)"
  fi

  is_ipv4 "$candidate" || die "Could not detect a valid public IPv4 address. Set NEKO_PUBLIC_IP manually."
  PUBLIC_IP="$candidate"
}

choose_resource_defaults() {
  local total_mb
  local cpu_count

  total_mb=$(( $(awk '/MemTotal:/ {print $2}' /proc/meminfo) / 1024 ))
  cpu_count="$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)"

  if (( total_mb < 1792 )) && [[ "${NEKO_ALLOW_LOW_MEMORY:-0}" != "1" ]]; then
    die "At least 1.75 GiB RAM is required by this installer; 4 GiB is recommended."
  fi

  if (( total_mb >= 7168 )); then
    DEFAULT_MEMORY_LIMIT="4g"
    DEFAULT_MEMORY_RESERVATION="2g"
    DEFAULT_SHM_SIZE="2g"
  elif (( total_mb >= 3400 )); then
    DEFAULT_MEMORY_LIMIT="2500m"
    DEFAULT_MEMORY_RESERVATION="1g"
    DEFAULT_SHM_SIZE="1g"
  else
    DEFAULT_MEMORY_LIMIT="1200m"
    DEFAULT_MEMORY_RESERVATION="512m"
    DEFAULT_SHM_SIZE="512m"
  fi

  if (( cpu_count >= 2 )); then
    DEFAULT_CPU_LIMIT="2.0"
  else
    DEFAULT_CPU_LIMIT="1.0"
  fi
}

load_previous_state() {
  STATE_HTTP_PORT=""
  STATE_WEBRTC_START=""
  STATE_WEBRTC_END=""
  STATE_IMAGE=""
  STATE_PUBLIC_IP=""
  STATE_NAT1TO1=""
  STATE_UFW_HTTP_ADDED="0"
  STATE_UFW_WEBRTC_ADDED="0"

  if [[ -f "$STATE_FILE" ]]; then
    # The state file is root-owned and mode 600.
    source "$STATE_FILE"
  fi
}

choose_settings() {
  load_previous_state
  choose_resource_defaults

  HTTP_PORT="${NEKO_HTTP_PORT:-${STATE_HTTP_PORT:-18080}}"
  WEBRTC_START="${NEKO_WEBRTC_START:-${STATE_WEBRTC_START:-56000}}"
  WEBRTC_END="${NEKO_WEBRTC_END:-${STATE_WEBRTC_END:-56100}}"
  SCREEN="${NEKO_SCREEN:-1280x1024@20}"
  IMAGE="${NEKO_IMAGE:-${STATE_IMAGE:-ghcr.io/m1k1o/neko/firefox:latest}}"
  MEMORY_LIMIT="${NEKO_MEMORY_LIMIT:-$DEFAULT_MEMORY_LIMIT}"
  MEMORY_RESERVATION="${NEKO_MEMORY_RESERVATION:-$DEFAULT_MEMORY_RESERVATION}"
  SHM_SIZE="${NEKO_SHM_SIZE:-$DEFAULT_SHM_SIZE}"
  CPU_LIMIT="${NEKO_CPU_LIMIT:-$DEFAULT_CPU_LIMIT}"
  NAT_MODE="${NEKO_NAT1TO1:-auto}"
  validate_settings
}

prepare_install_directory() {
  if docker inspect neko >/dev/null 2>&1 && [[ ! -f "$MARKER_FILE" ]] \
      && [[ "${NEKO_ADOPT_EXISTING:-0}" != "1" ]]; then
    die "A container named neko already exists and is not managed by this script. Set NEKO_ADOPT_EXISTING=1 to adopt it intentionally."
  fi

  if [[ -d "$INSTALL_DIR" && ! -f "$MARKER_FILE" ]]; then
    if [[ "${NEKO_ADOPT_EXISTING:-0}" != "1" ]]; then
      die "$INSTALL_DIR already exists and is not managed by this script. Set NEKO_ADOPT_EXISTING=1 to adopt it intentionally."
    fi
    [[ -f "$ENV_FILE" && -f "$COMPOSE_FILE" ]] || die "Existing deployment is missing .env or docker-compose.yml."
    grep -q '^NEKO_USER_PASSWORD=' "$ENV_FILE" || die "Existing .env has no user password."
    grep -q '^NEKO_ADMIN_PASSWORD=' "$ENV_FILE" || die "Existing .env has no admin password."
    log "Adopting existing deployment in $INSTALL_DIR."
  fi

  install -d -m 700 "$INSTALL_DIR"
  : > "$MARKER_FILE"
  chmod 600 "$MARKER_FILE"

  if [[ ! -f "$ENV_FILE" ]]; then
    umask 077
    printf 'NEKO_USER_PASSWORD=%s\nNEKO_ADMIN_PASSWORD=%s\n' \
      "$(openssl rand -hex 18)" "$(openssl rand -hex 18)" > "$ENV_FILE"
  fi
  chmod 600 "$ENV_FILE"
}

resolve_nat_setting() {
  local direct_public_ip="0"

  if ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$PUBLIC_IP"; then
    direct_public_ip="1"
  fi

  case "$NAT_MODE" in
    auto)
      if [[ "$direct_public_ip" == "1" ]]; then
        NAT1TO1=""
      else
        NAT1TO1="$PUBLIC_IP"
      fi
      ;;
    off|none|"")
      NAT1TO1=""
      ;;
    *)
      is_ipv4 "$NAT_MODE" || die "NEKO_NAT1TO1 must be auto, off, or a valid IPv4 address."
      NAT1TO1="$NAT_MODE"
      ;;
  esac
}

write_compose_file() {
  local nat_line=""

  if [[ -n "$NAT1TO1" ]]; then
    nat_line="      NEKO_WEBRTC_NAT1TO1: \"${NAT1TO1}\""
  fi

  cat > "$COMPOSE_FILE" <<EOF
services:
  neko:
    image: "${IMAGE}"
    container_name: neko
    restart: unless-stopped
    cpus: "${CPU_LIMIT}"
    mem_limit: "${MEMORY_LIMIT}"
    mem_reservation: "${MEMORY_RESERVATION}"
    pids_limit: 512
    shm_size: "${SHM_SIZE}"
    ports:
      - "${HTTP_PORT}:8080"
      - "${WEBRTC_START}-${WEBRTC_END}:${WEBRTC_START}-${WEBRTC_END}/udp"
    environment:
      NEKO_DESKTOP_SCREEN: "${SCREEN}"
      NEKO_WEBRTC_EPR: "${WEBRTC_START}-${WEBRTC_END}"
      NEKO_MEMBER_MULTIUSER_USER_PASSWORD: "\${NEKO_USER_PASSWORD}"
      NEKO_MEMBER_MULTIUSER_ADMIN_PASSWORD: "\${NEKO_ADMIN_PASSWORD}"
${nat_line}
    labels:
      io.github.neko-oneclick.managed: "true"
      com.centurylinklabs.watchtower.enable: "false"
EOF
  chmod 600 "$COMPOSE_FILE"
}

ufw_is_active() {
  command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

ufw_http_rule_exists() {
  ufw status 2>/dev/null | grep -qE "^${HTTP_PORT}/tcp[[:space:]]+ALLOW"
}

ufw_webrtc_rule_exists() {
  ufw status 2>/dev/null | grep -qE "^${WEBRTC_START}:${WEBRTC_END}/udp[[:space:]]+ALLOW"
}

remove_previous_script_firewall_rules() {
  if ! ufw_is_active; then
    return
  fi

  if [[ "${STATE_UFW_HTTP_ADDED:-0}" == "1" && -n "${STATE_HTTP_PORT:-}" && "$STATE_HTTP_PORT" != "$HTTP_PORT" ]]; then
    ufw --force delete allow "${STATE_HTTP_PORT}/tcp" >/dev/null || true
  fi
  if [[ "${STATE_UFW_WEBRTC_ADDED:-0}" == "1" && -n "${STATE_WEBRTC_START:-}" && -n "${STATE_WEBRTC_END:-}" ]] \
      && [[ "$STATE_WEBRTC_START" != "$WEBRTC_START" || "$STATE_WEBRTC_END" != "$WEBRTC_END" ]]; then
    ufw --force delete allow "${STATE_WEBRTC_START}:${STATE_WEBRTC_END}/udp" >/dev/null || true
  fi
}

configure_firewall() {
  UFW_HTTP_ADDED="0"
  UFW_WEBRTC_ADDED="0"

  if ! ufw_is_active; then
    log "UFW is not active; no host firewall rules were changed."
    return
  fi

  remove_previous_script_firewall_rules

  if ufw_http_rule_exists; then
    UFW_HTTP_ADDED="${STATE_UFW_HTTP_ADDED:-0}"
  else
    ufw allow "${HTTP_PORT}/tcp" comment 'n.eko one-click web'
    UFW_HTTP_ADDED="1"
  fi

  if ufw_webrtc_rule_exists; then
    UFW_WEBRTC_ADDED="${STATE_UFW_WEBRTC_ADDED:-0}"
  else
    ufw allow "${WEBRTC_START}:${WEBRTC_END}/udp" comment 'n.eko one-click WebRTC'
    UFW_WEBRTC_ADDED="1"
  fi
}

write_state_file() {
  cat > "$STATE_FILE" <<EOF
STATE_HTTP_PORT='${HTTP_PORT}'
STATE_WEBRTC_START='${WEBRTC_START}'
STATE_WEBRTC_END='${WEBRTC_END}'
STATE_IMAGE='${IMAGE}'
STATE_PUBLIC_IP='${PUBLIC_IP}'
STATE_NAT1TO1='${NAT1TO1}'
STATE_UFW_HTTP_ADDED='${UFW_HTTP_ADDED}'
STATE_UFW_WEBRTC_ADDED='${UFW_WEBRTC_ADDED}'
EOF
  chmod 600 "$STATE_FILE"
}

wait_for_neko() {
  local health
  local state
  local attempt

  for attempt in $(seq 1 90); do
    state="$(docker inspect --format '{{.State.Status}}' neko 2>/dev/null || true)"
    health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' neko 2>/dev/null || true)"

    if [[ "$state" == "running" && "$health" == "healthy" ]]; then
      return 0
    fi
    if [[ "$state" == "running" && "$health" == "none" ]] \
        && curl -fsS --max-time 2 "http://127.0.0.1:${HTTP_PORT}/" >/dev/null 2>&1; then
      return 0
    fi
    if [[ "$health" == "unhealthy" || "$state" == "exited" || "$state" == "dead" ]]; then
      break
    fi
    sleep 2
  done

  docker logs --tail 100 neko >&2 || true
  die "Neko did not become healthy in time."
}

print_credentials() {
  local user_password
  local admin_password
  local public_ip
  local http_port

  [[ -f "$ENV_FILE" ]] || die "Neko credentials do not exist."
  load_previous_state
  public_ip="${STATE_PUBLIC_IP:-unknown}"
  http_port="${STATE_HTTP_PORT:-18080}"
  user_password="$(sed -n 's/^NEKO_USER_PASSWORD=//p' "$ENV_FILE")"
  admin_password="$(sed -n 's/^NEKO_ADMIN_PASSWORD=//p' "$ENV_FILE")"

  cat <<EOF

============================================================
 Neko is ready
============================================================
 URL:            http://${public_ip}:${http_port}
 User password:  ${user_password}
 Admin password: ${admin_password}
 Config:         ${INSTALL_DIR}
============================================================
 Required inbound ports:
   TCP ${http_port}
   UDP ${STATE_WEBRTC_START:-56000}-${STATE_WEBRTC_END:-56100}

 This endpoint uses plain HTTP. Add HTTPS before using it for
 sensitive browsing or on an untrusted network.
============================================================
EOF
}

install_neko() {
  require_root
  ensure_base_dependencies
  ensure_docker
  choose_settings
  detect_public_ip
  resolve_nat_setting
  prepare_install_directory
  write_compose_file
  configure_firewall
  write_state_file

  log "Pulling ${IMAGE}."
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" pull
  log "Starting Neko."
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --remove-orphans
  wait_for_neko
  curl -fsS --max-time 5 "http://127.0.0.1:${HTTP_PORT}/" >/dev/null
  print_credentials

  warn "If the URL is unreachable, open TCP ${HTTP_PORT} and UDP ${WEBRTC_START}-${WEBRTC_END} in your cloud provider firewall/security group."
}

show_status() {
  require_root
  [[ -f "$MARKER_FILE" ]] || die "No managed Neko deployment was found."
  docker inspect --format 'status={{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} restarts={{.RestartCount}}' neko
  docker stats --no-stream --format 'cpu={{.CPUPerc}} memory={{.MemUsage}}' neko
  print_credentials
}

reset_passwords() {
  require_root
  [[ -f "$MARKER_FILE" && -f "$COMPOSE_FILE" ]] || die "No managed Neko deployment was found."
  umask 077
  printf 'NEKO_USER_PASSWORD=%s\nNEKO_ADMIN_PASSWORD=%s\n' \
    "$(openssl rand -hex 18)" "$(openssl rand -hex 18)" > "$ENV_FILE"
  docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --force-recreate
  wait_for_neko
  print_credentials
}

uninstall_neko() {
  local resolved_path
  local remove_image

  require_root
  if [[ ! -f "$MARKER_FILE" ]]; then
    log "No managed Neko deployment was found."
    return
  fi

  load_previous_state
  remove_image="${NEKO_REMOVE_IMAGE:-1}"

  if [[ -f "$COMPOSE_FILE" && -f "$ENV_FILE" ]]; then
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" down --remove-orphans
  else
    docker rm -f neko >/dev/null 2>&1 || true
  fi

  if [[ "$remove_image" == "1" && -n "${STATE_IMAGE:-}" ]]; then
    docker image rm "$STATE_IMAGE" >/dev/null 2>&1 || true
  fi

  if ufw_is_active; then
    if [[ "${STATE_UFW_HTTP_ADDED:-0}" == "1" ]]; then
      ufw --force delete allow "${STATE_HTTP_PORT}/tcp" >/dev/null || true
    fi
    if [[ "${STATE_UFW_WEBRTC_ADDED:-0}" == "1" ]]; then
      ufw --force delete allow "${STATE_WEBRTC_START}:${STATE_WEBRTC_END}/udp" >/dev/null || true
    fi
  fi

  resolved_path="$(readlink -f "$INSTALL_DIR")"
  [[ "$resolved_path" == "/opt/neko" ]] || die "Refusing to remove unexpected path: $resolved_path"
  rm -rf -- "$resolved_path"
  log "Neko was removed. Docker itself was left installed."
}

case "$ACTION" in
  install|update)
    install_neko
    ;;
  status)
    show_status
    ;;
  credentials)
    require_root
    print_credentials
    ;;
  reset-passwords)
    reset_passwords
    ;;
  uninstall)
    uninstall_neko
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
