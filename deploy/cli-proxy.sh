#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

INSTALL_DIR="/opt/CLIProxyApi"
REPO_URL="https://github.com/router-for-me/CLIProxyAPIPlus"
SECRET_KEY="hahaxx@2"
SERVICE_NAME="cli-proxy-api-plus"
CONFIG_PATH=""
SCHEDULE="*/30 * * * *"
IMPORT_FILE=""
IMPORT_LATEST=0

RELEASE_TAG=""
RELEASE_ASSET_URL=""
RELEASE_ASSET_NAME=""
RELEASE_CHECKSUMS_URL=""
RELEASE_WORK_DIR=""
RELEASE_BINARY_PATH=""
RELEASE_CONFIG_EXAMPLE_PATH=""

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

warn() {
  log "WARN: $*" >&2
}

die() {
  log "ERROR: $*" >&2
  exit 1
}

trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

usage() {
  cat <<USAGE
Usage: $(basename "$0") <command> [options]

Commands:
  install         Install/update binary and systemd service
  uninstall       Uninstall service and binary (keeps config/auths/usage)
  update          Update via GitHub release; always performs usage backup first
  start           Start systemd service
  stop            Stop systemd service
  restart         Restart systemd service
  usage-backup    Export usage stats to local backup file
  usage-import    Import usage stats from backup file
  add-crontab     Add cron entry (default every 30 minutes) to run update
  check           Check dependencies, files, service, and management API

Options:
  --install-dir <dir>      Install root directory (default: /opt/CLIProxyApi)
  --repo <url>             GitHub repo URL (default: https://github.com/router-for-me/CLIProxyAPIPlus)
  --secret-key <key>       Management key used by script API calls
  --config <path>          Config file path (default: <install-dir>/config.yaml)
  --service-name <name>    systemd service name (default: cli-proxy-api-plus)
  --schedule "<cron>"      Cron expression for add-crontab (default: */30 * * * *)
  --file <path>            Backup file for usage-import
  --latest                 usage-import: import latest backup file

Examples:
  $(basename "$0") install
  $(basename "$0") update --install-dir /opt/CLIProxyApi
  $(basename "$0") usage-import --latest
  $(basename "$0") add-crontab
USAGE
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

curl_local() {
  # Force direct localhost calls to avoid proxy interference.
  curl --noproxy '*' "$@"
}

read_tls_enabled() {
  local cfg="$1"
  local enabled=""

  if [[ -f "$cfg" ]]; then
    enabled="$(awk '
      BEGIN { in_block = 0 }
      /^[[:space:]]*tls:[[:space:]]*(#.*)?$/ { in_block = 1; next }
      in_block && /^[^[:space:]#]/ { in_block = 0 }
      in_block && /^[[:space:]]*enable:[[:space:]]*/ {
        line = $0
        sub(/^[[:space:]]*enable:[[:space:]]*/, "", line)
        sub(/[[:space:]]+#.*$/, "", line)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
        print tolower(line)
        exit
      }
    ' "$cfg" || true)"
  fi

  if [[ "$enabled" == "true" ]]; then
    printf 'true'
  else
    printf 'false'
  fi
}

management_base_url() {
  local cfg="$1"
  local port
  local tls_enabled
  local scheme

  port="$(read_config_port "$cfg")"
  tls_enabled="$(read_tls_enabled "$cfg")"
  if [[ "$tls_enabled" == "true" ]]; then
    scheme="https"
  else
    scheme="http"
  fi

  printf '%s://127.0.0.1:%s' "$scheme" "$port"
}

curl_management() {
  local cfg="$1"
  shift

  if [[ "$(read_tls_enabled "$cfg")" == "true" ]]; then
    curl_local -k "$@"
  else
    curl_local "$@"
  fi
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "this command must run as root"
  fi
}

resolved_config_path() {
  if [[ -n "$CONFIG_PATH" ]]; then
    printf '%s' "$CONFIG_PATH"
  else
    printf '%s/config.yaml' "$INSTALL_DIR"
  fi
}

installed_tag_file() {
  printf '%s/.installed_tag' "$INSTALL_DIR"
}

temp_dir() {
  printf '%s/.temp' "$INSTALL_DIR"
}

usage_backup_dir() {
  printf '%s/usage/backup' "$INSTALL_DIR"
}

install_script_path() {
  printf '%s/cli-proxy.sh' "$INSTALL_DIR"
}

service_unit_file() {
  printf '/etc/systemd/system/%s.service' "$SERVICE_NAME"
}

ensure_linux() {
  local os
  os="$(uname -s)"
  [[ "$os" == "Linux" ]] || die "only Linux is supported (detected: $os)"
}

sync_self_script_to_install_dir() {
  local target
  local src_real
  local dst_real

  target="$(install_script_path)"
  mkdir -p "$INSTALL_DIR"

  src_real="$(readlink -f "$SCRIPT_PATH" 2>/dev/null || printf '%s' "$SCRIPT_PATH")"
  dst_real="$(readlink -f "$target" 2>/dev/null || printf '%s' "$target")"

  if [[ "$src_real" != "$dst_real" ]]; then
    cp "$SCRIPT_PATH" "$target"
  fi
  chmod +x "$target"
}

normalize_repo_identifier() {
  local raw
  raw="${REPO_URL%.git}"
  raw="${raw#https://github.com/}"
  raw="${raw#http://github.com/}"
  raw="${raw#git@github.com:}"
  raw="${raw#github.com/}"

  if [[ "$raw" != */* ]]; then
    die "invalid GitHub repo URL: $REPO_URL"
  fi

  printf '%s' "$raw"
}

platform_arch() {
  case "$(uname -m)" in
    x86_64|amd64)
      printf 'amd64'
      ;;
    aarch64|arm64)
      printf 'arm64'
      ;;
    *)
      die "unsupported architecture: $(uname -m)"
      ;;
  esac
}

platform_os() {
  case "$(uname -s)" in
    Linux)
      printf 'linux'
      ;;
    *)
      die "unsupported os: $(uname -s)"
      ;;
  esac
}

read_config_port() {
  local cfg="$1"
  local p=""

  if [[ -f "$cfg" ]]; then
    p="$(sed -n 's/^port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n1 || true)"
    if [[ -z "$p" ]]; then
      p="$(sed -n 's/^[[:space:]]*port:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n1 || true)"
    fi
  fi

  if [[ -z "$p" ]]; then
    p="8317"
  fi
  printf '%s' "$p"
}

read_remote_secret_from_config() {
  local cfg="$1"
  [[ -f "$cfg" ]] || return 0

  local val
  val="$(awk '
    BEGIN { in_block = 0 }
    /^[[:space:]]*remote-management:[[:space:]]*(#.*)?$/ { in_block = 1; next }
    in_block && /^[^[:space:]#]/ { in_block = 0 }
    in_block && /^[[:space:]]*secret-key:[[:space:]]*/ {
      line = $0
      sub(/^[[:space:]]*secret-key:[[:space:]]*/, "", line)
      sub(/[[:space:]]+#.*$/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      print line
      exit
    }
  ' "$cfg")"

  val="$(trim "$val")"
  val="${val%\"}"
  val="${val#\"}"
  val="${val%\'}"
  val="${val#\'}"
  printf '%s' "$val"
}

count_remote_secret_keys() {
  local cfg="$1"
  [[ -f "$cfg" ]] || {
    printf '0'
    return
  }

  awk '
    BEGIN { in_block = 0; n = 0 }
    /^[[:space:]]*remote-management:[[:space:]]*(#.*)?$/ { in_block = 1; next }
    in_block && /^[^[:space:]#]/ { in_block = 0 }
    in_block && /^[[:space:]]*secret-key:[[:space:]]*/ { n++ }
    END { print n }
  ' "$cfg"
}

set_remote_secret_in_config() {
  local cfg="$1"
  local tmp
  tmp="$(mktemp)"

  awk -v key="$SECRET_KEY" '
    BEGIN { in_block = 0; seen_block = 0; set_secret = 0 }
    {
      if ($0 ~ /^[[:space:]]*remote-management:[[:space:]]*(#.*)?$/) {
        seen_block = 1
        in_block = 1
        print
        next
      }

      if (in_block && $0 ~ /^[^[:space:]#]/) {
        if (!set_secret) {
          print "  secret-key: \"" key "\""
          set_secret = 1
        }
        in_block = 0
      }

      if (in_block && $0 ~ /^[[:space:]]*secret-key:[[:space:]]*/) {
        if (!set_secret) {
          raw = $0
          sub(/^[[:space:]]*secret-key:[[:space:]]*/, "", raw)
          sub(/[[:space:]]+#.*$/, "", raw)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", raw)
          if (raw == "" || raw == "''" || raw == "\"\"") {
            print "  secret-key: \"" key "\""
          } else {
            print "  secret-key: " raw
          }
          set_secret = 1
        }
        next
      }

      print
    }
    END {
      if (in_block && !set_secret) {
        print "  secret-key: \"" key "\""
        set_secret = 1
      }
      if (!seen_block) {
        print ""
        print "remote-management:"
        print "  allow-remote: false"
        print "  secret-key: \"" key "\""
      }
    }
  ' "$cfg" >"$tmp"

  mv "$tmp" "$cfg"
}

ensure_config_exists() {
  local cfg="$1"
  if [[ -f "$cfg" ]]; then
    return
  fi

  mkdir -p "$(dirname "$cfg")"

  if [[ -n "$RELEASE_CONFIG_EXAMPLE_PATH" && -f "$RELEASE_CONFIG_EXAMPLE_PATH" ]]; then
    cp "$RELEASE_CONFIG_EXAMPLE_PATH" "$cfg"
    log "created config from release template: $cfg"
    return
  fi

  if [[ -f "$INSTALL_DIR/config.example.yaml" ]]; then
    cp "$INSTALL_DIR/config.example.yaml" "$cfg"
    log "created config from installed template: $cfg"
    return
  fi

  if [[ -f "$SCRIPT_DIR/../config.example.yaml" ]]; then
    cp "$SCRIPT_DIR/../config.example.yaml" "$cfg"
    log "created config from repository template: $cfg"
    return
  fi

  cat >"$cfg" <<CFG
host: ''
port: 8317
remote-management:
  allow-remote: false
  secret-key: ""
usage-statistics-enabled: true
CFG
  log "created minimal config: $cfg"
}

ensure_secret_key_present() {
  local cfg="$1"
  local current
  local secret_count

  current="$(read_remote_secret_from_config "$cfg")"
  secret_count="$(count_remote_secret_keys "$cfg")"

  if [[ -n "$(trim "$current")" && "${secret_count:-0}" -eq 1 ]]; then
    return
  fi

  set_remote_secret_in_config "$cfg"
  if [[ -z "$(trim "$current")" ]]; then
    log "remote-management.secret-key was empty, set default key in config"
  else
    log "remote-management.secret-key entries normalized in config"
  fi
}

fetch_release_metadata() {
  local repo
  local os
  local arch
  local json

  repo="$(normalize_repo_identifier)"
  os="$(platform_os)"
  arch="$(platform_arch)"

  json="$(curl -fsSL \
    -H 'Accept: application/vnd.github+json' \
    -H 'User-Agent: cli-proxy-deploy-script' \
    "https://api.github.com/repos/${repo}/releases/latest")"

  RELEASE_TAG="$(printf '%s\n' "$json" | jq -r '.tag_name // empty')"
  RELEASE_ASSET_URL="$(printf '%s\n' "$json" \
    | jq -r --arg os "$os" --arg arch "$arch" \
    '.assets[]? | select(.name | test("_" + $os + "_" + $arch + "\\.tar\\.gz$")) | .browser_download_url' \
    | head -n1)"
  RELEASE_ASSET_NAME="$(printf '%s\n' "$json" \
    | jq -r --arg os "$os" --arg arch "$arch" \
    '.assets[]? | select(.name | test("_" + $os + "_" + $arch + "\\.tar\\.gz$")) | .name' \
    | head -n1)"
  RELEASE_CHECKSUMS_URL="$(printf '%s\n' "$json" \
    | jq -r '.assets[]? | select(.name=="checksums.txt") | .browser_download_url' \
    | head -n1)"

  [[ -n "$RELEASE_TAG" ]] || die "failed to parse latest release tag"
  [[ -n "$RELEASE_ASSET_URL" ]] || die "failed to find release asset for ${os}/${arch}"
  [[ -n "$RELEASE_ASSET_NAME" ]] || RELEASE_ASSET_NAME="$(basename "$RELEASE_ASSET_URL")"
}

download_and_extract_release() {
  local td
  local archive
  local checksums
  local expected_sha
  local actual_sha
  local extract_dir
  local sanitized_tag

  mkdir -p "$(temp_dir)"
  sanitized_tag="${RELEASE_TAG//\//_}"
  td="$(temp_dir)/release-${sanitized_tag}-$(date +%s)"
  archive="$td/release.tar.gz"
  checksums="$td/checksums.txt"
  extract_dir="$td/extract"

  mkdir -p "$extract_dir"

  log "downloading release: $RELEASE_TAG"
  curl -fL --retry 3 --retry-delay 2 "$RELEASE_ASSET_URL" -o "$archive"

  if [[ -n "${RELEASE_CHECKSUMS_URL:-}" ]] && command -v sha256sum >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 "$RELEASE_CHECKSUMS_URL" -o "$checksums"
    expected_sha="$(awk -v n="$RELEASE_ASSET_NAME" '$2==n{print $1}' "$checksums" | head -n1 || true)"
    if [[ -n "$expected_sha" ]]; then
      actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
      [[ "$expected_sha" == "$actual_sha" ]] || die "checksum mismatch for $RELEASE_ASSET_NAME"
    else
      warn "checksum entry not found for $RELEASE_ASSET_NAME, skip verification"
    fi
  fi

  tar -xzf "$archive" -C "$extract_dir"

  RELEASE_WORK_DIR="$td"
  RELEASE_BINARY_PATH="$(find "$extract_dir" -maxdepth 3 -type f -name 'cli-proxy-api-plus' | head -n1 || true)"
  RELEASE_CONFIG_EXAMPLE_PATH="$(find "$extract_dir" -maxdepth 3 -type f -name 'config.example.yaml' | head -n1 || true)"

  [[ -n "$RELEASE_BINARY_PATH" && -f "$RELEASE_BINARY_PATH" ]] || die "release binary not found after extraction"
}

install_binary_from_release() {
  mkdir -p "$INSTALL_DIR"
  install -m 0755 "$RELEASE_BINARY_PATH" "$INSTALL_DIR/cli-proxy-api-plus"
  if [[ -n "$RELEASE_CONFIG_EXAMPLE_PATH" && -f "$RELEASE_CONFIG_EXAMPLE_PATH" ]]; then
    cp "$RELEASE_CONFIG_EXAMPLE_PATH" "$INSTALL_DIR/config.example.yaml"
  fi
  printf '%s\n' "$RELEASE_TAG" >"$(installed_tag_file)"
}

write_systemd_service() {
  local cfg
  cfg="$(resolved_config_path)"

  cat >"$(service_unit_file)" <<SERVICE
[Unit]
Description=CLIProxyAPI Plus
After=network.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/cli-proxy-api-plus --config ${cfg}
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
SERVICE

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null
}

service_start() {
  systemctl start "$SERVICE_NAME"
}

service_stop() {
  systemctl stop "$SERVICE_NAME"
}

service_restart() {
  systemctl restart "$SERVICE_NAME"
}

ensure_service_running_for_management() {
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    log "service is not running, starting it for management API calls"
    systemctl start "$SERVICE_NAME"
    sleep 2
  fi
}

usage_export_to_file() {
  local out_file="$1"
  local cfg
  local url

  cfg="$(resolved_config_path)"
  url="$(management_base_url "$cfg")/v0/management/usage/export"

  curl_management "$cfg" -fsS \
    -H "X-Management-Key: ${SECRET_KEY}" \
    "$url" \
    -o "$out_file"

  if ! grep -q '"usage"' "$out_file"; then
    die "usage export response does not contain usage payload"
  fi
}

usage_import_from_file() {
  local file="$1"
  local cfg
  local url
  local i

  [[ -f "$file" ]] || die "usage backup file not found: $file"

  cfg="$(resolved_config_path)"
  url="$(management_base_url "$cfg")/v0/management/usage/import"

  i=1
  while [[ "$i" -le 10 ]]; do
    if curl_management "$cfg" -fsS \
      -X POST \
      -H "X-Management-Key: ${SECRET_KEY}" \
      -H 'Content-Type: application/json' \
      --data-binary "@${file}" \
      "$url" >/dev/null; then
      return 0
    fi
    sleep 1
    i=$((i + 1))
  done

  die "usage import failed after retries: $file"
}

latest_usage_backup_file() {
  local dir
  dir="$(usage_backup_dir)"
  ls -1t "$dir"/usage-*.json 2>/dev/null | head -n1 || true
}

cmd_usage_backup() {
  require_root
  need_cmd curl
  ensure_service_running_for_management

  local dir
  local file

  dir="$(usage_backup_dir)"
  mkdir -p "$dir"
  file="$dir/usage-$(date +%Y%m%d-%H%M%S)-$RANDOM.json"

  usage_export_to_file "$file"
  log "usage backup saved: $file"
}

cmd_usage_import() {
  require_root
  need_cmd curl
  ensure_service_running_for_management

  local file="$IMPORT_FILE"

  if [[ "$IMPORT_LATEST" -eq 1 || -z "$file" ]]; then
    file="$(latest_usage_backup_file)"
  fi

  [[ -n "$file" ]] || die "no usage backup file found"
  usage_import_from_file "$file"
  log "usage import completed: $file"
}

cmd_install() {
  require_root
  ensure_linux
  need_cmd curl
  need_cmd tar
  need_cmd jq
  need_cmd systemctl

  local cfg

  mkdir -p "$INSTALL_DIR" "$(temp_dir)" "$(usage_backup_dir)"
  sync_self_script_to_install_dir

  fetch_release_metadata
  download_and_extract_release
  install_binary_from_release

  cfg="$(resolved_config_path)"
  ensure_config_exists "$cfg"
  ensure_secret_key_present "$cfg"

  write_systemd_service
  service_start
  cmd_add_crontab

  log "install completed: service=${SERVICE_NAME}, dir=${INSTALL_DIR}, tag=${RELEASE_TAG}"
}

cmd_uninstall() {
  require_root
  need_cmd systemctl

  if [[ -f "$(service_unit_file)" ]]; then
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
    rm -f "$(service_unit_file)"
    systemctl daemon-reload
  fi

  rm -f "$INSTALL_DIR/cli-proxy-api-plus" "$(installed_tag_file)"
  rm -rf "$(temp_dir)"

  log "uninstall completed (kept config/auths/usage under ${INSTALL_DIR})"
}

cmd_start() {
  require_root
  need_cmd systemctl
  service_start
  log "service started: $SERVICE_NAME"
}

cmd_stop() {
  require_root
  need_cmd systemctl
  service_stop
  log "service stopped: $SERVICE_NAME"
}

cmd_restart() {
  require_root
  need_cmd systemctl
  service_restart
  log "service restarted: $SERVICE_NAME"
}

cmd_update() {
  require_root
  ensure_linux
  need_cmd curl
  need_cmd tar
  need_cmd jq
  need_cmd systemctl

  local cfg
  local backup_file
  local current_tag
  local backup_binary

  [[ -x "$INSTALL_DIR/cli-proxy-api-plus" ]] || die "binary not found: $INSTALL_DIR/cli-proxy-api-plus (run install first)"

  cfg="$(resolved_config_path)"
  [[ -f "$cfg" ]] || die "config file not found: $cfg"

  ensure_secret_key_present "$cfg"
  ensure_service_running_for_management

  mkdir -p "$(usage_backup_dir)" "$(temp_dir)"
  backup_file="$(usage_backup_dir)/usage-$(date +%Y%m%d-%H%M%S)-$RANDOM.json"
  usage_export_to_file "$backup_file"
  log "usage backup saved before update: $backup_file"

  fetch_release_metadata

  current_tag=""
  if [[ -f "$(installed_tag_file)" ]]; then
    current_tag="$(trim "$(cat "$(installed_tag_file)")")"
  fi

  if [[ -n "$current_tag" && "$current_tag" == "$RELEASE_TAG" ]]; then
    log "already latest release ($RELEASE_TAG), skipped binary update"
    return 0
  fi

  download_and_extract_release

  backup_binary="$(temp_dir)/cli-proxy-api-plus.backup-$(date +%s)"
  cp "$INSTALL_DIR/cli-proxy-api-plus" "$backup_binary"

  if ! install -m 0755 "$RELEASE_BINARY_PATH" "$INSTALL_DIR/cli-proxy-api-plus"; then
    cp "$backup_binary" "$INSTALL_DIR/cli-proxy-api-plus"
    die "failed to install new binary"
  fi

  printf '%s\n' "$RELEASE_TAG" >"$(installed_tag_file)"

  if [[ -n "$RELEASE_CONFIG_EXAMPLE_PATH" && -f "$RELEASE_CONFIG_EXAMPLE_PATH" ]]; then
    cp "$RELEASE_CONFIG_EXAMPLE_PATH" "$INSTALL_DIR/config.example.yaml"
  fi

  if ! systemctl restart "$SERVICE_NAME"; then
    warn "new binary failed to start, rolling back"
    cp "$backup_binary" "$INSTALL_DIR/cli-proxy-api-plus"
    systemctl restart "$SERVICE_NAME" || true
    die "update failed and rollback attempted"
  fi

  sleep 2
  usage_import_from_file "$backup_file"
  log "usage import completed after update"
  log "update completed: ${current_tag:-unknown} -> ${RELEASE_TAG}"
}

cmd_add_crontab() {
  require_root
  need_cmd crontab

  local deploy_script
  local cron_line
  local current
  local filtered

  sync_self_script_to_install_dir
  deploy_script="$(install_script_path)"
  cron_line="${SCHEDULE} ${deploy_script} update >> ${INSTALL_DIR}/cron-update.log 2>&1"

  current="$(crontab -l 2>/dev/null || true)"
  filtered="$(printf '%s\n' "$current" | awk 'index($0,"cli-proxy.sh update")==0')"

  if [[ -n "$filtered" ]]; then
    printf '%s\n%s\n' "$filtered" "$cron_line" | crontab -
  else
    printf '%s\n' "$cron_line" | crontab -
  fi

  log "cron entry set: $cron_line"
}

cmd_check() {
  local cfg
  local health_url
  local usage_url
  local failed=0

  cfg="$(resolved_config_path)"
  health_url="$(management_base_url "$cfg")/healthz"
  usage_url="$(management_base_url "$cfg")/v0/management/usage"

  for c in curl tar jq systemctl crontab; do
    if command -v "$c" >/dev/null 2>&1; then
      printf '[OK] command: %s\n' "$c"
    else
      printf '[FAIL] command: %s\n' "$c"
      failed=1
    fi
  done

  if [[ -x "$INSTALL_DIR/cli-proxy-api-plus" ]]; then
    printf '[OK] binary: %s\n' "$INSTALL_DIR/cli-proxy-api-plus"
  else
    printf '[FAIL] binary: %s\n' "$INSTALL_DIR/cli-proxy-api-plus"
    failed=1
  fi

  if [[ -f "$cfg" ]]; then
    printf '[OK] config: %s\n' "$cfg"
  else
    printf '[FAIL] config: %s\n' "$cfg"
    failed=1
  fi

  if [[ -f "$(service_unit_file)" ]]; then
    printf '[OK] service unit: %s\n' "$(service_unit_file)"
  else
    printf '[FAIL] service unit: %s\n' "$(service_unit_file)"
    failed=1
  fi

  if [[ -f "$cfg" ]]; then
    local cfg_secret
    cfg_secret="$(read_remote_secret_from_config "$cfg")"
    if [[ -n "$(trim "$cfg_secret")" ]]; then
      printf '[OK] config remote-management.secret-key is set\n'
    else
      printf '[FAIL] config remote-management.secret-key is empty\n'
      failed=1
    fi
  fi

  if systemctl is-active --quiet "$SERVICE_NAME"; then
    printf '[OK] service status: active\n'
  else
    printf '[FAIL] service status: inactive\n'
    failed=1
  fi

  if curl_management "$cfg" -fsS "$health_url" >/dev/null 2>&1; then
    printf '[OK] health API: %s\n' "$health_url"
  else
    printf '[FAIL] health API: %s\n' "$health_url"
    failed=1
  fi

  if curl_management "$cfg" -fsS -H "X-Management-Key: ${SECRET_KEY}" "$usage_url" >/dev/null 2>&1; then
    printf '[OK] management usage API: %s\n' "$usage_url"
  else
    printf '[FAIL] management usage API: %s\n' "$usage_url"
    failed=1
  fi

  return "$failed"
}

parse_args() {
  if [[ "$#" -lt 1 ]]; then
    usage
    exit 1
  fi

  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    usage
    exit 0
  fi

  COMMAND="$1"
  shift

  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --install-dir)
        [[ "$#" -ge 2 ]] || die "missing value for --install-dir"
        INSTALL_DIR="$2"
        shift 2
        ;;
      --repo)
        [[ "$#" -ge 2 ]] || die "missing value for --repo"
        REPO_URL="$2"
        shift 2
        ;;
      --secret-key)
        [[ "$#" -ge 2 ]] || die "missing value for --secret-key"
        SECRET_KEY="$2"
        shift 2
        ;;
      --config)
        [[ "$#" -ge 2 ]] || die "missing value for --config"
        CONFIG_PATH="$2"
        shift 2
        ;;
      --service-name)
        [[ "$#" -ge 2 ]] || die "missing value for --service-name"
        SERVICE_NAME="$2"
        shift 2
        ;;
      --schedule)
        [[ "$#" -ge 2 ]] || die "missing value for --schedule"
        SCHEDULE="$2"
        shift 2
        ;;
      --file)
        [[ "$#" -ge 2 ]] || die "missing value for --file"
        IMPORT_FILE="$2"
        shift 2
        ;;
      --latest)
        IMPORT_LATEST=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
}

main() {
  parse_args "$@"

  case "$COMMAND" in
    install)
      cmd_install
      ;;
    uninstall)
      cmd_uninstall
      ;;
    update)
      cmd_update
      ;;
    start)
      cmd_start
      ;;
    stop)
      cmd_stop
      ;;
    restart)
      cmd_restart
      ;;
    usage-backup)
      cmd_usage_backup
      ;;
    usage-import)
      cmd_usage_import
      ;;
    add-crontab)
      cmd_add_crontab
      ;;
    check)
      cmd_check
      ;;
    *)
      usage
      die "unknown command: $COMMAND"
      ;;
  esac
}

main "$@"
