#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
SCRIPT_PATH="${SCRIPT_DIR}/${SCRIPT_NAME}"
CONFIG_FILE="${SCRIPT_DIR}/nextcloud-updater.conf"
APP_NAME="Nextcloud_Files"
SYMLINK_NAME="Nextcloud.AppImage"
DEFAULT_REPO_SLUG="nextcloud-releases/desktop"
REPO_SLUG=""
CONFIG_NEEDS_WRITE=0
BASE_DIR=""
APP_DIR=""
RELEASES_DIR=""
SYMLINK=""
tmp_path=""
API_URL=""

log() {
  printf '%s\n' "$*"
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

extract_version() {
  local value="$1"
  if [[ "$value" =~ ([0-9]+(\.[0-9]+)+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

version_lt() {
  local lhs="$1"
  local rhs="$2"
  local IFS=.
  local -a lhs_parts=()
  local -a rhs_parts=()
  local max_parts=0
  local i=0
  local lhs_part=0
  local rhs_part=0

  read -r -a lhs_parts <<<"$lhs"
  read -r -a rhs_parts <<<"$rhs"

  if (( ${#lhs_parts[@]} > ${#rhs_parts[@]} )); then
    max_parts=${#lhs_parts[@]}
  else
    max_parts=${#rhs_parts[@]}
  fi

  for ((i = 0; i < max_parts; i++)); do
    lhs_part="${lhs_parts[i]:-0}"
    rhs_part="${rhs_parts[i]:-0}"
    if (( 10#$lhs_part < 10#$rhs_part )); then
      return 0
    fi
    if (( 10#$lhs_part > 10#$rhs_part )); then
      return 1
    fi
  done

  return 1
}

show_help() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Automated updater for Nextcloud AppImage (and other GitHub AppImages).
Downloads the latest stable release from GitHub, updates the symlink, and
keeps the previous version as a backup.

Options:
  -h, --help    Show this help message and exit.

Configuration:
  File: <base dir>/${APP_NAME}/nextcloud-updater.conf
  Default repo: ${DEFAULT_REPO_SLUG}
  Default base directory is the script directory when config is missing.

  If the config file does not exist, the script will prompt for the
  base directory and repository and create it automatically.

  Repository input can be owner/repo or a GitHub download URL.

Directory layout:
  Base Dir/
  └── ${APP_NAME}/
      ├── ${SCRIPT_NAME}
      ├── nextcloud-updater.conf
      ├── ${SYMLINK_NAME} -> releases/Nextcloud-vX.Y.Z.AppImage
      └── releases/
          ├── Nextcloud-vX.Y.Z.AppImage (current)
          └── Nextcloud-vX.Y.Y.AppImage (previous backup)

Dependencies:
  curl, jq, uname, readlink
EOF
}

for arg in "$@"; do
  case "$arg" in
    -h|--help)
      show_help
      exit 0
      ;;
  esac
done

for cmd in curl jq uname readlink; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing dependency: $cmd"
done

write_config() {
  printf 'BASE_DIR="%s"\n' "$BASE_DIR" >"$CONFIG_FILE" || die "Unable to write config: $CONFIG_FILE"
  printf 'REPO_SLUG="%s"\n' "$REPO_SLUG" >>"$CONFIG_FILE" || die "Unable to write config: $CONFIG_FILE"
}

normalize_repo_slug() {
  local input="$1"
  local cleaned=""
  cleaned="${input%/}"
  if [[ "$cleaned" =~ ^https://github\.com/([^/]+/[^/]+)/releases/.*$ ]]; then
    cleaned="${BASH_REMATCH[1]}"
  fi
  cleaned="${cleaned%.git}"
  if [[ "$cleaned" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf '%s' "$cleaned"
    return 0
  fi
  return 1
}

prompt_for_repo_slug() {
  local input=""
  local normalized=""
  while true; do
    printf 'GitHub repo (owner/repo or download URL) [%s]: ' "$DEFAULT_REPO_SLUG"
    read -r input
    if [[ -z "$input" ]]; then
      input="$DEFAULT_REPO_SLUG"
    fi
    if normalized="$(normalize_repo_slug "$input")"; then
      REPO_SLUG="$normalized"
      break
    fi
    log "Invalid repository. Use owner/repo or a GitHub download URL like: https://github.com/owner/repo/releases/download/tag/file.AppImage"
  done
}

read_config() {
  [[ -f "$CONFIG_FILE" ]] || return 1
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
  if [[ -z "${BASE_DIR:-}" ]]; then
    die "Invalid config: BASE_DIR is not set in $CONFIG_FILE"
  fi
  if [[ ! -d "$BASE_DIR" ]]; then
    die "Configured directory not found: $BASE_DIR"
  fi
  if [[ -n "${REPO_SLUG:-}" ]]; then
    if ! REPO_SLUG="$(normalize_repo_slug "$REPO_SLUG")"; then
      die "Invalid config: REPO_SLUG must be owner/repo or a GitHub download URL"
    fi
  else
    prompt_for_repo_slug
    CONFIG_NEEDS_WRITE=1
  fi
  if [[ -z "$REPO_SLUG" ]]; then
    die "Repository is required to continue"
  fi
  return 0
}

prompt_for_base_dir() {
  local input=""
  while true; do
    printf 'Apps base directory [%s]: ' "$BASE_DIR"
    read -r input
    if [[ -z "$input" ]]; then
      input="$BASE_DIR"
    fi
    if [[ -d "$input" ]]; then
      BASE_DIR="$input"
      break
    fi
    log "Invalid path. Enter an existing directory, for example: /home/user/Applications."
  done
}

confirm_prompt() {
  local message="$1"
  local answer=""
  local answer_lower=""
  printf '%s [Y/n]: ' "$message"
  read -r answer
  if [[ -z "$answer" ]]; then
    return 0
  fi
  answer_lower="${answer,,}"
  case "$answer_lower" in
    s|si|y|yes)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

ensure_directories() {
  if [[ ! -d "$APP_DIR" ]]; then
    mkdir -p -- "$APP_DIR" || die "Unable to create directory: $APP_DIR"
  fi
  if [[ ! -d "$RELEASES_DIR" ]]; then
    mkdir -p -- "$RELEASES_DIR" || die "Unable to create directory: $RELEASES_DIR"
  fi
}

relocate_script() {
  local target_script="${APP_DIR}/${SCRIPT_NAME}"
  local target_config="${APP_DIR}/nextcloud-updater.conf"
  if [[ "$SCRIPT_DIR" == "$APP_DIR" ]]; then
    return 0
  fi
  if ! confirm_prompt "Move script and config to $APP_DIR?"; then
    return 0
  fi
  cp -f -- "$SCRIPT_PATH" "$target_script" || die "Unable to copy script to: $target_script"
  if [[ -f "$CONFIG_FILE" && "$CONFIG_FILE" != "$target_config" ]]; then
    cp -f -- "$CONFIG_FILE" "$target_config" || die "Unable to copy config to: $target_config"
  fi
  rm -f -- "$SCRIPT_PATH" || die "Unable to remove original script: $SCRIPT_PATH"
  if [[ -f "$CONFIG_FILE" && "$CONFIG_FILE" != "$target_config" ]]; then
    rm -f -- "$CONFIG_FILE" || die "Unable to remove original config: $CONFIG_FILE"
  fi
  log "Script moved to: $target_script"
}

if ! read_config; then
  if [[ "$(basename "$SCRIPT_DIR")" == "$APP_NAME" ]]; then
    BASE_DIR="$(dirname "$SCRIPT_DIR")"
  else
    BASE_DIR="$SCRIPT_DIR"
  fi
  prompt_for_base_dir
  prompt_for_repo_slug
  APP_DIR="${BASE_DIR}/${APP_NAME}"
  RELEASES_DIR="${APP_DIR}/releases"
  ensure_directories
  write_config
else
  APP_DIR="${BASE_DIR}/${APP_NAME}"
  RELEASES_DIR="${APP_DIR}/releases"
  ensure_directories
  if [[ "$CONFIG_NEEDS_WRITE" -eq 1 ]]; then
    write_config
  fi
fi

SYMLINK="${APP_DIR}/${SYMLINK_NAME}"
API_URL="https://api.github.com/repos/${REPO_SLUG}/releases?per_page=100"

arch="$(uname -m)"
case "$arch" in
  x86_64|amd64)
    arch="x86_64"
    ;;
  aarch64|arm64)
    arch="arm64"
    ;;
  *)
    die "Unsupported architecture: $arch"
    ;;
esac

releases_json="$(curl -fsSL "$API_URL")"
release_json="$(jq -c '
  [ .[]
    | select(.draft == false)
    | select(.prerelease == false)
    | select((.tag_name // "") | test("(?i)(rc|beta|alpha)") | not)
  ][0] // empty
' <<<"$releases_json")"
[[ -n "$release_json" ]] || die "No stable release found in GitHub API"

tag_name="$(jq -r '.tag_name // empty' <<<"$release_json")"
[[ -n "$tag_name" ]] || die "Unable to read tag_name from GitHub API"
tag_version="${tag_name#v}"

asset_name="$(jq -r --arg arch "$arch" '
  [ .assets[] | select(.name | endswith(".AppImage")) | select(.name | contains($arch)) ][0].name //
  [ .assets[] | select(.name | endswith(".AppImage")) ][0].name // empty
' <<<"$release_json")"

asset_url="$(jq -r --arg arch "$arch" '
  [ .assets[] | select(.name | endswith(".AppImage")) | select(.name | contains($arch)) ][0].browser_download_url //
  [ .assets[] | select(.name | endswith(".AppImage")) ][0].browser_download_url // empty
' <<<"$release_json")"

[[ -n "$asset_name" && -n "$asset_url" ]] || die "No AppImage asset found in latest stable release"

asset_version="$(extract_version "$asset_name" || true)"
[[ -n "$asset_version" ]] || die "Unable to determine version from AppImage asset: $asset_name"
if [[ "$asset_version" != "$tag_version" ]]; then
  die "Release mismatch: tag $tag_name points to AppImage $asset_name (version $asset_version)"
fi

current_target=""
current_version=""
if [[ -L "$SYMLINK" ]]; then
  current_target="$(readlink -f "$SYMLINK" || true)"
  current_name="$(basename "$current_target")"
  case "$current_name" in
    *.AppImage|*.appimage)
      current_version="$(extract_version "$current_name" || true)"
      ;;
  esac
fi

if [[ -n "$current_version" ]]; then
  log "Current version: $current_version"
fi
log "Latest stable version: $tag_version"

if [[ -n "$current_version" && "$current_version" == "$tag_version" ]]; then
  log "Already up to date: $tag_version"
  exit 0
fi

if [[ -n "$current_version" ]] && version_lt "$tag_version" "$current_version"; then
  die "Refusing downgrade: current version $current_version is newer than latest stable version $tag_version"
fi

download_path="${RELEASES_DIR}/${asset_name}"
tmp_path="${download_path}.part"

cleanup() {
  [[ -f "$tmp_path" ]] && rm -f -- "$tmp_path"
}
trap cleanup EXIT

if [[ -f "$download_path" ]]; then
  log "AppImage already present: $download_path"
else
  log "Downloading $asset_name"
  curl -fL --retry 3 --retry-delay 2 -o "$tmp_path" "$asset_url"
  mv -f -- "$tmp_path" "$download_path"
fi

chmod +x -- "$download_path"

log "Updating symlink: $SYMLINK -> $download_path"
ln -sfn -- "$download_path" "$SYMLINK"

keep_new="$download_path"
keep_prev=""
if [[ -n "$current_target" && -f "$current_target" ]]; then
  keep_prev="$current_target"
fi

removed_any=0
for f in "${RELEASES_DIR}"/*.AppImage "${RELEASES_DIR}"/*.appimage; do
  [[ -e "$f" ]] || continue
  if [[ "$f" == "$keep_new" ]]; then
    continue
  fi
  if [[ -n "$keep_prev" && "$f" == "$keep_prev" ]]; then
    log "Keeping backup version: $f"
    continue
  fi
  rm -f -- "$f"
  removed_any=1
  log "Removed old AppImage: $f"
done

log "Installed version: $asset_version"
