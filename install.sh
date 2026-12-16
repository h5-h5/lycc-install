#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="${LYCC_INSTALL_DIR:-/opt/lycc}"
DEPLOY_DIR="$INSTALL_DIR/deploy"
ENV_FILE="$INSTALL_DIR/controller/.env"
DEPLOY_ENV="$DEPLOY_DIR/.env"
IMAGE="${LYCC_IMAGE:-ghcr.io/h5-h5/lycc-controller:latest}"
INSTALLER_URL="${LYCC_INSTALLER_URL:-https://raw.githubusercontent.com/h5-h5/lycc-install/main/install.sh}"

print_line() {
  printf '%s\n' "============================================================"
}

info() {
  printf '[INFO] %s\n' "$1"
}

warn() {
  printf '[WARN] %s\n' "$1"
}

fail() {
  printf '[ERROR] %s\n' "$1" >&2
  exit 1
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    fail "Run this installer as root (example: curl -fsSL $INSTALLER_URL | sudo bash)"
  fi
}

require_tty() {
  if [ ! -r /dev/tty ]; then
    fail "Interactive terminal (/dev/tty) is required to configure Lycc."
  fi
}

prompt_tty() {
  local message="$1"
  local default_val="${2:-}"
  local input=""
  if [ -n "$default_val" ]; then
    printf '%s [%s]: ' "$message" "$default_val" >/dev/tty
  else
    printf '%s: ' "$message" >/dev/tty
  fi
  IFS= read -r input </dev/tty
  input="${input#"${input%%[![:space:]]*}"}"
  input="${input%"${input##*[![:space:]]}"}"
  if [ -z "$input" ]; then
    printf '%s' "$default_val"
  else
    printf '%s' "$input"
  fi
}

compute_hwid() {
  local raw=""
  for f in /etc/machine-id /var/lib/dbus/machine-id /sys/class/dmi/id/product_uuid; do
    if [ -r "$f" ]; then
      raw="$(tr -d ' \n\r\t' < "$f" | tr '[:upper:]' '[:lower:]')"
      [ -n "$raw" ] && break
    fi
  done
  if [ -z "$raw" ]; then
    printf 'unknown'
    return
  fi
  printf 'lycc-hwid:%s' "$raw" | sha256sum | cut -c1-16
}

extract_bot_id_from_token() {
  local tok="${1:-}"
  if printf '%s' "$tok" | grep -Eq '^[0-9]+:'; then
    printf '%s' "${tok%%:*}"
  else
    printf 'unset'
  fi
}

upsert_env_var() {
  local file="$1"
  local key="$2"
  local val="$3"
  if grep -Eq "^${key}=" "$file" 2>/dev/null; then
    local tmp
    tmp="$(mktemp)"
    grep -Ev "^${key}=" "$file" > "$tmp" || true
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    mv "$tmp" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
  chmod 600 "$file"
}

install_dependencies() {
  if ! command -v apt-get >/dev/null 2>&1; then
    if ! command -v docker >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
      fail "Unsupported package manager. Install curl, openssl, openssh-client, and Docker manually, then re-run."
    fi
    return
  fi

  local missing=()
  for bin in curl openssl ssh-keygen; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      missing+=("$bin")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    info "Installing base packages (curl, openssl, openssh-client, ca-certificates)..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=120 update -qq
    apt-get -o DPkg::Lock::Timeout=120 install -y -qq curl openssl openssh-client ca-certificates
  fi
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    info "Docker not found. Installing Docker Engine..."
    curl -fsSL https://get.docker.com | sh
  fi

  if ! docker compose version >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      info "Installing docker-compose-plugin..."
      export DEBIAN_FRONTEND=noninteractive
      apt-get -o DPkg::Lock::Timeout=120 update -qq
      apt-get -o DPkg::Lock::Timeout=120 install -y -qq docker-compose-plugin
    else
      fail "Docker Compose v2 plugin is required."
    fi
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable docker >/dev/null 2>&1 || true
    systemctl start docker >/dev/null 2>&1 || true
  fi
}

prepare_directories() {
  mkdir -p "$INSTALL_DIR/controller" "$DEPLOY_DIR/data" "$DEPLOY_DIR/ssh_keys"
  chmod 700 "$DEPLOY_DIR/ssh_keys"

  local key_path="$DEPLOY_DIR/ssh_keys/id_ed25519"
  if [ ! -f "$key_path" ]; then
    info "Generating Ed25519 SSH key for automated PasarGuard Node provisioning..."
    ssh-keygen -t ed25519 -N "" -C "lycc-controller" -f "$key_path" >/dev/null
    chmod 600 "$key_path"
    chmod 644 "$key_path.pub"
  fi
}

generate_fernet_key() {
  openssl rand 32 | base64 | tr '+/' '-_' | tr -d '\n'
}

resolve_machine_id_file() {
  for f in /etc/machine-id /var/lib/dbus/machine-id /sys/class/dmi/id/product_uuid; do
    if [ -f "$f" ] && [ -r "$f" ] && [ -s "$f" ]; then
      printf '%s' "$f"
      return
    fi
  done
  printf ''
}

write_compose_file() {
  local mid_file
  mid_file="$(resolve_machine_id_file)"
  local mid_mount=""
  if [ -n "$mid_file" ]; then
    mid_mount="      - ${mid_file}:/host-machine-id:ro"
  fi
  cat > "$DEPLOY_DIR/docker-compose.yml" <<EOF
services:
  controller:
    image: \${LYCC_IMAGE:-ghcr.io/h5-h5/lycc-controller:latest}
    container_name: lycc-ip-rotator
    restart: unless-stopped
    env_file:
      - ../controller/.env
    ports:
      - "\${API_PORT:-8080}:8080"
    volumes:
      - ./data:/app/data
      - ./ssh_keys:/app/ssh_keys:ro
${mid_mount}
    environment:
      API_PORT: 8080
      DATABASE_URL: sqlite+aiosqlite:////app/data/controller.db
      DATA_DIR: /app/data
EOF
}

write_deploy_env() {
  local api_port="$1"
  cat > "$DEPLOY_ENV" <<EOF
API_PORT=$api_port
LYCC_IMAGE=$IMAGE
EOF
  chmod 600 "$DEPLOY_ENV"
}

configure_env() {
  local existing_port="8080"
  if [ -f "$DEPLOY_ENV" ]; then
    existing_port="$(grep -E '^API_PORT=' "$DEPLOY_ENV" | head -n1 | cut -d'=' -f2 | tr -d ' \r\n' || echo 8080)"
    [ -z "$existing_port" ] && existing_port="8080"
  fi

  VPS_HWID="$(compute_hwid)"
  FINAL_LICENSE_KEY=""
  FINAL_BOT_ID="unset"

  if [ -f "$ENV_FILE" ]; then
    local answer
    answer="$(prompt_tty "Existing config found at $ENV_FILE. Reconfigure? (y/N)" "N")"
    case "$answer" in
      y|Y|yes|YES)
        ;;
      *)
        info "Keeping existing config and database."
        local cur_tok cur_lic
        cur_tok="$(grep -E '^TELEGRAM_BOT_TOKEN=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' \r\n' || true)"
        cur_lic="$(grep -E '^LICENSE_KEY=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' \r\n' || true)"
        FINAL_BOT_ID="$(extract_bot_id_from_token "$cur_tok")"
        if [ -n "${LYCC_LICENSE_KEY:-}" ]; then
          FINAL_LICENSE_KEY="$LYCC_LICENSE_KEY"
          upsert_env_var "$ENV_FILE" "LICENSE_KEY" "$FINAL_LICENSE_KEY"
        elif [ -n "$cur_lic" ]; then
          FINAL_LICENSE_KEY="$cur_lic"
        else
          print_line >/dev/tty
          printf 'License Activation IDs (send these to provider):\n' >/dev/tty
          printf '  HWID   : %s\n' "$VPS_HWID" >/dev/tty
          printf '  BOT_ID : %s\n' "$FINAL_BOT_ID" >/dev/tty
          print_line >/dev/tty
          FINAL_LICENSE_KEY="$(prompt_tty "LICENSE_KEY (LYCC1..., Enter to set later via 'lycc license')" "")"
          if [ -n "$FINAL_LICENSE_KEY" ]; then
            upsert_env_var "$ENV_FILE" "LICENSE_KEY" "$FINAL_LICENSE_KEY"
          fi
        fi
        write_deploy_env "$existing_port"
        HOST_API_PORT="$existing_port"
        return
        ;;
    esac
  fi

  print_line >/dev/tty
  printf 'Lycc Controller Setup\n' >/dev/tty
  print_line >/dev/tty

  local bot_token=""
  while true; do
    bot_token="$(prompt_tty "Telegram Bot Token (from @BotFather)")"
    if printf '%s' "$bot_token" | grep -Eq '^[0-9]+:[A-Za-z0-9_-]+$'; then
      break
    fi
    warn "Enter a valid Telegram Bot Token (example: 123456789:AAH...)."
  done

  FINAL_BOT_ID="$(extract_bot_id_from_token "$bot_token")"

  print_line >/dev/tty
  printf 'Send these 2 IDs to your provider to get LICENSE_KEY:\n' >/dev/tty
  printf '  HWID   : %s\n' "$VPS_HWID" >/dev/tty
  printf '  BOT_ID : %s\n' "$FINAL_BOT_ID" >/dev/tty
  print_line >/dev/tty

  local existing_lic=""
  if [ -f "$ENV_FILE" ]; then
    existing_lic="$(grep -E '^LICENSE_KEY=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' \r\n' || true)"
  fi
  if [ -n "${LYCC_LICENSE_KEY:-}" ]; then
    FINAL_LICENSE_KEY="$LYCC_LICENSE_KEY"
  elif [ -n "$existing_lic" ]; then
    FINAL_LICENSE_KEY="$(prompt_tty "LICENSE_KEY (Enter to keep existing)" "$existing_lic")"
  else
    FINAL_LICENSE_KEY="$(prompt_tty "LICENSE_KEY (LYCC1..., or press Enter to activate later)" "")"
  fi

  local owner_id=""
  while true; do
    owner_id="$(prompt_tty "Owner Telegram User ID (numeric, e.g. 123456789)")"
    if printf '%s' "$owner_id" | grep -Eq '^[1-9][0-9]*$'; then
      break
    fi
    warn "Enter a valid positive numeric Telegram User ID."
  done

  local release_ids=""
  while true; do
    release_ids="$(prompt_tty "Allowed Telegram User IDs (comma-separated)" "$owner_id")"
    release_ids="$(printf '%s' "$release_ids" | tr -d '[:space:]')"
    if [ -z "$release_ids" ]; then
      release_ids="$owner_id"
      break
    fi
    if printf '%s' "$release_ids" | grep -Eq '^[1-9][0-9]*(,[1-9][0-9]*)*$'; then
      break
    fi
    warn "Enter positive numeric IDs separated by commas."
  done

  local api_port=""
  while true; do
    api_port="$(prompt_tty "Controller HTTP API Port (for Android Probe APK)" "$existing_port")"
    if printf '%s' "$api_port" | grep -Eq '^[0-9]+$' && [ "$api_port" -ge 1 ] && [ "$api_port" -le 65535 ]; then
      break
    fi
    warn "Port must be between 1 and 65535."
  done

  local sanity_targets
  sanity_targets="$(prompt_tty "Wi-Fi Sanity Check Targets" "tmcell.tm:443,tmcell.tm:80")"

  local existing_key=""
  if [ -f "$ENV_FILE" ]; then
    existing_key="$(grep -E '^ENCRYPTION_KEY=' "$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' \r\n' || true)"
  fi
  local enc_key="${existing_key:-$(generate_fernet_key)}"

  cat > "$ENV_FILE" <<EOF
BOT_MODE=release
DEV_ALLOWED_USER_IDS=$owner_id
RELEASE_ALLOWED_USER_IDS=$release_ids
TELEGRAM_BOT_TOKEN=$bot_token
API_HOST=0.0.0.0
API_PORT=8080
DATABASE_URL=sqlite+aiosqlite:////app/data/controller.db
ENCRYPTION_KEY=$enc_key
DEFAULT_PROBE_INTERVAL_SEC=60
DEFAULT_ICMP_COUNT=10
DEFAULT_TCP_COUNT=5
DEFAULT_TCP_TIMEOUT_MS=3000
DEFAULT_DEBOUNCE_DELAY_SEC=8
DEFAULT_MAX_RETRIES=5
DEFAULT_COOLDOWN_MINUTES=15
CANDIDATE_PROBE_TIMEOUT_SEC=75
SANITY_TARGETS=$sanity_targets
LICENSE_KEY=$FINAL_LICENSE_KEY
EOF
  chmod 600 "$ENV_FILE"

  write_deploy_env "$api_port"
  HOST_API_PORT="$api_port"
}

open_firewall_port() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    if ufw status 2>/dev/null | grep -qi "Status: active"; then
      info "Allowing TCP port $port in UFW..."
      ufw allow "${port}/tcp" >/dev/null 2>&1 || true
    fi
  fi
}

install_cli_helper() {
  cat > /usr/local/bin/lycc <<EOF
#!/usr/bin/env bash
set -euo pipefail
INSTALL_DIR="$INSTALL_DIR"
DEPLOY_DIR="$DEPLOY_DIR"
ENV_FILE="$ENV_FILE"
DEPLOY_ENV="$DEPLOY_ENV"
INSTALLER_URL="$INSTALLER_URL"

compose() {
  docker compose --env-file "\$DEPLOY_ENV" -f "\$DEPLOY_DIR/docker-compose.yml" "\$@"
}

show_hwid() {
  local raw=""
  for f in /etc/machine-id /var/lib/dbus/machine-id /sys/class/dmi/id/product_uuid; do
    if [ -r "\$f" ]; then
      raw="\$(tr -d ' \n\r\t' < "\$f" | tr '[:upper:]' '[:lower:]')"
      [ -n "\$raw" ] && break
    fi
  done
  local hwid="unknown"
  if [ -n "\$raw" ]; then
    hwid="\$(printf 'lycc-hwid:%s' "\$raw" | sha256sum | cut -c1-16)"
  fi
  local bot_id="unset"
  if [ -f "\$ENV_FILE" ]; then
    local tok
    tok="\$(grep -E '^TELEGRAM_BOT_TOKEN=' "\$ENV_FILE" | head -n1 | cut -d'=' -f2- | tr -d ' \r\n' || true)"
    if printf '%s' "\$tok" | grep -Eq '^[0-9]+:'; then
      bot_id="\${tok%%:*}"
    fi
  fi
  printf 'HWID   : %s\n' "\$hwid"
  printf 'BOT_ID : %s\n' "\$bot_id"
}

case "\${1:-help}" in
  status)
    compose ps
    ;;
  logs)
    compose logs -f --tail=100
    ;;
  restart)
    compose restart
    ;;
  start)
    compose up -d
    ;;
  stop)
    compose down
    ;;
  update)
    printf '[INFO] Pulling latest Lycc image...\n'
    compose pull
    printf '[INFO] Recreating container (database, config, license preserved)...\n'
    compose up -d --force-recreate
    docker image prune -f >/dev/null 2>&1 || true
    sleep 3
    if docker inspect -f '{{.State.Running}}' lycc-ip-rotator 2>/dev/null | grep -q '^true$'; then
      printf '[INFO] Update complete and Lycc is running.\n'
    else
      printf '[WARN] Container is not running. Recent logs:\n'
      docker logs --tail=30 lycc-ip-rotator || true
      exit 1
    fi
    ;;
  config)
    curl -fsSL "\$INSTALLER_URL" | bash
    ;;
  hwid)
    show_hwid
    ;;
  license)
    new_key="\${2:-}"
    if [ -z "\$new_key" ]; then
      printf 'Usage: lycc license <LYCC1...>\n'
      exit 1
    fi
    tmp="\$(mktemp)"
    grep -Ev '^LICENSE_KEY=' "\$ENV_FILE" > "\$tmp" || true
    printf 'LICENSE_KEY=%s\n' "\$new_key" >> "\$tmp"
    mv "\$tmp" "\$ENV_FILE"
    chmod 600 "\$ENV_FILE"
    compose up -d --force-recreate
    sleep 3
    if docker inspect -f '{{.State.Running}}' lycc-ip-rotator 2>/dev/null | grep -q '^true$' && ! docker logs --tail=20 lycc-ip-rotator 2>&1 | grep -q "LICENSE CHECK FAILED"; then
      printf '[INFO] License verified! Lycc is running.\n'
    else
      docker logs --tail=30 lycc-ip-rotator || true
      exit 1
    fi
    ;;
  sshkey)
    cat "\$DEPLOY_DIR/ssh_keys/id_ed25519.pub"
    ;;
  *)
    printf 'Usage: lycc {status|logs|restart|start|stop|update|config|hwid|license|sshkey}\n'
    ;;
esac
EOF
  chmod +x /usr/local/bin/lycc
}

cleanup_legacy_source_if_present() {
  if [ -d "$INSTALL_DIR/.git" ] || [ -d "$INSTALL_DIR/controller/app" ]; then
    info "Removing legacy plaintext source files from $INSTALL_DIR (data/env preserved)..."
    rm -rf \
      "$INSTALL_DIR/.git" \
      "$INSTALL_DIR/.github" \
      "$INSTALL_DIR/controller/app" \
      "$INSTALL_DIR/controller/tests" \
      "$INSTALL_DIR/controller/main.py" \
      "$INSTALL_DIR/controller/build_protected.py" \
      "$INSTALL_DIR/controller/Dockerfile" \
      "$INSTALL_DIR/controller/Dockerfile.protected" \
      "$INSTALL_DIR/controller/requirements.txt" \
      "$INSTALL_DIR/controller/pytest.ini" \
      "$INSTALL_DIR/android-probe" \
      "$INSTALL_DIR/tools" \
      "$INSTALL_DIR/docs" \
      "$INSTALL_DIR/references" \
      "$INSTALL_DIR/install.sh" \
      "$INSTALL_DIR/protect.sh" \
      "$INSTALL_DIR/install-client.sh"
  fi
}

pull_and_start() {
  info "Pulling Lycc Controller image ($IMAGE)..."
  docker compose --env-file "$DEPLOY_ENV" -f "$DEPLOY_DIR/docker-compose.yml" pull

  if [ -z "$FINAL_LICENSE_KEY" ]; then
    SERVICE_STARTED="pending_license"
    return
  fi

  info "Starting Lycc Controller..."
  docker compose --env-file "$DEPLOY_ENV" -f "$DEPLOY_DIR/docker-compose.yml" up -d --force-recreate
  sleep 4

  local running
  running="$(docker inspect -f '{{.State.Running}}' lycc-ip-rotator 2>/dev/null || echo false)"
  if [ "$running" != "true" ] || docker logs --tail=30 lycc-ip-rotator 2>&1 | grep -q "LICENSE CHECK FAILED"; then
    SERVICE_STARTED="license_failed"
    docker logs --tail=25 lycc-ip-rotator || true
  else
    SERVICE_STARTED="running"
    cleanup_legacy_source_if_present
  fi
}

detect_public_ip() {
  local ip=""
  ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  if [ -z "$ip" ]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  printf '%s' "${ip:-YOUR_SERVER_IP}"
}

print_summary() {
  local pub_ip
  pub_ip="$(detect_public_ip)"
  local pub_key=""
  if [ -f "$DEPLOY_DIR/ssh_keys/id_ed25519.pub" ]; then
    pub_key="$(cat "$DEPLOY_DIR/ssh_keys/id_ed25519.pub")"
  fi

  print_line
  if [ "$SERVICE_STARTED" = "running" ]; then
    printf 'Lycc Controller installed, licensed, and running!\n'
  elif [ "$SERVICE_STARTED" = "pending_license" ]; then
    printf 'Lycc installed — waiting for LICENSE_KEY activation.\n'
  else
    printf 'Lycc installed — LICENSE CHECK FAILED.\n'
  fi
  print_line
  printf 'Controller URL : http://%s:%s\n' "$pub_ip" "$HOST_API_PORT"
  printf 'HWID           : %s\n' "$VPS_HWID"
  printf 'BOT_ID         : %s\n' "$FINAL_BOT_ID"
  if [ -n "$pub_key" ]; then
    printf 'SSH Public Key : %s\n' "$pub_key"
  fi
  print_line
  if [ "$SERVICE_STARTED" != "running" ]; then
    printf 'Activate license:\n'
    printf '  1. Send HWID and BOT_ID above to your provider.\n'
    printf '  2. Run: lycc license LYCC1...\n'
    print_line
  fi
  printf 'Commands:\n'
  printf '  lycc status          - Container status\n'
  printf '  lycc logs            - Live logs\n'
  printf '  lycc update          - Pull latest release and restart\n'
  printf '  lycc restart         - Restart service\n'
  printf '  lycc license <KEY>   - Set or update license key\n'
  printf '  lycc hwid            - Show HWID & BOT_ID\n'
  printf '  lycc config          - Reconfigure settings\n'
  printf '  lycc sshkey          - Show SSH public key\n'
  print_line
}

main() {
  HOST_API_PORT="8080"
  SERVICE_STARTED="pending_license"
  require_root
  require_tty
  install_dependencies
  install_docker
  prepare_directories
  configure_env
  write_compose_file
  open_firewall_port "$HOST_API_PORT"
  install_cli_helper
  pull_and_start
  print_summary
}

main "$@"
