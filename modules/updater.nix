{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.nix-gantry.updater;
  hostSystem = pkgs.stdenv.hostPlatform.system;
  # Only real nspawn containers have manifest entries; drop OCI/podman names.
  registered = lib.filter (c: builtins.hasAttr c config.containers) cfg.containers;
  nightly = lib.subtractLists cfg.excludeFromNightly registered;
  phase2Containers = lib.filter (c: !(builtins.elem c cfg.activateLast)) nightly;
  phase3Containers = lib.filter (c: builtins.elem c nightly) cfg.activateLast;

  inherit (import ../lib/duration.nix { inherit lib; }) toSeconds;

  maxOf = floor: ts: if builtins.elem null ts then null else lib.foldl' lib.max floor ts;
  maxStartSec = maxOf 60 (map (c: toSeconds config.containers.${c}.timeoutStartSec) registered);
  maxStopSec = maxOf 90 (
    map (
      c:
      toSeconds (
        toString (config.systemd.services."container@${c}".serviceConfig.TimeoutStopSec or "90s")
      )
    ) registered
  );
  bounded = maxStopSec != null && maxStartSec != null;
  restartSec = maxStopSec + maxStartSec;
  activateTimeoutSec =
    if bounded then 2 * restartSec + cfg.healthcheckTimeoutSec + 60 else "infinity";
  rollbackTimeoutSec = if bounded then restartSec + 60 else "infinity";

  updaterCtl = import ./updater-ctl.nix {
    inherit
      lib
      pkgs
      cfg
      hostSystem
      ;
  };

  reconcilePreviousRoots =
    let
      keepCases =
        lib.optionalString (cfg.enable && registered != [ ])
          "${lib.concatMapStringsSep "|" lib.escapeShellArg registered}) ;;";
    in
    ''
      if [ -z "''${IN_NIXOS_SYSTEMD_STAGE1:-}" ] && [ -d /nix/var/nix/gcroots/containers ]; then
        for root_link in /nix/var/nix/gcroots/containers/*-previous; do
          [ -L "$root_link" ] || [ -e "$root_link" ] || continue
          c=''${root_link#/nix/var/nix/gcroots/containers/}
          c=''${c%-previous}
          case "$c" in
            ${keepCases}
            *)
              ${pkgs.coreutils}/bin/rm -f -- "$root_link"
              ;;
          esac
        done
      fi
    '';
in
{
  options.services.nix-gantry.updater = {
    enable = lib.mkEnableOption "automated container closures updater via Nix profiles";
    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default =
        pkgs.nix-gantry
          or (if builtins.pathExists ../package.nix then pkgs.callPackage ../package.nix { } else null);
      defaultText = lib.literalExpression "pkgs.nix-gantry";
      description = "The `nix-gantry` CLI package installed on the host, or `null` to omit it.";
    };
    manifestUrl = lib.mkOption {
      type = lib.types.str;
      example = "https://github.com/you/your-flake/releases/download/container-manifest/manifest.json";
      description = ''
        URL of the CI-published container manifest: a JSON map of
        system -> container name -> store path. Consuming the manifest
        instead of evaluating a flake keeps updates evaluation-free on the host.
      '';
    };
    containers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "caddy"
        "gatus"
      ];
      description = "Standalone containers managed by the updater (names must match `[a-zA-Z0-9][a-zA-Z0-9_-]*`).";
    };
    excludeFromNightly = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "caddy" ];
      description = ''
        Containers from `containers` skipped by the automatic nightly bulk
        update. Still standalone, bootstrapped on first boot if never staged,
        and updatable manually via `nix-gantry update <name>` or
        `systemctl start update-container@<name>`.
      '';
    };
    activateLast = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "attic" ];
      description = ''
        Containers activated sequentially in Phase 3 after all other changed
        containers finish Phase 2 — e.g. a self-hosted binary cache container
        that should keep serving while peers stage and restart.
      '';
    };
    autoRollback = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Automatically roll back to the previous container generation when a
        container fails to start or fails its healthcheck after activation.
      '';
    };
    healthcheckTimeoutSec = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = ''
        Maximum time (seconds) to wait for a container to reach active state
        and pass any configured healthcheck after restart. A healthcheck still
        running at the deadline is killed and counts as failed.
      '';
    };
    healthchecks = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        caddy = "curl -fsS http://10.85.46.107:80/health";
      };
      description = ''
        Optional host-side shell command per container name to verify health.
        Executed with systemd, nix, coreutils and curl on PATH and the
        container name in `$CONTAINER`; retried until `healthcheckTimeoutSec`.
      '';
    };
  };

  config = lib.mkMerge [
    {
      # Drop stale `*-previous` GC roots when a container is removed or the updater disabled.
      system.activationScripts.container-updater-reconcile-gcroots = lib.stringAfter [
        "var"
      ] reconcilePreviousRoots;
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = builtins.all (c: builtins.match "[a-zA-Z0-9][a-zA-Z0-9_-]*" c != null) cfg.containers;
          message = "services.nix-gantry.updater.containers entries must match [a-zA-Z0-9][a-zA-Z0-9_-]*";
        }
      ];

      environment.systemPackages = lib.optional (cfg.package != null) cfg.package;

      systemd = {
        services = {
          "update-container-stage@" = {
            description = "Stage update for NixOS Container %i (no restart)";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            # Oneshot CLI/timer actions (`Restart=no`) should never trip start-limit-hit
            # when an operator retries `nix-gantry stage/activate/update/rollback`.
            unitConfig.StartLimitIntervalSec = 0;
            scriptArgs = "%i";
            script = ''
              exec ${lib.getExe updaterCtl} stage "$@"
            '';
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "15m";
            };
          };

          "update-container-activate@" = {
            description = "Activate staged update for NixOS Container %i (restart + healthcheck)";
            unitConfig.StartLimitIntervalSec = 0;
            scriptArgs = "%i";
            script = ''
              exec ${lib.getExe updaterCtl} activate "$@"
            '';
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = activateTimeoutSec;
            };
          };

          "update-container-rollback@" = {
            description = "Roll back NixOS Container %i to previous generation";
            unitConfig.StartLimitIntervalSec = 0;
            scriptArgs = "%i";
            script = ''
              exec ${lib.getExe updaterCtl} rollback "$@"
            '';
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = rollbackTimeoutSec;
            };
          };

          "update-container@" = {
            description = "Update NixOS Container %i (stage + activate)";
            unitConfig.StartLimitIntervalSec = 0;
            path = [ pkgs.systemd ];
            scriptArgs = "%i";
            script = ''
              systemctl start --wait "update-container-stage@$1.service"
              # Like the bulk update: an unchanged closure that is running
              # stays up. `nix-gantry activate` restarts it regardless.
              if [ -e "/run/container-updater/changed-$1" ] || ! machinectl status "$1" >/dev/null 2>&1; then
                systemctl start --wait "update-container-activate@$1.service"
              else
                echo "Container $1 is running the manifest's closure; not restarting."
              fi
            '';
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "infinity";
            };
          };

          "update-containers" = lib.mkIf (nightly != [ ]) {
            description = "Smart bulk update of standalone NixOS containers";
            unitConfig.StartLimitIntervalSec = 0;
            path = [ pkgs.systemd ];
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "infinity";
            };
            script = ''
              ALL_CONTAINERS=(${lib.escapeShellArgs nightly})
              PHASE2_CONTAINERS=(${lib.escapeShellArgs phase2Containers})
              PHASE3_CONTAINERS=(${lib.escapeShellArgs phase3Containers})
              failed=0
              pids=()

              wait_all() {
                local pid
                for pid in "''${pids[@]}"; do
                  wait "$pid" || failed=1
                done
                pids=()
              }

              needs_activation() {
                [ -e "/run/container-updater/changed-$1" ] && return 0
                machinectl status "$1" >/dev/null 2>&1 && return 1
                return 0
              }

              echo "=== Phase 1: staging updates in parallel ==="
              for c in "''${ALL_CONTAINERS[@]}"; do
                echo "  staging $c..."
                systemctl start --wait "update-container-stage@$c.service" &
                pids+=("$!")
              done
              wait_all

              echo "=== Phase 2: activating changed containers in parallel ==="
              for c in "''${PHASE2_CONTAINERS[@]}"; do
                if needs_activation "$c"; then
                  echo "  activating $c..."
                  systemctl start --wait "update-container-activate@$c.service" &
                  pids+=("$!")
                fi
              done
              wait_all

              for c in "''${PHASE3_CONTAINERS[@]}"; do
                if needs_activation "$c"; then
                  echo "=== Phase 3: activating $c last ==="
                  systemctl start --wait "update-container-activate@$c.service" || failed=1
                fi
              done

              if [ "$failed" -ne 0 ]; then
                echo "Bulk update finished with failures; see update-container-stage@/activate@ logs." >&2
                exit 1
              fi
              echo "Bulk update complete."
            '';
          };

          "container-updater-bootstrap" = lib.mkIf (registered != [ ]) {
            description = "Bootstrap standalone containers that have never been staged";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            wantedBy = [ "multi-user.target" ];
            path = [ pkgs.systemd ];
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "infinity";
            };
            script = ''
              for c in ${lib.escapeShellArgs registered}; do
                if [ ! -e "/var/lib/machines/$c/current" ]; then
                  echo "Container $c has no staged closure — bootstrapping..."
                  systemctl start --wait "update-container@$c.service" || \
                    echo "Bootstrap of $c failed; it will retry on the nightly timer." >&2
                fi
              done
            '';
          };
        };

        timers."update-containers" = lib.mkIf (nightly != [ ]) {
          description = "Nightly update of standalone NixOS containers";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 03:00:00";
            Persistent = true;
            RandomizedDelaySec = "30m";
          };
        };

        tmpfiles.rules = [
          "d /nix/var/nix/profiles/containers 0755 root root - -"
          "d /nix/var/nix/gcroots/containers 0755 root root - -"
          "d /run/container-updater 0755 root root - -"
        ];
      };

      # Stage never-deployed containers during live switches before systemd starts
      # container@<name>. Skipped during boot (before impermanence mounts /var/lib/machines).
      system.activationScripts.container-updater-stage-missing = lib.mkIf (registered != [ ]) (
        lib.stringAfter
          [
            "etc"
            "var"
          ]
          ''
            if [ -z "''${IN_NIXOS_SYSTEMD_STAGE1:-}" ] && [ -e /run/current-system ]; then
              for c in ${lib.escapeShellArgs registered}; do
                if [ ! -e "/var/lib/machines/$c/current" ]; then
                  echo "container-updater: $c has no staged closure yet — staging before activation continues..."
                  ${lib.getExe updaterCtl} stage --initial "$c" || \
                    echo "container-updater: staging $c failed during activation; it will retry on the nightly timer or next boot." >&2
                fi
              done
            fi
          ''
      );
    })
  ];
}
