#!/usr/bin/env bash
set -euo pipefail

VERSION="@version@"

usage() {
  cat <<'EOF'
Usage:
  nix-gantry <command> [options]

Commands:
  publish-manifest   Build & cache-verify a system's containers and emit JSON
  status             Show container state, active closures, and pending restarts
  stage <name...>    Fetch manifest and stage closure(s) without restarting
  activate <name...> Restart container(s) onto staged closure with healthcheck
  update [name...]   Stage + activate container(s), or run bulk nightly update
  rollback <name>    Roll back a container to its previous generation

Options:
  -h, --help         Show this help message
  -V, --version      Show version information
EOF
}

publish_usage() {
  cat <<'EOF'
Usage:
  nix-gantry publish-manifest --flake-ref <ref> --config <nixosConfiguration> \
    --system <system> [--substituter <url> ...] [--trusted-public-keys "<key> ..."] \
    [--no-build] [-- <nix args>...]

Options:
  --no-build   Don't build or fetch the containers: read each closure from
               the substituters and keep the containers they hold completely.
               Needs at least one --substituter.
  --           Everything after it is passed to nix eval and nix build,
               e.g. -- --override-input secrets path:./dummy
EOF
}

GANTRY_LIB_DIR="${NIX_GANTRY_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# shellcheck disable=SC1091
source "$GANTRY_LIB_DIR/lib-publish.sh"

validate_container() {
  if [[ -z "${1:-}" || ! "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    echo "nix-gantry: invalid container name '${1:-}'" >&2
    exit 1
  fi
}

cmd_status() {
  local json=0 root=""
  local -a containers=()

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        echo "Usage: nix-gantry status [--json] [--root <dir>] [container...]"
        return 0
        ;;
      --json)
        json=1
        shift
        ;;
      --root)
        [ $# -ge 2 ] || { echo "nix-gantry status: --root requires a value" >&2; exit 1; }
        root=$2
        shift 2
        ;;
      -*)
        echo "nix-gantry status: unknown option '$1'" >&2
        exit 1
        ;;
      *)
        validate_container "$1"
        containers+=("$1")
        shift
        ;;
    esac
  done

  if [ "${#containers[@]}" -eq 0 ]; then
    local discovered="" f b
    for f in "${root}/etc/nixos-containers/"*.conf; do
      [ -e "$f" ] || continue
      b=$(basename "$f" .conf)
      discovered+="${b}"$'\n'
    done
    for f in "${root}/var/lib/machines/"*; do
      [ -d "$f" ] || continue
      if [ -L "$f/current" ] || [ -L "$f/previous" ]; then
        b=$(basename "$f")
        discovered+="${b}"$'\n'
      fi
    done
    for f in "${root}/nix/var/nix/profiles/containers/"*; do
      [ -L "$f" ] || continue
      b=$(basename "$f")
      [[ "$b" =~ -[0-9]+-link$ ]] && continue
      discovered+="${b}"$'\n'
    done
    if [ -n "$discovered" ]; then
      mapfile -t containers < <(printf '%s' "$discovered" | sort -u)
    fi
  fi

  local items="[]" c state cur prev pending
  for c in "${containers[@]}"; do
    if [ -z "$root" ] && command -v systemctl >/dev/null 2>&1; then
      state=$(systemctl is-active "container@${c}.service" 2>/dev/null || true)
      [ -n "$state" ] || state="unknown"
    else
      state="unknown"
    fi
    cur=""
    if [ -e "${root}/var/lib/machines/${c}/current" ]; then
      cur=$(readlink -f -- "${root}/var/lib/machines/${c}/current" || true)
    fi
    prev=""
    if [ -e "${root}/var/lib/machines/${c}/previous" ]; then
      prev=$(readlink -f -- "${root}/var/lib/machines/${c}/previous" || true)
    fi
    pending="false"
    if [ -e "${root}/run/container-updater/changed-${c}" ]; then
      pending="true"
    fi
    items=$(jq \
      --arg name "$c" \
      --arg state "$state" \
      --arg cur "$cur" \
      --arg prev "$prev" \
      --argjson pending "$pending" \
      '. + [{
        name: $name,
        state: $state,
        pendingRestart: $pending,
        current: (if $cur == "" then null else $cur end),
        previous: (if $prev == "" then null else $prev end)
      }]' <<<"$items")
  done

  if [ "$json" -eq 1 ]; then
    printf '%s\n' "$items"
    return 0
  fi

  if [ "${#containers[@]}" -eq 0 ]; then
    echo "No nix-gantry containers found."
    return 0
  fi

  local table
  table=$(
    printf '%-20s %-12s %-9s %s\n' "CONTAINER" "STATE" "PENDING" "CURRENT"
    jq -r '.[] | [
      .name,
      .state,
      (if .pendingRestart then "yes" else "no" end),
      (.current // "-")
    ] | @tsv' <<<"$items" | while IFS=$'\t' read -r c state pending cur; do
      printf '%-20s %-12s %-9s %s\n' "$c" "$state" "$pending" "$cur"
    done
  )
  # Emit in one buffered write(2) (no-link: bash builtin printf line-buffers stdout,
  # which races early-closing readers like `| grep -q` under pipefail).
  cat <<<"$table"
}

cmd_unit_action() {
  local action=$1 unit_prefix=$2
  shift 2
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    echo "Usage: nix-gantry ${action} <container...>"
    return 0
  fi
  if [ $# -eq 0 ]; then
    echo "Usage: nix-gantry ${action} <container...>" >&2
    exit 1
  fi
  local c
  for c in "$@"; do
    validate_container "$c"
  done
  for c in "$@"; do
    systemctl start --wait "${unit_prefix}@${c}.service"
  done
}

case "${1:-}" in
  -h|--help|help)
    usage
    ;;
  -V|--version|version)
    echo "nix-gantry $VERSION"
    ;;
  publish-manifest)
    shift
    cmd_publish_manifest "$@"
    ;;
  status)
    shift
    cmd_status "$@"
    ;;
  stage)
    shift
    cmd_unit_action stage update-container-stage "$@"
    ;;
  activate)
    shift
    cmd_unit_action activate update-container-activate "$@"
    ;;
  update)
    shift
    if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
      echo "Usage: nix-gantry update [container...]"
      exit 0
    fi
    if [ $# -eq 0 ]; then
      systemctl start --wait update-containers.service
    else
      cmd_unit_action update update-container "$@"
    fi
    ;;
  rollback)
    shift
    if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
      echo "Usage: nix-gantry rollback <container>"
      exit 0
    fi
    if [ $# -ne 1 ]; then
      echo "Usage: nix-gantry rollback <container>" >&2
      exit 1
    fi
    validate_container "$1"
    systemctl start --wait "update-container-rollback@$1.service"
    ;;
  "")
    usage >&2
    exit 1
    ;;
  *)
    echo "nix-gantry: unknown command '$1'" >&2
    usage >&2
    exit 1
    ;;
esac
