{
  lib,
  pkgs,
  cfg,
  hostSystem,
}:
let
  healthcheckCases = lib.optionalString (cfg.healthchecks != { }) ''
    case "$CONTAINER" in
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        name: cmd:
        let
          probe = pkgs.writeShellScript "nix-gantry-healthcheck-${name}" ''
            set -uo pipefail
            ${cmd}
          '';
        in
        ''
          "${name}")
            local remaining=$((deadline - SECONDS))
            [ "$remaining" -ge 1 ] || remaining=1
            if ! timeout --kill-after=5 "$remaining" ${probe} 9>&-; then
              sleep "$interval"
              continue
            fi
            ;;
        ''
      ) cfg.healthchecks
    )}
    *)
      ;;
    esac
  '';

  # Unified privileged controller for stage, activate, and rollback; shellchecked at build time.
  updaterCtl = pkgs.writeShellApplication {
    name = "nix-gantry-updater";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.nix
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      validate_container() {
        if [[ -z "$1" || ! "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
          echo "nix-gantry: invalid container name '$1'" >&2
          exit 1
        fi
      }

      acquire_lock() {
        mkdir -p /run/container-updater
        exec 9>"/run/container-updater/$1.lock"
        flock 9
      }

      STAGE_GCROOT=""
      cleanup_gcroot() {
        if [ -n "$STAGE_GCROOT" ]; then
          rm -f -- "$STAGE_GCROOT"
        fi
      }

      swap_link() {
        local tmp="$2.tmp.$$"
        ln -sfn -- "$1" "$tmp" || return 1
        mv -Tf -- "$tmp" "$2" || {
          rm -f -- "$tmp"
          return 1
        }
      }

      # Keep /var/lib/machines/<name>/current -> $profile invariant across both
      # profile-generation rollbacks and fallback `previous` symlink restores.
      # Explicit `|| return 1` guards are required because `if roll_back` disables errexit.
      roll_back() {
        local c=$1
        local profile="/nix/var/nix/profiles/containers/$c"
        local current="/var/lib/machines/$c/current"
        local previous="/var/lib/machines/$c/previous"
        local cur_target="" prev_target="" profile_target=""
        if [ -e "$current" ]; then
          cur_target=$(readlink -f -- "$current") || return 1
        fi
        if nix-env --profile "$profile" --rollback 2>/dev/null; then
          profile_target=$(readlink -f -- "$profile") || return 1
          if [ -z "$cur_target" ] || [ "$profile_target" != "$cur_target" ]; then
            if [ "$(readlink -- "$current" 2>/dev/null || true)" != "$profile" ]; then
              swap_link "$profile" "$current" || return 1
            fi
            echo "Rolled back Nix profile $profile to previous generation."
            return 0
          fi
        fi
        if [ -e "$previous" ]; then
          prev_target=$(readlink -f -- "$previous") || return 1
          if [ -n "$prev_target" ] && [ -e "$prev_target" ] && [ "$prev_target" != "$cur_target" ]; then
            echo "Falling back to previous closure: $prev_target"
            nix-env --profile "$profile" --set -- "$prev_target" || return 1
            swap_link "$profile" "$current" || return 1
            return 0
          fi
        fi
        echo "No previous generation available for $c."
        return 1
      }

      cmd_stage() {
        local initial=0
        if [ "''${1:-}" = "--initial" ]; then
          initial=1
          shift
        fi
        local CONTAINER=''${1:-}
        validate_container "$CONTAINER"

        mkdir -p \
          /nix/var/nix/profiles/containers \
          /nix/var/nix/gcroots/containers \
          /run/container-updater \
          "/var/lib/machines/$CONTAINER"
        acquire_lock "$CONTAINER"

        echo "Staging update for container: $CONTAINER (system: ${hostSystem})"
        local MANIFEST_URL=${lib.escapeShellArg cfg.manifestUrl}
        echo "Fetching manifest $MANIFEST_URL..."
        local MANIFEST REV STORE_PATH
        MANIFEST=$(curl -fsSL --retry 3 --max-time 60 -- "$MANIFEST_URL")
        REV=$(jq -r '.rev // "unknown"' <<<"$MANIFEST")
        STORE_PATH=$(jq -r --arg sys "${hostSystem}" --arg c "$CONTAINER" '.systems[$sys][$c] // empty' <<<"$MANIFEST")

        if [ -z "$STORE_PATH" ]; then
          echo "Container $CONTAINER has no entry for ${hostSystem} in manifest (rev $REV). Aborting." >&2
          exit 1
        fi
        if [[ ! "$STORE_PATH" =~ ^/nix/store/[a-z0-9]{32}-[^/]+$ ]]; then
          echo "Invalid store path '$STORE_PATH' for $CONTAINER in manifest (rev $REV). Aborting." >&2
          exit 1
        fi

        echo "Manifest (rev $REV): $CONTAINER -> $STORE_PATH"
        echo "Substituting from binary cache..."
        STAGE_GCROOT="/run/container-updater/gcroot-$CONTAINER"
        trap cleanup_gcroot EXIT INT TERM
        nix-store --add-root "$STAGE_GCROOT" --indirect --realise -- "$STORE_PATH" >/dev/null

        local PROFILE="/nix/var/nix/profiles/containers/$CONTAINER"
        local CURRENT="/var/lib/machines/$CONTAINER/current"
        local prev_link="/var/lib/machines/$CONTAINER/previous"
        local prev_gcroot="/nix/var/nix/gcroots/containers/$CONTAINER-previous"
        local OLD_PATH="none"
        if [ -e "$CURRENT" ]; then
          OLD_PATH=$(readlink -f -- "$CURRENT")
        elif [ -e "$PROFILE" ]; then
          OLD_PATH=$(readlink -f -- "$PROFILE")
        fi

        # Root `$OLD_PATH` under /nix/var/nix/gcroots before moving the profile so
        # host GC of old profile generations cannot collect the fallback closure.
        if [ "$OLD_PATH" != "none" ] && [ -e "$OLD_PATH" ] && [ "$OLD_PATH" != "$STORE_PATH" ]; then
          echo "Preserving previous generation symlink for $CONTAINER: $OLD_PATH"
          swap_link "$OLD_PATH" "$prev_gcroot"
          swap_link "$OLD_PATH" "$prev_link"
        elif [ -L "$prev_link" ]; then
          local existing_prev
          existing_prev=$(readlink -f -- "$prev_link" || true)
          if [ -n "$existing_prev" ] && [ -e "$existing_prev" ]; then
            swap_link "$existing_prev" "$prev_gcroot"
          else
            rm -f -- "$prev_link" "$prev_gcroot"
          fi
        else
          rm -f -- "$prev_gcroot"
        fi

        echo "Registering $CONTAINER as a Nix profile (GC safe)..."
        nix-env --profile "$PROFILE" --set -- "$STORE_PATH"
        cleanup_gcroot
        STAGE_GCROOT=""
        trap - EXIT INT TERM

        if [ "$(readlink -- "$CURRENT" 2>/dev/null || true)" != "$PROFILE" ]; then
          echo "Pointing $CURRENT at $PROFILE..."
          swap_link "$PROFILE" "$CURRENT"
        fi

        if [ "$OLD_PATH" != "$STORE_PATH" ]; then
          # Initial staging during live switch is followed immediately by systemd
          # starting container@<name>, so don't queue a redundant nightly restart.
          if [ "$initial" -eq 0 ]; then
            touch "/run/container-updater/changed-$CONTAINER"
          fi
          echo "Closure changed ($OLD_PATH -> $STORE_PATH)."
        else
          echo "Closure unchanged; no restart needed."
        fi

        echo "Stage complete for $CONTAINER."
      }

      cmd_activate() {
        local CONTAINER=''${1:-}
        validate_container "$CONTAINER"
        acquire_lock "$CONTAINER"

        if [ ! -e "/var/lib/machines/$CONTAINER/current" ]; then
          echo "Container $CONTAINER has no staged closure (/var/lib/machines/$CONTAINER/current missing)." >&2
          exit 1
        fi

        echo "Activating staged update for container: $CONTAINER"
        local started=1
        # systemctl restart starts an inactive unit and waits for a running one to reboot;
        # machinectl restart returns mid-reboot while the old closure still looks active.
        # no-link: documented systemd behavior, machinectl only signals guest init.
        systemctl restart "container@$CONTAINER" || started=0

        local timeout=${toString cfg.healthcheckTimeoutSec}
        local interval=2
        local healthy=0
        if [ "$started" -eq 0 ]; then
          echo "container@$CONTAINER failed to start."
          timeout=0
        else
          sleep 2
        fi

        export CONTAINER
        local start=$SECONDS
        local deadline=$((start + timeout))
        while [ "$SECONDS" -lt "$deadline" ]; do
          if systemctl is-active --quiet "container@$CONTAINER"; then
            ${healthcheckCases}
            healthy=1
            break
          fi
          if [ "$(systemctl is-failed "container@$CONTAINER" 2>/dev/null || true)" = "failed" ]; then
            echo "container@$CONTAINER entered failed state!"
            break
          fi
          sleep "$interval"
        done
        local elapsed=$((SECONDS - start))

        if [ "$healthy" -eq 1 ]; then
          rm -f -- "/run/container-updater/changed-$CONTAINER"
          echo "Activation complete for $CONTAINER."
          exit 0
        fi

        echo "Healthcheck FAILED for container $CONTAINER after ''${elapsed}s!"
        local restored=0
        ${lib.optionalString cfg.autoRollback ''
          echo "Initiating automatic rollback for $CONTAINER..."
          if roll_back "$CONTAINER"; then
            echo "Restarting container@$CONTAINER on restored closure..."
            systemctl reset-failed "container@$CONTAINER" || true
            if systemctl restart "container@$CONTAINER"; then
              echo "Rollback completed for $CONTAINER."
              restored=1
            else
              echo "Restored closure of $CONTAINER failed to start too."
            fi
          fi
        ''}
        # Until a closure passes, keep changed-<name>: the next update then
        # activates and checks it again instead of trusting the failed one.
        if [ "$restored" -eq 1 ]; then
          rm -f -- "/run/container-updater/changed-$CONTAINER"
        fi
        exit 1
      }

      cmd_rollback() {
        local CONTAINER=''${1:-}
        validate_container "$CONTAINER"
        acquire_lock "$CONTAINER"

        echo "Rollback requested for container: $CONTAINER"
        roll_back "$CONTAINER"
        echo "Restarting container@$CONTAINER on restored closure..."
        systemctl reset-failed "container@$CONTAINER" || true
        systemctl restart "container@$CONTAINER"
        echo "Rollback completed for $CONTAINER."
      }

      case "''${1:-}" in
        stage) shift; cmd_stage "$@" ;;
        activate) shift; cmd_activate "$@" ;;
        rollback) shift; cmd_rollback "$@" ;;
        *)
          echo "usage: nix-gantry-updater <stage|activate|rollback> [--initial] <container>" >&2
          exit 1
          ;;
      esac
    '';
  };

in
updaterCtl
