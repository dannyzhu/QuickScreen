#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION_FILE="$REPO_ROOT/VERSION"
# A coordinated release reserves its version once for all four builds.
if [[ $# == 0 && -n "${QS_RELEASE_VERSION:-}" ]]; then
  [[ "$QS_RELEASE_VERSION" == "$(cat "$VERSION_FILE")" ]] || { echo "Release version mismatch" >&2; exit 1; }
  set -- --current --no-sync
fi
NO_SYNC=0
MODE="bump"
SET_VERSION=""
CODE_VERSION=""

usage() {
  cat <<'EOF'
Usage: scripts/bump-version.sh [options]

Manages QuickScreen semantic build versions (MAJOR.MINOR.PATCH) with automatic
PATCH rollover (>99 -> PATCH=0, MINOR+1), monotonic integer build codes
(MAJOR * 100000 + MINOR * 100 + PATCH), and macOS/Windows metadata synchronization.

Options:
  --bump                  Increment PATCH (+1, rollover at >99) and print new version (default)
  --set <X.Y.Z>           Validate (PATCH <= 99), write version, and print it
  --current               Print current version without incrementing (still syncs unless --no-sync)
  --code [<X.Y.Z>]        Print monotonic integer build code without modifying files
  --version-file <path>   Override version file path (default: <repo>/VERSION)
  --no-sync               Do not sync macOS / Windows metadata files
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bump)
      MODE="bump"
      shift
      ;;
    --set)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --set requires a version argument <X.Y.Z>" >&2
        exit 1
      fi
      MODE="set"
      SET_VERSION="$2"
      shift 2
      ;;
    --current)
      MODE="current"
      shift
      ;;
    --code)
      MODE="code"
      shift
      if [[ $# -gt 0 && "$1" != -* ]]; then
        CODE_VERSION="$1"
        shift
      fi
      ;;
    --version-file)
      if [[ $# -lt 2 ]]; then
        echo "ERROR: --version-file requires a path argument" >&2
        exit 1
      fi
      VERSION_FILE="$2"
      shift 2
      ;;
    --no-sync)
      NO_SYNC=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

LOCK_DIR="${VERSION_FILE}.lock"
LOCK_ACQUIRED=0
TMP_VERSION_FILE=""

cleanup() {
  if [[ -n "$TMP_VERSION_FILE" && -f "$TMP_VERSION_FILE" ]]; then
    rm -f "$TMP_VERSION_FILE" 2>/dev/null || true
  fi
  if [[ "$LOCK_ACQUIRED" -eq 1 ]]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    LOCK_ACQUIRED=0
  fi
}
trap cleanup EXIT INT TERM

get_mtime() {
  local target="$1"
  if stat -f %m "$target" >/dev/null 2>&1; then
    stat -f %m "$target"
  elif stat -c %Y "$target" >/dev/null 2>&1; then
    stat -c %Y "$target"
  else
    echo ""
  fi
}

acquire_lock() {
  local parent_dir
  parent_dir="$(dirname "$VERSION_FILE")"
  mkdir -p "$parent_dir"

  local attempts=0
  local max_attempts=200
  local stale_seconds=30

  while true; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_ACQUIRED=1
      printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
      return 0
    fi

    # Stale lock guard: remove lock if owning PID is dead or lock is older than stale_seconds.
    local lock_removed=0
    if [[ -f "$LOCK_DIR/pid" ]]; then
      local holder_pid
      holder_pid="$(tr -d '[:space:]' < "$LOCK_DIR/pid" 2>/dev/null || true)"
      if [[ "$holder_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        lock_removed=1
      fi
    fi

    if [[ "$lock_removed" -eq 0 && -d "$LOCK_DIR" ]]; then
      local mtime now
      mtime="$(get_mtime "$LOCK_DIR" || true)"
      now="$(date +%s)"
      if [[ -n "$mtime" && "$mtime" =~ ^[0-9]+$ ]] && (( now - mtime > stale_seconds )); then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        lock_removed=1
      fi
    fi

    if [[ "$lock_removed" -eq 1 ]]; then
      continue
    fi

    attempts=$((attempts + 1))
    if (( attempts >= max_attempts )); then
      echo "ERROR: Timed out waiting for version lock: $LOCK_DIR" >&2
      exit 1
    fi
    sleep 0.05
  done
}

validate_version() {
  local ver="$1"
  if [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Invalid version '$ver' (expected MAJOR.MINOR.PATCH)" >&2
    exit 1
  fi
  local raw_major raw_minor raw_patch
  IFS='.' read -r raw_major raw_minor raw_patch <<< "$ver"
  if (( 10#$raw_patch > 99 )); then
    echo "ERROR: Invalid patch version in '$ver' (max PATCH is 99)" >&2
    exit 1
  fi
}

compute_code() {
  local ver="$1"
  validate_version "$ver"
  local raw_major raw_minor raw_patch
  IFS='.' read -r raw_major raw_minor raw_patch <<< "$ver"
  echo $(( 10#$raw_major * 100000 + 10#$raw_minor * 100 + 10#$raw_patch ))
}

read_version_file() {
  if [[ -f "$VERSION_FILE" ]]; then
    local val
    val="$(head -n 1 "$VERSION_FILE" | tr -d '\r\n[:space:]')"
    if [[ -n "$val" ]]; then
      printf '%s\n' "$val"
      return 0
    fi
  fi
  printf '1.0.0\n'
}

write_version_file() {
  local ver="$1"
  local parent_dir
  parent_dir="$(dirname "$VERSION_FILE")"
  mkdir -p "$parent_dir"
  TMP_VERSION_FILE="${VERSION_FILE}.tmp.$$"
  printf '%s\n' "$ver" > "$TMP_VERSION_FILE"
  mv -f "$TMP_VERSION_FILE" "$VERSION_FILE"
  TMP_VERSION_FILE=""
}

sync_macos_metadata() {
  local ver="$1"
  local code="$2"
  if [[ "$NO_SYNC" -ne 0 ]]; then
    return 0
  fi

  local plist_path="$REPO_ROOT/macos/Resources/Info.plist"
  if [[ -f "$plist_path" && -x "/usr/libexec/PlistBuddy" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $ver" "$plist_path" >/dev/null 2>&1 \
      || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $ver" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $code" "$plist_path" >/dev/null 2>&1 \
      || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $code" "$plist_path" >/dev/null
    # Touch Info.plist so xcodebuild never serves a stale cached plist
    touch "$plist_path"
  fi

  local project_yml="$REPO_ROOT/macos/project.yml"
  if [[ -f "$project_yml" ]]; then
    NEW_VER="$ver" NEW_CODE="$code" perl -i -pe '
      s/^(\s*CFBundleShortVersionString:\s*).*/${1}"$ENV{NEW_VER}"/;
      s/^(\s*CFBundleVersion:\s*).*/${1}"$ENV{NEW_CODE}"/;
    ' "$project_yml"
  fi
}

sync_windows_metadata() {
  local ver="$1"
  local code="$2"
  local _unused_code="$code"
  if [[ "$NO_SYNC" -ne 0 ]]; then
    return 0
  fi

  local mygo_conf="$REPO_ROOT/windows/mygo.json"
  if [[ -f "$mygo_conf" ]]; then
    NEW_VER="$ver" perl -i -0777 -pe '
      s/("version"\s*:\s*)"[^"]*"/${1}"$ENV{NEW_VER}"/;
    ' "$mygo_conf"
  fi

  local main_go="$REPO_ROOT/windows/main_desktop.go"
  if [[ -f "$main_go" ]]; then
    NEW_VER="$ver" perl -i -pe '
      s/^var version = "[^"]*"/var version = "$ENV{NEW_VER}"/;
    ' "$main_go"
  fi

  local workspace_cargo="$REPO_ROOT/windows/Cargo.toml"
  if [[ -f "$workspace_cargo" ]]; then
    NEW_VER="$ver" perl -i -pe '
      if (/^\[workspace\.package\]/) { $in_wspkg = 1; }
      elsif (/^\[/) { $in_wspkg = 0; }
      if ($in_wspkg && /^version\s*=\s*"[^"]*"/) {
        s/^version\s*=\s*"[^"]*"/version = "$ENV{NEW_VER}"/;
      }
    ' "$workspace_cargo"
    local cargo_lock
    for cargo_lock in "$REPO_ROOT/windows/Cargo.lock" "$REPO_ROOT/windows/internal/qsengine/rust/Cargo.lock"; do
      if [[ -f "$cargo_lock" ]]; then
        NEW_VER="$ver" perl -i -0777 -pe '
          s/(\[\[package\]\]\s+name = "quickscreen-win-(?:kit|sys)"\s+version = ")[^"]+(")/$1$ENV{NEW_VER}$2/g;
        ' "$cargo_lock"
      fi
    done
  fi
}

case "$MODE" in
  code)
    if [[ -n "$CODE_VERSION" ]]; then
      target_ver="$CODE_VERSION"
    else
      target_ver="$(read_version_file)"
    fi
    compute_code "$target_ver"
    ;;
  current)
    acquire_lock
    cur_ver="$(read_version_file)"
    validate_version "$cur_ver"
    cur_code="$(compute_code "$cur_ver")"
    sync_macos_metadata "$cur_ver" "$cur_code"
    sync_windows_metadata "$cur_ver" "$cur_code"
    printf '%s\n' "$cur_ver"
    ;;
  set)
    validate_version "$SET_VERSION"
    acquire_lock
    write_version_file "$SET_VERSION"
    set_code="$(compute_code "$SET_VERSION")"
    sync_macos_metadata "$SET_VERSION" "$set_code"
    sync_windows_metadata "$SET_VERSION" "$set_code"
    printf '%s\n' "$SET_VERSION"
    ;;
  bump)
    acquire_lock
    cur_ver="$(read_version_file)"
    validate_version "$cur_ver"
    IFS='.' read -r raw_major raw_minor raw_patch <<< "$cur_ver"
    major=$((10#$raw_major))
    minor=$((10#$raw_minor))
    patch=$((10#$raw_patch + 1))
    if (( patch > 99 )); then
      patch=0
      minor=$((minor + 1))
    fi
    new_ver="${major}.${minor}.${patch}"
    write_version_file "$new_ver"
    new_code="$(compute_code "$new_ver")"
    sync_macos_metadata "$new_ver" "$new_code"
    sync_windows_metadata "$new_ver" "$new_code"
    printf '%s\n' "$new_ver"
    ;;
esac
