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

validate_container() {
  if [[ -z "${1:-}" || ! "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    echo "nix-gantry: invalid container name '${1:-}'" >&2
    exit 1
  fi
}

# Nix keeps a cache's "found" for 30 days and "not found" for an hour, so a
# path pushed just before this run, or collected since, would read wrongly.
# Cache queries go through a narinfo cache that starts empty with each run.
RUN_CACHE=""
fresh() {
  if [ -n "$RUN_CACHE" ]; then
    # Nix reads NIX_CACHE_HOME first, and XDG_CACHE_HOME/nix without it.
    XDG_CACHE_HOME=$RUN_CACHE NIX_CACHE_HOME=$RUN_CACHE/nix "$@"
  else
    "$@"
  fi
}

# Paths among "$@" that store $1 has.
# Fails if the store cannot be queried; missing paths alone do not fail it.
present_in() {
  local store=$1 invalid
  shift
  fresh nix store info --store "$store" >/dev/null 2>&1 || return 1
  # One query whatever is missing: `nix path-info` fails on the first missing
  # path since Nix 2.35.
  invalid=$(fresh nix-store --store "$store" --check-validity --print-invalid "$@" 2>/dev/null) || return 1
  comm -23 <(printf '%s\n' "$@" | sort -u) <(sort -u <<<"$invalid")
}

# References of the paths "$@", all of which store $1 has (a missing path
# fails the query since Nix 2.35). `nix-store -q --references` won't do: it
# sorts its result and fails on a reference the store lacks. Nix 2.35 wants
# `--json-format` and older Nix rejects it; the filter reads every shape so far.
references_in() {
  local store=$1 info
  shift
  info=$(fresh nix path-info --store "$store" --json --json-format 1 "$@" 2>/dev/null) ||
    info=$(fresh nix path-info --store "$store" --json "$@" 2>/dev/null) || return 1
  # An entry without a references list, or fewer entries than paths, is a
  # shape this doesn't know: fail rather than check nothing.
  jq -r --argjson n "$#" '[if type == "array" then .[] else (.info // .)[] end]
    | if length != $n then error("expected \($n) entries, got \(length)") else .[] end
    | if type == "object" and (.references | type) == "array" then .references[]
      else error("unexpected nix path-info entry") end
    | if startswith("/") then . else "/nix/store/" + . end' <<<"$info"
}

# Closure of $1 as the substituters "$@" hold it between them, for a path the
# local store doesn't have: a dry-run realise into an empty store lists what
# it would fetch. Returns 1 if a path is in none of them, and 3 if nix-store
# fails or its list doesn't match the count in its header: output this can't
# read must neither pass nor look like a missing path.
remote_closure() {
  local target=$1 empty out paths expected
  shift
  # Without it the root would be the host's own store, which hides every
  # path already valid there.
  if ! empty=$(mktemp -d) || [ -z "$empty" ]; then
    echo "  can't create a temporary store for $target" >&2
    return 3
  fi
  out=$(fresh nix-store --store "local?root=$empty" --realise --dry-run "$target" \
    --option substituters "$*" 2>&1) || {
    rm -rf -- "$empty"
    echo "  nix-store's dry-run for $target failed: $(tail -n 1 <<<"$out")" >&2
    return 3
  }
  rm -rf -- "$empty"
  # After a failed request Nix disables that cache for the rest of the process
  # and lists its paths as unbuildable: a failed query, not a miss.
  if grep -q "disabling binary cache" <<<"$out"; then
    echo "  a substituter failed during the dry-run for $target: $(grep -m 1 'disabling binary cache' <<<"$out")" >&2
    return 3
  fi

  if grep -qE "don't know how to build|will be built" <<<"$out"; then
    paths=$(sed -n "/don't know how to build\|will be built/,\$ s|^  \(/nix/store/.*\)\$|\1|p" <<<"$out")
    if [ -z "$paths" ]; then
      echo "  can't read nix-store's dry-run output for $target" >&2
      return 3
    fi
    echo "  $(grep -c . <<<"$paths") closure paths in no substituter, e.g. $(head -n 1 <<<"$paths")" >&2
    return 1
  fi
  paths=$(sed -n 's|^  \(/nix/store/.*\)$|\1|p' <<<"$out")
  expected=$(sed -n -e 's/^these \([0-9]*\) paths will be fetched.*/\1/p' \
    -e 's/^this path will be fetched.*/1/p' <<<"$out")
  if [ -z "$paths" ] || [ "$(grep -c . <<<"$paths")" != "$expected" ]; then
    echo "  can't read nix-store's dry-run output for $target" >&2
    return 3
  fi
  printf '%s\n' "$paths"
}

verify_sigs() {
  local store=$1 keys=$2
  shift 2
  fresh nix store verify --store "$store" --no-contents --sigs-needed 1 \
    --trusted-public-keys "$keys" "$@" >/dev/null 2>&1
}

# Paths among "$@" in store $1 signed by one of $2 (keys).
trusted_in() {
  local store=$1 keys=$2 p
  shift 2
  [ $# -gt 0 ] || return 0
  if verify_sigs "$store" "$keys" "$@"; then
    printf '%s\n' "$@"
  else
    for p in "$@"; do
      if verify_sigs "$store" "$keys" "$p"; then
        printf '%s\n' "$p"
      fi
    done
  fi
}

# True if every path of $1's closure is in (and, with keys, trusted by) at least
# one substituter. Returns 2 if a query failed or paths remain and a
# substituter was unreachable: the caller must not publish then.
# $3 = 1 reads the closure from the local store (the path was built here),
# 0 from the substituters.
closure_cached() {
  local target=$1 keys=$2 built=$3
  shift 3
  local -a substituters=("$@") missing ok unreachable=()
  local closure s out left refs rc=0

  if [ "$built" -eq 1 ]; then
    closure=$(nix path-info --recursive "$target") || return 1
  else
    closure=$(remote_closure "$target" "${substituters[@]}") || rc=$?
  fi
  if [ "$rc" -eq 3 ]; then
    return 2
  elif [ "$rc" -ne 0 ]; then
    # A cache that is down, or answers but fails path queries, reads as
    # missing paths: ask each one for the target to tell the two apart.
    for s in "${substituters[@]}"; do
      present_in "$s" "$target" >/dev/null || unreachable+=("$s")
    done
    if [ "${#unreachable[@]}" -gt 0 ]; then
      echo "  could not query ${unreachable[*]}" >&2
      return 2
    fi
    return 1
  fi
  if [ -z "$closure" ]; then
    return 0
  fi
  mapfile -t missing <<<"$closure"

  for s in "${substituters[@]}"; do
    [ "${#missing[@]}" -gt 0 ] || break
    if ! out=$(present_in "$s" "${missing[@]}"); then
      unreachable+=("$s")
      continue
    fi
    if [ -z "$out" ]; then
      ok=()
    else
      mapfile -t ok <<<"$out"
    fi
    if [ -n "$keys" ] && [ "${#ok[@]}" -gt 0 ]; then
      out=$(trusted_in "$s" "$keys" "${ok[@]}")
      if [ -z "$out" ]; then
        ok=()
      else
        mapfile -t ok <<<"$out"
      fi
    fi
    # The substituters' closure came from whichever copy answered first. A
    # trusted copy that references more would leave those paths unchecked.
    if [ "$built" -eq 0 ] && [ -n "$keys" ] && [ "${#ok[@]}" -gt 0 ]; then
      # $s just answered for these paths, so this is a failed query, not a miss.
      refs=$(references_in "$s" "${ok[@]}") || {
        echo "  could not read references from $s" >&2
        return 2
      }
      left=$(comm -23 <(sort -u <<<"$refs") <(sort -u <<<"$closure"))
      if [ -n "$left" ]; then
        echo "  $s has references outside the closure, e.g. $(head -n 1 <<<"$left")" >&2
        return 1
      fi
    fi
    if [ "${#ok[@]}" -gt 0 ]; then
      left=$(comm -23 <(printf '%s\n' "${missing[@]}" | sort -u) \
        <(printf '%s\n' "${ok[@]}" | sort -u))
      if [ -z "$left" ]; then
        missing=()
      else
        mapfile -t missing <<<"$left"
      fi
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    if [ "${#unreachable[@]}" -gt 0 ]; then
      echo "  could not query ${unreachable[*]}" >&2
      return 2
    fi
    echo "  ${#missing[@]} closure paths missing or untrusted, e.g. ${missing[0]}" >&2
    return 1
  fi
}

cmd_publish_manifest() {
  local flake_ref="" config="" system="" trusted_keys="" build=1
  local -a substituters=() substituter_args=() names=() nix_args=()

  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)
        publish_usage
        return 0
        ;;
      -V|--version)
        echo "nix-gantry $VERSION"
        return 0
        ;;
      --flake-ref)
        [ $# -ge 2 ] || { echo "publish-manifest: --flake-ref requires a value" >&2; exit 1; }
        flake_ref=$2
        shift 2
        ;;
      --config)
        [ $# -ge 2 ] || { echo "publish-manifest: --config requires a value" >&2; exit 1; }
        config=$2
        shift 2
        ;;
      --system)
        [ $# -ge 2 ] || { echo "publish-manifest: --system requires a value" >&2; exit 1; }
        system=$2
        shift 2
        ;;
      --substituter)
        [ $# -ge 2 ] || { echo "publish-manifest: --substituter requires a value" >&2; exit 1; }
        substituters+=("$2")
        shift 2
        ;;
      --trusted-public-keys)
        [ $# -ge 2 ] || { echo "publish-manifest: --trusted-public-keys requires a value" >&2; exit 1; }
        trusted_keys=$2
        shift 2
        ;;
      --no-build)
        build=0
        shift
        ;;
      --)
        shift
        nix_args=("$@")
        break
        ;;
      *)
        echo "publish-manifest: unknown argument '$1'" >&2
        exit 1
        ;;
    esac
  done

  if [ -z "$flake_ref" ] || [ -z "$config" ] || [ -z "$system" ]; then
    echo "publish-manifest: --flake-ref, --config and --system are required" >&2
    exit 1
  fi
  if [ "$build" -eq 0 ] && [ "${#substituters[@]}" -eq 0 ]; then
    echo "publish-manifest: --no-build needs at least one --substituter to read closures from" >&2
    exit 1
  fi

  # A narinfo cache for this run only, shared by its cache queries.
  if ! RUN_CACHE=$(mktemp -d) || [ -z "$RUN_CACHE" ]; then
    echo "publish-manifest: can't create a temporary directory" >&2
    exit 1
  fi
  # shellcheck disable=SC2064 # expand now: RUN_CACHE is global but set once
  trap "rm -rf -- '$RUN_CACHE'" EXIT

  local config_attr="${flake_ref}#nixosConfigurations.${config}.config.containers"
  # One evaluation for all containers instead of one each. tryEval turns a
  # container that throws into null; an error it can't catch fails the whole
  # evaluation, and the containers are then evaluated one by one.
  # shellcheck disable=SC2016 # Nix interpolation, not shell
  local paths_expr='cs: builtins.mapAttrs (_: c:
    let
      r = builtins.tryEval (
        let
          out = "${c.path}";
          drv = c.path.drvPath or null;
          output = c.path.outputName or "out";
        in
        builtins.deepSeq [ out drv output ] { inherit out drv output; }
      );
    in
    if r.success then r.value else null) cs'
  local paths_json="" names_json
  echo "Evaluating containers from ${config_attr}..." >&2
  if paths_json=$(nix eval --json "${config_attr}" --apply "$paths_expr" "${nix_args[@]}"); then
    names_json=$(jq -c 'keys' <<<"$paths_json")
  else
    echo "Evaluating them together failed; evaluating one by one..." >&2
    paths_json=""
    names_json=$(nix eval --json "${config_attr}" --apply builtins.attrNames "${nix_args[@]}")
  fi
  if [ "$names_json" != "[]" ]; then
    mapfile -t names < <(jq -r '.[]' <<<"$names_json")
  fi

  # Pass all extra-substituters in one option; repeated --option keeps only the last.
  if [ "${#substituters[@]}" -gt 0 ]; then
    substituter_args=(--option extra-substituters "${substituters[*]}")
  fi

  local fragment="{}" name path_attr store_path drv installable rc
  for name in "${names[@]}"; do
    path_attr="${flake_ref}#nixosConfigurations.${config}.config.containers.\"${name}\".path"

    drv=""
    if [ -n "$paths_json" ]; then
      store_path=$(jq -r --arg n "$name" '.[$n].out // empty' <<<"$paths_json")
      drv=$(jq -r --arg n "$name" '.[$n] | if .drv then .drv + "^" + (.output // "out") else empty end' <<<"$paths_json")
      if [ -z "$store_path" ]; then
        echo "  ${name}: evaluation failed, skipping (nix eval '${path_attr}' shows why)" >&2
        continue
      fi
    else
      echo "Evaluating ${name}..." >&2
      if ! store_path=$(nix eval --raw "${path_attr}" "${nix_args[@]}"); then
        echo "  ${name}: evaluation failed, skipping" >&2
        continue
      fi
    fi
    if [[ ! "$store_path" =~ ^/nix/store/[a-z0-9]{32}-[^/]+$ ]]; then
      echo "error: ${name}.path resolved to '${store_path}', not a /nix/store path (pass a factory nixosConfiguration, not a standalone host)" >&2
      exit 1
    fi

    if [ "$build" -eq 1 ]; then
      echo "Building ${name}..." >&2
      # The derivation from the evaluation above saves evaluating again.
      installable=${drv:-$path_attr}
      # Nothing roots the batch eval's .drv files; a GC since may have taken this one.
      if [ -n "$drv" ] && ! nix-store --check-validity "${drv%^*}" 2>/dev/null; then
        installable=$path_attr
      fi
      nix build --no-link "$installable" "${substituter_args[@]}" "${nix_args[@]}" || {
        echo "  ${name}: build failed, skipping" >&2
        continue
      }
    fi

    # Query remote caches directly; the local store already holds what we just built.
    if [ "${#substituters[@]}" -gt 0 ]; then
      echo "Verifying ${name}'s closure is cache-reachable..." >&2
      rc=0
      closure_cached "$store_path" "$trusted_keys" "$build" "${substituters[@]}" || rc=$?
      if [ "$rc" -eq 2 ]; then
        echo "error: a substituter could not be queried, not publishing a fragment" >&2
        exit 1
      elif [ "$rc" -ne 0 ]; then
        echo "  ${name}: not fully in the substituters, dropping from this fragment" >&2
        continue
      fi
    else
      echo "  ${name}: no --substituter given, cache check skipped" >&2
    fi

    fragment=$(jq --arg n "$name" --arg p "$store_path" '. + {($n): $p}' <<<"$fragment")
  done

  jq -n --arg sys "$system" --argjson containers "$fragment" '{($sys): $containers}'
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
