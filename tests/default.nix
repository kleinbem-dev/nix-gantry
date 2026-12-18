# Tests for lib.mkContainer + nixosModules.updater/.host/.host-persistence + CLI:
#   happy-path            VM: first-boot bootstrap (including excludeFromUpdater),
#                         live-switch `stage --initial` & Stage 1 guards, 3-phase
#                         bulk `nix-gantry update` (`activateLast` ordering,
#                         `needs_activation`, `excludeFromUpdater`), rollback
#                         guards/fallbacks, GC-root reconciliation, forwarded
#                         journal across restarts, and cgroup v2 delegation.
#   health-rollback       VM: a closure that boots but fails its healthcheck (or
#                         hangs past budget) rolls back; `autoRollback = false`
#                         leaves the failed closure in place.
#   bad-manifest          VM: unstaged activate, unfetchable/malformed/missing/
#                         traversal manifests fail staging and the bulk unit.
#   podman-run            VM: podman inside a usesPodman container, with journal
#                         forwarding on, loads a Nix-built image and runs it.
#   datadir-ownership     VM: hostDataDir and subDirs are created with the
#                         configured owner, and a host tmpfiles run leaves the
#                         owner/mode a guest service gave them alone.
#   spoof-long-name       VM: the spoof table matches nspawn's shortened veth
#                         for a long name and drops a second source and VLAN tags.
#   tls-mtls             VM: end-to-end mTLS (`allowedClients` 403, missing/
#                         foreign cert rejection), routed `egress.lanAllowlist`
#                         pass vs RFC1918 drop, the host's own addresses (LAN
#                         dropped, gateway kept unless `allowGateway = false`),
#                         a spoofed source and IPv6 to the host's link-local
#                         dropped at the bridge port, and `tls.airlock`.
#   quickstart-eval       eval: examples/flake.nix quickstart VM evaluates cleanly.
#   podman-nesting        eval: usesPodman wires storage mount, CAP_BPF, /dev/fuse.
#   egress-replies        eval: egress replies are accepted before the LAN drop.
#   tls-sidecar           eval + caddy adapt: upstream listeners bind loopback and
#                         tls.airlock ends the output and forward chains in a reject.
#   updater-timeouts      eval: systemd duration parser, sub-second rounding,
#                         unbounded limits, and invalid timeout rejection.
#   host-persistence      eval: onTmpfs longest-mount-prefix matching, owner/mode
#                         forwarding, custom persistPath, both container namespaces.
#   option-helpers        eval: tls/oidc/egress helpers, string healthCheck,
#                         function innerConfig, nesting/caps/devices/privateUsers,
#                         and TLS/mkContainer assertion guards.
#   module-options        eval: services.nix-gantry.{host,updater} wiring,
#                         activateLast partitioning, pkiDir/DNS/avahi/unfree hygiene.
#   publish-manifest-cli  sandbox check: nix-gantry CLI subcommands/validation/
#                         discovery + publish-manifest union, per-path sigs, errors,
#                         --no-build closure walk, one-by-one eval fallback, -- args.
#   container-parity      eval: lib.containerParity flags a host setting that
#                         changes the closure, not a host-side one or an unset
#                         tls.pkiDir; skips a container without options or an
#                         OCI name; host standaloneRunner; known and stale-known
#                         entries.
#   options-doc-freshness check: docs/OPTIONS.md matches packages.options-doc.
{
  pkgs,
  self,
  inputs,
  lib,
}:
let
  inherit (pkgs.stdenv.hostPlatform) system;

  demoCfg = {
    ip = "10.233.1.2/24";
    hostBridge = "cbr0";
    # ConditionPathExists keeps container@ from starting before staging.
    autoStart = true;
  };

  demoInnerConfig = {
    system.stateVersion = "25.11";
    systemd.services.journal-probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.Type = "oneshot";
      script = "echo gantry-journal-probe";
    };
    # What the health-rollback test's healthcheck looks for.
    systemd.services.health-marker = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = "true";
    };
  };

  # Factory build: no container-updater registration, so isStandalone is false
  # and .path is a real, buildable closure.
  mkDemoClosure =
    innerConfig:
    (inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        (
          { config, ... }:
          {
            inherit
              (self.lib.mkContainer {
                inherit config innerConfig;
                name = "demo";
                cfg = demoCfg;
              })
              containers
              ;
            system.stateVersion = "25.11";
          }
        )
      ];
    }).config.containers.demo.path;
  demoClosure = mkDemoClosure demoInnerConfig;
  demoClosureV2 = mkDemoClosure (
    lib.recursiveUpdate demoInnerConfig {
      environment.etc."gantry-gen".text = "v2";
    }
  );
  # Boots fine, but without health-marker its healthcheck never passes.
  unhealthyClosure = mkDemoClosure (
    lib.recursiveUpdate demoInnerConfig { systemd.services.health-marker.enable = false; }
  );
  # Not a NixOS system: a container started on it fails.
  brokenClosure = pkgs.writeText "not-a-system" "";

  # A factory-mode container with an inbound sidecar, one upstream and airlock.
  mkTlsEval =
    innerExtra:
    inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        (
          { config, ... }:
          {
            inherit
              (self.lib.mkContainer {
                inherit config;
                name = "demo-tls";
                cfg = {
                  ip = "10.233.4.2/24";
                  hostBridge = "cbr0";
                  tls = {
                    enable = true;
                    pkiDir = "/var/lib/test-pki";
                    serverPort = 8080;
                    allowedClients = [ "web" ];
                    upstreams = [
                      {
                        name = "api";
                        target = "10.233.4.3";
                        port = 4000;
                      }
                    ];
                    airlock = true;
                  };
                };
                innerConfig = {
                  system.stateVersion = "25.11";
                }
                // innerExtra;
              })
              containers
              ;
            system.stateVersion = "25.11";
          }
        )
      ];
    };
  tlsInner = (mkTlsEval { }).config.containers.demo-tls.config;
  tlsInnerNoV6 = (mkTlsEval { networking.enableIPv6 = false; }).config.containers.demo-tls.config;

  # Certificates shaped like nix-config's pki.nix: CN and SAN = the name, no EKU.
  # foreign.crt comes from another CA.
  testPki = pkgs.runCommand "nix-gantry-test-pki" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir -p $out/certs
    openssl req -new -x509 -nodes -days 3650 -subj "/CN=Test CA" \
      -keyout $out/ca.key -out $out/ca.crt
    openssl req -new -x509 -nodes -days 3650 -subj "/CN=Foreign CA" \
      -keyout foreign.key -out foreign.crt
    sign() { # name, CA cert, CA key, output basename
      openssl req -new -nodes -subj "/CN=$1/O=kleinbem" \
        -addext "subjectAltName=DNS:$1" -keyout $out/certs/$4.key -out $1.csr
      openssl x509 -req -in $1.csr -CA $2 -CAkey $3 -CAcreateserial -days 3650 \
        -extfile <(echo "subjectAltName=DNS:$1") -out $out/certs/$4.crt
    }
    sign api $out/ca.crt $out/ca.key api
    sign caller $out/ca.crt $out/ca.key caller
    sign other $out/ca.crt $out/ca.key other
    sign foreign foreign.crt foreign.key foreign
    chmod 644 $out/certs/*
  '';

  mkTlsContainer =
    name: cfg: innerConfig:
    { config, ... }:
    self.lib.mkContainer {
      inherit config name;
      cfg = {
        hostBridge = "cbr0";
        autoStart = true;
      }
      // cfg;
      innerConfig = {
        system.stateVersion = "25.11";
      }
      // innerConfig;
    };

  manifestFile = pkgs.writeText "manifest.json" (
    builtins.toJSON {
      rev = "test";
      generated = "1970-01-01T00:00:00Z";
      systems = {
        ${system} = {
          demo = "${demoClosure}";
        };
      };
    }
  );

  # Host node: the same container, registered as standalone, so .path is the
  # symlink the updater swaps.
  mkHostNode =
    {
      manifestUrl,
      healthchecks ? { },
    }:
    {
      imports = [
        self.nixosModules.host
        self.nixosModules.updater
        # The whole mkContainer result, not just `.containers`: the container@
        # unitConfig (ConditionPathExists, restart limits) and tmpfiles rules are
        # sibling keys. Without them container@demo fails instead of being skipped.
        (
          { config, ... }:
          self.lib.mkContainer {
            inherit config;
            name = "demo";
            cfg = demoCfg;
            innerConfig = demoInnerConfig;
          }
        )
      ];

      services.nix-gantry = {
        host = {
          enable = true;
          subnet = "10.233.1.0/24";
          hostAddress = "10.233.1.1";
          inherit manifestUrl;
          # Explicit, so a nixpkgs without forwarding fails here instead of skipping.
          journal.forward = true;
          journal.maxUseFor.demo = "64M";
        };
        updater = {
          containers = [ "demo" ];
          inherit healthchecks;
        };
      };

      users.users.reader = {
        isNormalUser = true;
        extraGroups = [ "systemd-journal" ];
      };

      networking.firewall.enable = false;
      system.extraDependencies = [ brokenClosure ];
      system.stateVersion = "25.11";
    };
in
{
  happy-path =
    let
      bootManifest = pkgs.writeText "boot-manifest.json" (
        builtins.toJSON {
          rev = "boot-v1";
          generated = "1970-01-01T00:00:00Z";
          systems.${system} = {
            demo = "${demoClosure}";
            manual = "${demoClosure}";
            # Omit `cache` at boot so bootstrap tolerates its failure and live-switch
            # `stage --initial` can be exercised on an unstaged container afterwards.
          };
        }
      );
      manifestV1 = pkgs.writeText "manifest-v1.json" (
        builtins.toJSON {
          rev = "v1";
          generated = "1970-01-01T00:00:00Z";
          systems.${system} = {
            demo = "${demoClosure}";
            cache = "${demoClosure}";
            manual = "${demoClosure}";
          };
        }
      );
      manifestV2 = pkgs.writeText "manifest-v2.json" (
        builtins.toJSON {
          rev = "v2";
          generated = "1970-01-01T00:00:00Z";
          systems.${system} = {
            demo = "${demoClosureV2}";
            cache = "${demoClosureV2}";
            manual = "${demoClosureV2}";
          };
        }
      );
    in
    pkgs.testers.runNixOSTest {
      name = "nix-gantry-happy-path";
      nodes.host = {
        imports = [
          (mkHostNode { manifestUrl = "file:///run/gantry-manifest.json"; })
          (
            { config, ... }:
            self.lib.mkContainer {
              inherit config;
              name = "cache";
              cfg = demoCfg // {
                ip = "10.233.1.3/24";
              };
              innerConfig = demoInnerConfig;
            }
          )
          (
            { config, ... }:
            self.lib.mkContainer {
              inherit config;
              name = "manual";
              cfg = demoCfg // {
                ip = "10.233.1.4/24";
              };
              innerConfig = demoInnerConfig;
            }
          )
        ];
        services.nix-gantry = {
          host.excludeFromUpdater = [ "manual" ];
          updater = {
            containers = lib.mkForce [
              "demo"
              "cache"
              "manual"
            ];
            activateLast = [ "cache" ];
          };
        };
        systemd.tmpfiles.rules = [ "L+ /run/gantry-manifest.json - - - - ${bootManifest}" ];
        system.extraDependencies = [
          demoClosure
          demoClosureV2
          manifestV1
          manifestV2
        ];
      };
      testScript = ''
        import json
        from datetime import timedelta

        start_all()
        host.wait_for_unit("multi-user.target")

        # 1. First-boot `container-updater-bootstrap.service` stages and starts both
        # nightly (`demo`) and `excludeFromUpdater` (`manual`) containers automatically,
        # while tolerating `cache` missing from the boot manifest.
        host.succeed("test $(systemctl show -P Result container-updater-bootstrap.service) = success")
        host.wait_for_unit("container@demo.service")
        host.wait_for_unit("container@manual.service")
        host.succeed("machinectl status demo")
        host.succeed("machinectl status manual")
        host.fail("test -e /var/lib/machines/cache/current")

        # 2. `container-updater-stage-missing` skips Stage 1 / pre-userspace boot, then
        # stages `cache` via `stage --initial` during live activate without setting `changed-cache`.
        host.succeed("systemctl stop update-containers.timer")
        host.succeed("ln -sfn ${manifestV1} /run/gantry-manifest.json")
        host.succeed("IN_NIXOS_SYSTEMD_STAGE1=1 /run/current-system/activate")
        host.fail("test -e /var/lib/machines/cache/current")
        host.succeed("sys=$(readlink -f /run/current-system) && rm /run/current-system && \"$sys/activate\"")
        host.succeed("test -L /run/current-system")
        host.fail("test -e /var/lib/machines/cache/current")
        host.succeed("/run/current-system/activate")
        host.succeed("test $(readlink -f /var/lib/machines/cache/current) = ${demoClosure}")
        host.fail("test -e /run/container-updater/changed-cache")
        host.succeed("systemctl start container@cache.service")
        host.wait_for_unit("container@cache.service")

        # Host CLI installed by nixosModules.updater: stage+activate via `nix-gantry update`.
        host.succeed("nix-gantry --version")
        status = json.loads(host.succeed("nix-gantry status --json demo"))
        assert len(status) == 1 and status[0]["name"] == "demo", status
        assert status[0]["state"] == "active" and status[0]["pendingRestart"] is False, status
        assert status[0]["current"] == "${demoClosure}", status
        host.succeed("nix-gantry status | grep -q '^demo '")

        # Re-running against an unchanged manifest is a no-op stage (same
        # store path): it completes without error and leaves demo running.
        demo_started = host.succeed("systemctl show -P ExecMainStartTimestampMonotonic container@demo.service").strip()
        host.succeed("nix-gantry update demo")
        demo_now = host.succeed("systemctl show -P ExecMainStartTimestampMonotonic container@demo.service").strip()
        assert demo_started == demo_now, f"unchanged running demo was restarted ({demo_started} -> {demo_now})"
        # `activate` is the explicit restart.
        host.succeed("nix-gantry activate demo")
        demo_now = host.succeed("systemctl show -P ExecMainStartTimestampMonotonic container@demo.service").strip()
        assert demo_started != demo_now, "nix-gantry activate did not restart demo"
        host.wait_for_unit("container@demo.service")

        # One generation, no `previous`: rollback must fail and leave demo running.
        host.fail("nix-gantry rollback demo")
        host.succeed("systemctl is-active container@demo.service")
        # Nor may it "roll back" to a previous link that is the current closure.
        host.succeed("ln -sfn ${demoClosure} /var/lib/machines/demo/previous")
        host.fail("nix-gantry rollback demo")
        host.succeed("rm /var/lib/machines/demo/previous")

        # A closure that fails to start is rolled back via Nix profile generation.
        profile = "/nix/var/nix/profiles/containers/demo"
        host.succeed(f"nix-env --profile {profile} --set ${brokenClosure}")
        host.fail("nix-gantry activate demo")
        host.succeed(f"test $(readlink -f {profile}) = ${demoClosure}")
        host.wait_for_unit("container@demo.service")

        # Staging over a different closure roots `previous` under /nix/var/nix/gcroots/containers
        # and cleans up its temporary `/run/container-updater/gcroot-demo` link.
        host.succeed(f"nix-env --profile {profile} --set ${brokenClosure}")
        host.succeed("nix-gantry stage demo")
        host.succeed("test $(readlink -f /var/lib/machines/demo/previous) = ${brokenClosure}")
        host.succeed("test $(readlink -f /nix/var/nix/gcroots/containers/demo-previous) = ${brokenClosure}")
        host.fail("test -e /run/container-updater/gcroot-demo")

        # `demo-previous` keeps an otherwise unreferenced store path alive across `nix-store --gc`,
        # while activation reconciles stale `*-previous` roots for removed containers.
        kept = host.succeed("echo kept > /tmp/kept && nix-store --add /tmp/kept").strip()
        stale = host.succeed("echo stale > /tmp/stale && nix-store --add /tmp/stale").strip()
        host.succeed(f"ln -sfn {kept} /nix/var/nix/gcroots/containers/demo-previous")
        host.succeed(f"ln -sfn {stale} /nix/var/nix/gcroots/containers/removed-previous")
        host.succeed("nix-store --gc >/dev/null")
        host.succeed(f"test -e {kept} && test -e {stale}")
        host.succeed("/run/current-system/activate")
        host.fail("test -L /nix/var/nix/gcroots/containers/removed-previous")
        host.succeed("nix-store --gc >/dev/null")
        host.succeed(f"test -e {kept}")
        host.fail(f"test -e {stale}")

        # Fallback rollback via `previous` symlink (when older profile generations were GC'd)
        # must preserve `/var/lib/machines/demo/current -> profile` and recover even after
        # `container@demo.service` hits its 5-starts-per-15m burst limit.
        host.succeed("ln -sfn ${demoClosure} /var/lib/machines/demo/previous")
        host.succeed("ln -sfn ${demoClosure} /nix/var/nix/gcroots/containers/demo-previous")
        host.succeed(f"nix-env --profile {profile} --set ${brokenClosure}")
        host.succeed(f"nix-env --profile {profile} --delete-generations old")
        for _ in range(5):
            host.fail("systemctl restart container@demo.service")
        host.fail("nix-gantry activate demo")
        host.succeed(f"test $(readlink /var/lib/machines/demo/current) = {profile}")
        host.succeed(f"test $(readlink -f {profile}) = ${demoClosure}")
        host.wait_for_unit("container@demo.service")

        # Manual `nix-gantry rollback` also clears start-limit-hit before restarting.
        host.succeed(f"nix-env --profile {profile} --set ${brokenClosure}")
        for _ in range(5):
            host.fail("systemctl restart container@demo.service")
        host.succeed("nix-gantry rollback demo")
        host.wait_for_unit("container@demo.service")

        # The guest journal is forwarded to the host, readable by the
        # systemd-journal group, and keeps every boot of the ephemeral root:
        # one probe line per container boot, none lost or duplicated.

        def probe_boots():
            out = host.succeed(
                "runuser -u reader -- journalctl -D /var/log/containers/demo"
                " MESSAGE=gantry-journal-probe -o json --no-pager"
            )
            boots = [json.loads(l)["_BOOT_ID"] for l in out.splitlines() if l]
            assert len(boots) == len(set(boots)), f"duplicate probe lines: {boots}"
            return len(boots)

        def guest_boot_id():
            return (
                host.succeed("nixos-container run demo -- cat /proc/sys/kernel/random/boot_id")
                .strip()
                .replace("-", "")
            )

        cur_boot = guest_boot_id()
        host.wait_until_succeeds(
            f"runuser -u reader -- journalctl -D /var/log/containers/demo"
            f" MESSAGE=gantry-journal-probe _BOOT_ID={cur_boot} -q --no-pager | grep -q .",
            timeout=timedelta(seconds=120),
        )
        before = probe_boots()
        host.succeed("machinectl stop demo")
        host.wait_until_fails("systemctl is-active container@demo.service")
        host.succeed("systemctl start container@demo.service")
        host.wait_for_unit("container@demo.service")
        new_boot = guest_boot_id()
        assert new_boot != cur_boot, f"guest boot ID did not change: {new_boot}"
        host.wait_until_succeeds(
            f"runuser -u reader -- journalctl -D /var/log/containers/demo"
            f" MESSAGE=gantry-journal-probe _BOOT_ID={new_boot} -q --no-pager | grep -q .",
            timeout=timedelta(seconds=120),
        )
        assert probe_boots() == before + 1
        host.succeed(
            f"runuser -u reader -- journalctl -D /var/log/containers/demo"
            f" MESSAGE=gantry-journal-probe _BOOT_ID={cur_boot} -q --no-pager | grep -q ."
        )

        # With forwarding on, the guest still gets cgroup controllers delegated:
        # podman/crun inside need pids. journal-remote must not sit in the
        # unit's top cgroup, or nspawn can't enable them for payload/.
        cg = "/sys/fs/cgroup/machine.slice/container@demo.service"
        host.succeed(f"test -z \"$(cat {cg}/cgroup.procs)\"")
        host.succeed(f"grep -qw pids {cg}/payload/cgroup.controllers")
        host.succeed(f"grep -qw memory {cg}/payload/cgroup.controllers")

        # journal.maxUseFor overrides the default cap for this one container.
        host.succeed("grep -q -- '--forward-journal-max-use=64M' /etc/nixos-containers/demo.conf")

        # 3. Bulk `nix-gantry update` (0 args -> update-containers.service):
        #    (a) With unchanged manifest, leaves running `demo` un-restarted while starting stopped `cache`.
        host.succeed("rm -f /run/container-updater/changed-*")
        host.succeed("machinectl stop cache")
        host.wait_until_fails("systemctl is-active container@cache.service")
        demo_t0 = host.succeed("systemctl show -P ExecMainStartTimestampMonotonic container@demo.service").strip()
        host.succeed("nix-gantry update")
        demo_t1 = host.succeed("systemctl show -P ExecMainStartTimestampMonotonic container@demo.service").strip()
        assert demo_t0 == demo_t1, f"unchanged running demo was restarted ({demo_t0} -> {demo_t1})"
        host.wait_for_unit("container@cache.service")

        #    (b) With updated manifest, activates Phase 2 (`demo`) strictly before Phase 3 (`cache`),
        #        and skips `excludeFromUpdater` (`manual`) until explicitly requested.
        host.succeed("ln -sfn ${manifestV2} /run/gantry-manifest.json")
        host.succeed("nix-gantry update")
        host.succeed("test $(nixos-container run demo -- cat /etc/gantry-gen) = v2")
        host.succeed("test $(nixos-container run cache -- cat /etc/gantry-gen) = v2")
        p2_end = int(host.succeed("systemctl show -P ExecMainExitTimestampMonotonic update-container-activate@demo.service").strip())
        p3_start = int(host.succeed("systemctl show -P ExecMainStartTimestampMonotonic update-container-activate@cache.service").strip())
        assert p3_start >= p2_end, f"Phase 3 started ({p3_start}) before Phase 2 ended ({p2_end})"
        host.succeed("test $(readlink -f /var/lib/machines/manual/current) = ${demoClosure}")
        host.succeed("nix-gantry update manual")
        host.succeed("test $(nixos-container run manual -- cat /etc/gantry-gen) = v2")
      '';
    };

  # No network in VM tests, so the image is built here and loaded, not pulled.
  podman-run =
    let
      probeImage = pkgs.dockerTools.buildImage {
        name = "gantry-probe";
        tag = "latest";
        copyToRoot = [ pkgs.busybox ];
        config.Cmd = [
          "/bin/echo"
          "gantry-podman-probe"
        ];
      };
    in
    pkgs.testers.runNixOSTest {
      name = "nix-gantry-podman-run";
      nodes.host = {
        imports = [
          self.nixosModules.host
          self.nixosModules.updater
          (
            { config, ... }:
            self.lib.mkContainer {
              inherit config;
              name = "demo-podman";
              cfg = {
                ip = "10.233.1.3/24";
                hostBridge = "cbr0";
                hostDataDir = "/var/lib/demo-podman";
              };
              usesPodman = true;
              innerConfig = {
                system.stateVersion = "25.11";
                systemd.services.podman-probe = {
                  wantedBy = [ "multi-user.target" ];
                  serviceConfig.Type = "oneshot";
                  serviceConfig.RemainAfterExit = true;
                  path = [ "/run/current-system/sw" ];
                  script = ''
                    podman load -i ${probeImage}
                    podman run --rm --network=none localhost/gantry-probe:latest
                  '';
                };
              };
            }
          )
        ];
        services.nix-gantry.host = {
          enable = true;
          subnet = "10.233.1.0/24";
          hostAddress = "10.233.1.1";
          # Embedded in the host's closure, so no manifest is ever fetched.
          manifestUrl = "file:///nonexistent";
          excludeFromStandalone = [ "demo-podman" ];
          journal.forward = true;
        };
        virtualisation.memorySize = 2048;
        virtualisation.diskSize = 4096;
        networking.firewall.enable = false;
        system.stateVersion = "25.11";
      };
      testScript = ''
        from datetime import timedelta

        start_all()
        host.wait_for_unit("container@demo-podman.service", timeout=timedelta(seconds=300))
        host.wait_until_succeeds(
            "systemctl -M demo-podman is-active podman-probe.service",
            timeout=timedelta(seconds=120),
        )
        # The container's own output, from crun inside the nspawn container.
        # Forwarding is asynchronous, so the line can trail the unit state.
        host.wait_until_succeeds(
            "journalctl -D /var/log/containers/demo-podman --no-pager -o cat"
            " | grep -qx gantry-podman-probe",
            timeout=timedelta(seconds=60),
        )
      '';
    };

  datadir-ownership = pkgs.testers.runNixOSTest {
    name = "nix-gantry-datadir-ownership";
    nodes.host = {
      imports = [
        self.nixosModules.host
        self.nixosModules.updater
        (
          { config, ... }:
          self.lib.mkContainer {
            inherit config;
            name = "demo-data";
            cfg = {
              ip = "10.233.1.4/24";
              hostBridge = "cbr0";
              hostDataDir = "/var/lib/demo-data";
            };
            subDirs = [ "postgresql" ];
            bindMounts = {
              "/var/lib/demo" = {
                hostPath = "/var/lib/demo-data";
                isReadOnly = false;
              };
              "/var/lib/postgresql" = {
                hostPath = "/var/lib/demo-data/postgresql";
                isReadOnly = false;
              };
            };
            innerConfig = {
              system.stateVersion = "25.11";
              # ente's shape: StateDirectory owns the top dir, postgres a subdir.
              systemd.services.take-ownership = {
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                script = ''
                  chown 71:71 /var/lib/postgresql
                  chmod 0700 /var/lib/postgresql
                  chown 999:999 /var/lib/demo
                  chmod 0750 /var/lib/demo
                '';
              };
            };
          }
        )
      ];
      services.nix-gantry.host = {
        enable = true;
        subnet = "10.233.1.0/24";
        hostAddress = "10.233.1.1";
        manifestUrl = "file:///nonexistent";
        excludeFromStandalone = [ "demo-data" ];
      };
      networking.firewall.enable = false;
      system.stateVersion = "25.11";
    };
    testScript = ''
      from datetime import timedelta

      start_all()
      host.wait_for_unit("container@demo-data.service")

      def stat(path):
          return host.succeed(f"stat -c '%a %u %g' {path}").strip()

      top, pg = "/var/lib/demo-data", "/var/lib/demo-data/postgresql"
      # Fresh dirs get the configured owner and mode.
      assert stat(top) == "755 1000 100", stat(top)
      assert stat(pg) == "755 1000 100", stat(pg)

      host.wait_until_succeeds(
          "systemctl -M demo-data start take-ownership.service",
          timeout=timedelta(seconds=120),
      )
      assert stat(top) == "750 999 999", stat(top)
      assert stat(pg) == "700 71 71", stat(pg)

      # A host activation re-runs tmpfiles; it must not take the dirs back.
      host.succeed("systemctl restart systemd-tmpfiles-resetup.service")
      host.succeed("systemd-tmpfiles --create")
      assert stat(top) == "750 999 999", f"hostDataDir reset on activation: {stat(top)}"
      assert stat(pg) == "700 71 71", f"subDir reset on activation: {stat(pg)}"
    '';
  };

  # A name over 12 characters gets a shortened veth from nspawn; the spoof
  # table has to match that one, and VLAN-tagged frames must not slip past it.
  spoof-long-name = pkgs.testers.runNixOSTest {
    name = "nix-gantry-spoof-long-name";
    nodes.host = {
      imports = [
        self.nixosModules.host
        self.nixosModules.updater
        (
          { config, ... }:
          self.lib.mkContainer {
            inherit config;
            name = "spoof-long-name";
            cfg = {
              ip = "10.233.6.2/24";
              hostBridge = "cbr0";
            };
            innerConfig.system.stateVersion = "25.11";
          }
        )
      ];
      services.nix-gantry.host = {
        enable = true;
        subnet = "10.233.6.0/24";
        hostAddress = "10.233.6.1";
        manifestUrl = "file:///nonexistent";
        excludeFromStandalone = [ "spoof-long-name" ];
      };
      networking = {
        firewall.enable = false;
        interfaces.cbr0.ipv4.addresses = [
          {
            address = "10.233.6.1";
            prefixLength = 24;
          }
        ];
        vlans.cbr0v5 = {
          id = 5;
          interface = "cbr0";
        };
        interfaces.cbr0v5.ipv4.addresses = [
          {
            address = "10.233.7.1";
            prefixLength = 24;
          }
        ];
      };
      system.stateVersion = "25.11";
    };
    testScript = ''
      start_all()
      host.wait_for_unit("container@spoof-long-name.service")

      def run(cmd):
          return f"nixos-container run spoof-long-name -- {cmd}"

      # nspawn shortened the name (the full one is only an altname, which
      # iifname doesn't match); the table matches the shortened one.
      names = host.succeed("ip -o link | awk -F': ' '{print $2}' | cut -d@ -f1").split()
      veth = [n for n in names if n.startswith("vb-spoof-lo")]
      assert len(veth) == 1 and len(veth[0]) == 15, f"unexpected veth names: {names}"
      host.succeed("nft list table bridge zt-spoof-long-name-spoof | grep -q 'vb-spoof-lo\\*'")

      host.succeed(run("ping -c 1 -W 2 10.233.6.1"))

      host.succeed(run("ip addr add 10.233.6.9/24 dev eth0"))
      host.fail(run("ping -c 1 -W 2 -I 10.233.6.9 10.233.6.1"))

      # Tagged frames from the container's own address pass the ip/arp rules,
      # so only the VLAN rule stops them; deleting the table lets them through.
      host.succeed(run("ip link add link eth0 name eth0.5 type vlan id 5"))
      host.succeed(run("ip addr add 10.233.6.2/32 dev eth0.5"))
      host.succeed(run("ip link set eth0.5 up"))
      host.succeed(run("ip route add 10.233.7.1/32 dev eth0.5 src 10.233.6.2"))
      host.fail(run("ping -c 1 -W 2 10.233.7.1"))

      host.succeed(run("ping -c 1 -W 2 10.233.6.1"))

      # The blocked ping left a FAILED neighbour entry that answers at once.
      host.succeed("nft delete table bridge zt-spoof-long-name-spoof")
      host.succeed(run("ip neigh flush dev eth0.5"))
      host.wait_until_succeeds(run("ping -c 1 -W 2 10.233.7.1"))
    '';
  };

  health-rollback = pkgs.testers.runNixOSTest {
    name = "nix-gantry-health-rollback";
    nodes.host = {
      imports = [
        (mkHostNode {
          manifestUrl = "file://${manifestFile}";
          healthchecks.demo = ''
            if [ -e /run/hang-healthcheck ]; then sleep infinity & echo $! > /run/hang-pid; wait; fi
            systemctl -M "$CONTAINER" is-active --quiet health-marker.service
          '';
        })
      ];
      system.extraDependencies = [ unhealthyClosure ];
      # Keeps the failing activation short; the healthy boot needs far less.
      services.nix-gantry.updater.healthcheckTimeoutSec = 30;
      specialisation.no-rollback.configuration.services.nix-gantry.updater.autoRollback = false;
    };
    testScript = ''
      from datetime import timedelta

      start_all()
      host.wait_for_unit("multi-user.target")

      # The healthy closure passes its healthcheck.
      host.succeed("systemctl start --wait update-container@demo.service")
      host.succeed("systemctl -M demo is-active health-marker.service")

      # A closure that boots but never turns healthy fails activation and is
      # rolled back to the healthy one, which runs again.
      profile = "/nix/var/nix/profiles/containers/demo"
      host.succeed(f"nix-env --profile {profile} --set ${unhealthyClosure}")
      host.fail("systemctl start --wait update-container-activate@demo.service")
      host.succeed(f"test $(readlink -f {profile}) = ${demoClosure}")
      host.wait_for_unit("container@demo.service")
      host.wait_until_succeeds(
          "systemctl -M demo is-active health-marker.service",
          timeout=timedelta(seconds=60),
      )
      host.succeed("journalctl -u update-container-activate@demo.service -o cat --no-pager | grep -q 'Healthcheck FAILED'")
      host.succeed("journalctl -u update-container-activate@demo.service -o cat --no-pager | grep -q 'Rollback completed for demo'")

      # A healthcheck that hangs is killed when the budget runs out and the
      # rollback still runs: the unit fails by exit code, not by its timeout.
      host.succeed("systemctl reset-failed container@demo.service")
      host.succeed("touch /run/hang-healthcheck")
      host.succeed(f"nix-env --profile {profile} --set ${unhealthyClosure}")
      host.fail("systemctl start --wait update-container-activate@demo.service")
      host.succeed("test $(systemctl show -P Result update-container-activate@demo.service) = exit-code")
      host.succeed(f"test $(readlink -f {profile}) = ${demoClosure}")
      # The check did hang (a failed start would skip it), and its child is gone.
      host.succeed("test -s /run/hang-pid")
      host.fail("kill -0 $(cat /run/hang-pid)")
      host.fail("test -e /run/container-updater/changed-demo")

      # With autoRollback = false, failed activation exits non-zero and leaves the
      # failing closure selected for inspection without rolling back. changed-demo
      # stays, so the next update activates and checks it again.
      host.succeed("/run/current-system/specialisation/no-rollback/bin/switch-to-configuration test")
      host.succeed("rm -f /run/hang-healthcheck")
      host.succeed("systemctl reset-failed container@demo.service")
      host.succeed(f"nix-env --profile {profile} --set ${unhealthyClosure}")
      host.succeed("touch /run/container-updater/changed-demo")
      host.fail("systemctl start --wait update-container-activate@demo.service")
      host.succeed("test $(systemctl show -P Result update-container-activate@demo.service) = exit-code")
      host.wait_for_unit("container@demo.service")
      host.succeed(f"test $(readlink -f {profile}) = ${unhealthyClosure}")
      host.succeed("test -e /run/container-updater/changed-demo")
      host.succeed("nix-gantry status --json demo | grep -q '\"pendingRestart\": *true'")
    '';
  };

  bad-manifest = pkgs.testers.runNixOSTest {
    name = "nix-gantry-bad-manifest";
    nodes.host = mkHostNode { manifestUrl = "file:///run/test-manifest.json"; };
    testScript = ''
      start_all()
      host.wait_for_unit("multi-user.target")

      # 0. Activating before any closure is staged fails fast instead of waiting healthcheckTimeoutSec.
      host.fail("nix-gantry activate demo")
      host.succeed(
          "journalctl -u update-container-activate@demo.service -o cat --no-pager"
          " | grep -q 'has no staged closure'"
      )

      # 1. Missing manifest file: staging fails cleanly, nothing crash-loops.
      host.fail("systemctl start --wait update-container-stage@demo.service")
      host.succeed("systemctl is-failed update-container-stage@demo.service")
      host.fail("systemctl is-active container@demo.service")
      host.fail("test -e /var/lib/machines/demo/current")

      # The nightly run reports the failed stage instead of exiting 0.
      host.fail("systemctl start update-containers.service")

      # 2. Malformed JSON: jq rejects it, stage fails, current stays absent.
      host.succeed("printf '{not-json' > /run/test-manifest.json")
      host.fail("systemctl start --wait update-container-stage@demo.service")
      host.fail("test -e /var/lib/machines/demo/current")

      # 3. Valid JSON missing this container/arch: stage aborts with a clear message.
      host.succeed("printf '{\"rev\":\"r1\",\"systems\":{}}' > /run/test-manifest.json")
      host.fail("systemctl start --wait update-container-stage@demo.service")
      host.succeed(
          "journalctl -u update-container-stage@demo.service -o cat --no-pager"
          " | grep -q 'has no entry'"
      )
      host.fail("test -e /var/lib/machines/demo/current")

      # 4. Path traversal / non-store path in manifest is rejected before nix-store runs.
      host.succeed("printf '{\"rev\":\"r2\",\"systems\":{\"${system}\":{\"demo\":\"../../etc/passwd\"}}}' > /run/test-manifest.json")
      host.fail("systemctl start --wait update-container-stage@demo.service")
      host.succeed(
          "journalctl -u update-container-stage@demo.service -o cat --no-pager"
          " | grep -q 'Invalid store path'"
      )
      host.fail("test -e /var/lib/machines/demo/current")
    '';
  };

  # Pure eval-level check: the quickstart host evaluates as shipped. CI
  # otherwise only builds its factory half. The VM
  # variant, since that is what the README's `nixos-rebuild build-vm` builds.
  quickstart-eval =
    let
      example = (import ../examples/flake.nix).outputs {
        inherit (inputs) nixpkgs;
        nix-gantry = self;
      };
      inherit (example.nixosConfigurations.quickstart.config.system.build) vm;
    in
    pkgs.runCommand "nix-gantry-quickstart-eval-check" { } ''
      echo ${builtins.unsafeDiscardStringContext vm.drvPath} > $out
    '';

  podman-nesting =
    let
      built = self.lib.mkContainer {
        config = {
          services.nix-gantry.updater.containers = [ ];
        };
        name = "demo-podman";
        cfg = {
          ip = "10.233.2.2/24";
          hostBridge = "cbr0";
          hostDataDir = "/var/lib/demo-podman";
        };
        usesPodman = true;
      };
      c = built.containers.demo-podman;
      hasStorageMount = c.bindMounts ? "/var/lib/containers";
      hasBpf = builtins.elem "CAP_BPF" c.additionalCapabilities;
      hasFuseDevice = builtins.any (d: d.node == "/dev/fuse") c.allowedDevices;
      hasContainersSubdir = builtins.any (
        rule: lib.hasInfix "demo-podman/containers" rule
      ) built.systemd.tmpfiles.rules;
    in
    pkgs.runCommand "nix-gantry-podman-nesting-check" { } ''
      ${if hasStorageMount then "" else throw "usesPodman: missing /var/lib/containers bind mount"}
      ${
        if hasBpf then
          ""
        else
          throw "usesPodman: missing CAP_BPF (needed for crun's cgroup-v2 eBPF device management)"
      }
      ${if hasFuseDevice then "" else throw "usesPodman: missing /dev/fuse allowedDevice"}
      ${
        if hasContainersSubdir then
          ""
        else
          throw "usesPodman: missing tmpfiles rule pre-creating hostDataDir/containers"
      }
      touch $out
    '';

  # Pure eval-level check: the egress containment must let replies to
  # inbound connections out before it drops LAN-bound traffic, or a
  # contained container behind Caddy on another host answers nothing (502).
  egress-replies =
    let
      egressTable =
        extraCfg:
        (self.lib.mkContainer {
          config = {
            services.nix-gantry.updater.containers = [ ];
          };
          name = "demo-egress";
          cfg = {
            ip = "10.233.3.2/24";
            hostBridge = "cbr0";
            egress.restrictLan = true;
          }
          // extraCfg;
        }).networking.nftables.tables.zt-demo-egress-egress.content;
      content = egressTable { };
      position = needle: lib.stringLength (lib.head (lib.splitString needle content));
      replies = "ct state { established, related } accept";
      # A gateway outside the private ranges would miss the final drop.
      publicGateway = egressTable {
        gateway = "198.18.0.1";
        egress = {
          restrictLan = true;
          allowGateway = false;
        };
      };
      # No default route: no gateway rule, and evaluation still works.
      noGateway = egressTable { gateway = null; };
    in
    pkgs.runCommand "nix-gantry-egress-replies-check" { } ''
      ${if lib.hasInfix replies content then "" else throw "egress: no established/related accept"}
      ${
        if position replies < position "} drop" then
          ""
        else
          throw "egress: the LAN drop comes before the established/related accept"
      }
      ${
        if lib.hasInfix "ip daddr 10.233.3.1 accept" content then
          ""
        else
          throw "egress: the bridge gateway isn't accepted by default"
      }
      ${
        if lib.hasInfix "ip daddr 198.18.0.1 drop" publicGateway then
          ""
        else
          throw "egress: allowGateway = false doesn't drop a non-private gateway"
      }
      ${if lib.hasInfix "daddr null" noGateway then throw "egress: null gateway in a rule" else ""}
      touch $out
    '';

  tls-sidecar =
    let
      text = tlsInner.environment.etc."caddy-sidecar/Caddyfile".text;
      textNoV6 = tlsInnerNoV6.environment.etc."caddy-sidecar/Caddyfile".text;
      caddyfile = pkgs.writeText "Caddyfile" text;
      nft = tlsInner.networking.nftables.tables.zt-factory.content;
    in
    pkgs.runCommand "nix-gantry-tls-sidecar-check"
      {
        nativeBuildInputs = [
          pkgs.caddy
          pkgs.jq
        ];
      }
      ''
        ${
          if lib.length (lib.splitString "reject with icmpx type admin-prohibited" nft) == 3 then
            ""
          else
            throw "tls.airlock: output and forward chains must both reject"
        }
        ${
          if lib.hasInfix "[::1]" text && !(lib.hasInfix "[::1]" textNoV6) then
            ""
          else
            throw "tls upstream: [::1] must be bound exactly when IPv6 is on"
        }
        HOME=$TMPDIR caddy adapt --adapter caddyfile --config ${caddyfile} > adapted.json
        # Every :4000 listener must be loopback, and there must be one.
        jq -e '[.apps.http.servers[].listen[] | select(endswith(":4000"))]
          | length > 0 and all(. == "127.0.0.1:4000" or . == "[::1]:4000")' adapted.json \
          || { echo "upstream listener not loopback-only"; jq '[.apps.http.servers[].listen]' adapted.json; exit 1; }
        touch $out
      '';

  tls-mtls = pkgs.testers.runNixOSTest {
    name = "nix-gantry-tls-mtls";
    nodes.host = {
      imports = [
        self.nixosModules.host
        self.nixosModules.updater
        (mkTlsContainer "api"
          {
            ip = "10.233.5.3/24";
            # Needs nothing from the host, not even over the bridge.
            egress = {
              restrictLan = true;
              allowGateway = false;
            };
            tls = {
              enable = true;
              pkiDir = "/var/lib/test-pki";
              serverPort = 8080;
              allowedClients = [ "caller" ];
              airlock = true;
              upstreams = [
                {
                  name = "ext";
                  target = "198.51.100.3";
                  port = 4443;
                }
              ];
            };
          }
          {
            environment.systemPackages = [ pkgs.curl ];
            systemd.services.api = {
              wantedBy = [ "multi-user.target" ];
              script = ''
                mkdir -p /srv && echo api-says-hi > /srv/index.html
                exec ${pkgs.python3}/bin/python3 -m http.server 8080 --bind 127.0.0.1 --directory /srv
              '';
            };
          }
        )
        (mkTlsContainer "caller" {
          ip = "10.233.5.2/24";
          egress = {
            restrictLan = true;
            lanAllowlist = [
              "10.233.5.3"
              "192.168.99.3"
            ];
          };
          tls = {
            enable = true;
            pkiDir = "/var/lib/test-pki";
            serverPort = 0;
            upstreams = [
              {
                name = "api";
                target = "10.233.5.3";
                port = 4000;
              }
            ];
          };
        } { environment.systemPackages = [ pkgs.curl ]; })
      ];

      services.nix-gantry.host = {
        enable = true;
        subnet = "10.233.5.0/24";
        hostAddress = "10.233.5.1";
        manifestUrl = "file:///nonexistent";
        # Embedded, so .path is a real closure and they start at boot.
        excludeFromStandalone = [
          "api"
          "caller"
        ];
      };
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      networking = {
        firewall = {
          enable = true;
          filterForward = true;
          allowedTCPPorts = [ 8000 ]; # host service for the input-path checks
        };
        interfaces.cbr0.ipv4.addresses = [
          {
            address = "10.233.5.1";
            prefixLength = 24;
          }
        ];
      };
      systemd.tmpfiles.rules = [ "L+ /var/lib/test-pki - - - - ${testPki}" ];
      environment.systemPackages = [
        pkgs.curl
        pkgs.python3
      ];
      system.stateVersion = "25.11";
    };
    testScript = ''
      from datetime import timedelta

      start_all()
      host.wait_for_unit("container@api.service")
      host.wait_for_unit("container@caller.service")
      for c in ["api", "caller"]:
          host.wait_until_succeeds(
              f"nixos-container run {c} -- systemctl is-active mtls-sidecar",
              timeout=timedelta(seconds=60),
          )

      # Host nftables firewall and per-container egress containment are both loaded.
      host.succeed("nft list table inet nixos-fw")
      host.succeed("nft list table inet zt-caller-egress")
      host.succeed("nft list table inet zt-api-egress")

      pki = "${testPki}"
      api = f"curl -sS --max-time 5 --cacert {pki}/ca.crt --resolve api:443:10.233.5.3 https://api/"
      host.wait_until_succeeds(
          f"{api} --cert {pki}/certs/caller.crt --key {pki}/certs/caller.key | grep -q api-says-hi",
          timeout=timedelta(seconds=60),
      )

      # A container's own cert (no EKU) passes as a client cert, a foreign CA's doesn't.
      def refused(cmd, alert):
          out = host.fail(f"{cmd} 2>&1")
          assert alert in out, f"expected '{alert}', got: {out}"

      refused(api, "certificate required")
      refused(f"{api} --cert {pki}/certs/foreign.crt --key {pki}/certs/foreign.key", "unknown ca")

      # A cert from the right CA whose name isn't in allowedClients gets a 403.
      code = host.succeed(
          f"{api} -o /dev/null -w '%{{http_code}}' --cert {pki}/certs/other.crt --key {pki}/certs/other.key"
      )
      assert code == "403", f"unlisted client got {code}"

      # The caller's upstream presents its own cert; no container holds a shared client key.
      host.fail("nixos-container run caller -- test -e /etc/pki/internal/client.key")
      host.wait_until_succeeds(
          "nixos-container run caller -- curl -sS --max-time 5 http://127.0.0.1:4000/ | grep -q api-says-hi",
          timeout=timedelta(seconds=60),
      )

      # Routed peer netns holding RFC1918 (.2 blocked, .3 allowlisted) and public TEST-NET-2 (.2/.3).
      host.succeed(
          "ip netns add lanpeer"
          " && ip link add lan0 type veth peer name lan1 netns lanpeer"
          " && ip addr add 192.168.99.1/24 dev lan0"
          " && ip addr add 198.51.100.1/24 dev lan0"
          " && ip link set lan0 up"
          " && ip -n lanpeer link set lo up"
          " && ip -n lanpeer addr add 192.168.99.2/24 dev lan1"
          " && ip -n lanpeer addr add 192.168.99.3/24 dev lan1"
          " && ip -n lanpeer addr add 198.51.100.2/24 dev lan1"
          " && ip -n lanpeer addr add 198.51.100.3/24 dev lan1"
          " && ip -n lanpeer link set lan1 up"
          " && ip -n lanpeer route add 10.233.5.0/24 via 192.168.99.1 dev lan1"
          " && mkdir -p /tmp/lan-srv && echo lan-says-hi > /tmp/lan-srv/index.html"
          " && systemd-run --unit=lan-http80 ip netns exec lanpeer ${pkgs.python3}/bin/python3 -m http.server 80 --directory /tmp/lan-srv"
          " && systemd-run --unit=lan-http443 ip netns exec lanpeer ${pkgs.python3}/bin/python3 -m http.server 443 --directory /tmp/lan-srv"
      )
      host.wait_until_succeeds(
          "curl -fsS --max-time 2 http://192.168.99.3/ | grep -q lan-says-hi"
          " && curl -fsS --max-time 2 http://198.51.100.3:443/ | grep -q lan-says-hi",
          timeout=timedelta(seconds=15),
      )

      # `egress.lanAllowlist` permits routed 192.168.99.3 (+ established return traffic),
      # while non-allowlisted 192.168.99.2 is dropped and logged by zt-caller-egress.
      host.succeed("nixos-container run caller -- curl -fsS --max-time 5 http://192.168.99.3/ | grep -q lan-says-hi")
      host.fail("nixos-container run caller -- curl -sS --max-time 2 http://192.168.99.2/")
      host.wait_until_succeeds(
          "journalctl -k --no-pager | grep -q 'zt-caller-egress drop:'",
          timeout=timedelta(seconds=10),
      )

      # Root in the caller adds a second address: its bridge port drops that source,
      # so neither the blocked .2 nor the allowlisted .3 answers it.
      host.succeed("nixos-container run caller -- ip addr add 10.233.5.9/24 dev eth0")
      host.fail("nixos-container run caller -- curl -sS --max-time 2 --interface 10.233.5.9 http://192.168.99.2/")
      host.fail("nixos-container run caller -- curl -sS --max-time 2 --interface 10.233.5.9 http://192.168.99.3/")
      host.succeed("nixos-container run caller -- curl -fsS --max-time 5 http://192.168.99.3/ | grep -q lan-says-hi")

      # The host's own addresses go through input: restrictLan drops its LAN-side
      # address but keeps the bridge gateway, unless `allowGateway = false`.
      # Dual-stack, for the IPv6 check below.
      host.succeed("systemd-run --unit=host-http8000 ${pkgs.python3}/bin/python3 -m http.server 8000 --bind :: --directory /tmp/lan-srv")
      host.wait_until_succeeds("curl -fsS --max-time 2 http://10.233.5.1:8000/ | grep -q lan-says-hi", timeout=timedelta(seconds=15))
      host.succeed("nixos-container run caller -- curl -fsS --max-time 5 http://10.233.5.1:8000/ | grep -q lan-says-hi")
      host.fail("nixos-container run caller -- curl -sS --max-time 2 http://192.168.99.1:8000/")
      host.fail("nixos-container run api -- curl -sS --max-time 2 http://10.233.5.1:8000/")

      # The same host port over IPv6 link-local, which no `ip` rule matches.
      ll = host.succeed("ip -6 -o addr show dev cbr0 scope link | awk '{print $4}' | cut -d/ -f1").strip()
      assert ll.startswith("fe80:"), f"no link-local on cbr0: {ll!r}"
      host.succeed(f"curl -gfsS --max-time 2 'http://[{ll}%25cbr0]:8000/' | grep -q lan-says-hi")
      # Dropped silently, so curl times out (28).
      for c in ["caller", "api"]:
          host.succeed(f"rc=0; nixos-container run {c} -- curl -gsS --max-time 2 'http://[{ll}%25eth0]:8000/' >/dev/null 2>&1 || rc=$?; test \"$rc\" -eq 28")

      # `tls.airlock = true` on `api` permits its declared upstream target on :443,
      # while rejecting wrong ports or unlisted public IPs immediately.
      host.succeed("nixos-container run api -- curl -fsS --max-time 5 http://198.51.100.3:443/ | grep -q lan-says-hi")
      host.succeed("rc=0; nixos-container run api -- curl -sS --max-time 2 http://198.51.100.3:80/ >/dev/null 2>&1 || rc=$?; test \"$rc\" -eq 7")
      host.succeed("rc=0; nixos-container run api -- curl -sS --max-time 2 http://198.51.100.2:443/ >/dev/null 2>&1 || rc=$?; test \"$rc\" -eq 7")

      # Control for the IPv6 check: without the bridge-port table it gets through.
      host.succeed("nft delete table bridge zt-caller-spoof")
      host.wait_until_succeeds(
          f"nixos-container run caller -- curl -gfsS --max-time 2 'http://[{ll}%25eth0]:8000/' | grep -q lan-says-hi",
          timeout=timedelta(seconds=15),
      )
    '';
  };

  updater-timeouts =
    let
      evalTimeout =
        {
          startSec ? "90s",
          stopSec ? "150s",
          hcSec ? 60,
        }:
        let
          sys = inputs.nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.updater
              {
                containers.c1 = {
                  timeoutStartSec = startSec;
                  config.system.stateVersion = "25.11";
                };
                systemd.services."container@c1".serviceConfig.TimeoutStopSec = stopSec;
                services.nix-gantry.updater = {
                  enable = true;
                  manifestUrl = "https://example.invalid/manifest.json";
                  containers = [ "c1" ];
                  healthcheckTimeoutSec = hcSec;
                };
                system.stateVersion = "25.11";
              }
            ];
          };
        in
        {
          activate = sys.config.systemd.services."update-container-activate@".serviceConfig.TimeoutStartSec;
          rollback = sys.config.systemd.services."update-container-rollback@".serviceConfig.TimeoutStartSec;
        };
      # 15min (900) + 150s = 1050 restart; activate = 2*1050 + 60 + 60 = 2220; rollback = 1050 + 60 = 1110.
      podmanCase = evalTimeout {
        startSec = "15min";
        stopSec = "150s";
      };
      # Compound + sub-second rounding: "1h 30min" = 5400; "1500ms" rounds up to 2, floor is 90 -> 90.
      compoundCase = evalTimeout {
        startSec = "1h 30min";
        stopSec = "1500ms";
        hcSec = 30;
      };
      # Larger sub-second above floor: "90500ms" -> 91s start, "95000001us" -> 96s stop.
      subSecCase = evalTimeout {
        startSec = "90500ms";
        stopSec = "95000001us";
        hcSec = 10;
      };
      infStart = evalTimeout { startSec = "infinity"; };
      zeroStop = evalTimeout { stopSec = "0"; };
      badUnit = builtins.tryEval (
        builtins.seq (evalTimeout { startSec = "10fortnights"; }).activate true
      );
      badSyntax = builtins.tryEval (builtins.seq (evalTimeout { startSec = "bogus"; }).activate true);
    in
    pkgs.runCommandLocal "nix-gantry-updater-timeouts-check" { } ''
      ${
        if podmanCase.activate == 2220 && podmanCase.rollback == 1110 then
          ""
        else
          throw "updater-timeouts: expected 2220/1110, got ${toString podmanCase.activate}/${toString podmanCase.rollback}"
      }
      ${
        if
          compoundCase.activate == (2 * (5400 + 90) + 30 + 60) && compoundCase.rollback == (5400 + 90 + 60)
        then
          ""
        else
          throw "updater-timeouts: compound mismatch"
      }
      ${
        if subSecCase.activate == (2 * (91 + 96) + 10 + 60) && subSecCase.rollback == (91 + 96 + 60) then
          ""
        else
          throw "updater-timeouts: sub-second ceiling mismatch"
      }
      ${
        if infStart.activate == "infinity" && infStart.rollback == "infinity" then
          ""
        else
          throw "updater-timeouts: infinity start must make activate/rollback unbounded"
      }
      ${
        if zeroStop.activate == "infinity" && zeroStop.rollback == "infinity" then
          ""
        else
          throw "updater-timeouts: 0 stop must make activate/rollback unbounded"
      }
      ${
        if !badUnit.success && !badSyntax.success then
          ""
        else
          throw "updater-timeouts: invalid timeout did not throw"
      }
      touch $out
    '';

  host-persistence =
    let
      mkPersistEval =
        {
          forwardJournal ? true,
          # Point containerOptions at the presets' own namespace too.
          ownOptions ? true,
        }:
        (inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.default
            self.nixosModules.host-persistence
            (
              { config, lib, ... }:
              {
                options = {
                  my.containers = lib.mkOption {
                    type = lib.types.attrsOf lib.types.attrs;
                    default = { };
                  };
                  services.nix-gantry.containers = lib.mkOption {
                    type = lib.types.attrsOf lib.types.attrs;
                    default = { };
                  };
                  environment.persistence = lib.mkOption {
                    type = lib.types.attrsOf (
                      lib.types.submodule {
                        options.directories = lib.mkOption {
                          type = lib.types.listOf lib.types.anything;
                          default = [ ];
                        };
                      }
                    );
                    default = { };
                  };
                };
                config = lib.mkMerge [
                  {
                    fileSystems = {
                      "/" = {
                        device = "none";
                        fsType = "tmpfs";
                      };
                      "/mnt/data" = {
                        device = "/dev/sda1";
                        fsType = "ext4";
                      };
                      "/mnt/data/scratch" = {
                        device = "none";
                        fsType = "tmpfs";
                      };
                    };
                    services.nix-gantry = {
                      host = {
                        enable = true;
                        enablePersistence = true;
                        persistPath = "/persist";
                        subnet = "10.233.9.0/24";
                        hostAddress = "10.233.9.1";
                        manifestUrl = "https://example.invalid/manifest.json";
                        journal.forward = forwardJournal;
                        containerOptions = lib.mkIf ownOptions (
                          config.services.nix-gantry.containers // config.my.containers
                        );
                      };
                      containers.gantry-ns = {
                        enable = true;
                        ip = "10.233.9.6/24";
                        hostBridge = "cbr0";
                        hostDataDir = "/var/lib/gantry-ns";
                      };
                    };
                    my.containers = {
                      on-root = {
                        enable = true;
                        ip = "10.233.9.2/24";
                        hostBridge = "cbr0";
                        hostDataDir = "/var/lib/on-root";
                        dataDirOwner = 991;
                        dataDirGroup = 992;
                      };
                      on-disk = {
                        enable = true;
                        ip = "10.233.9.3/24";
                        hostBridge = "cbr0";
                        hostDataDir = "/mnt/data/on-disk";
                      };
                      on-nested-tmpfs = {
                        enable = true;
                        ip = "10.233.9.4/24";
                        hostBridge = "cbr0";
                        hostDataDir = "/mnt/data/scratch/nested";
                      };
                      disabled-one = {
                        enable = false;
                        ip = "10.233.9.5/24";
                        hostBridge = "cbr0";
                        hostDataDir = "/var/lib/disabled-one";
                      };
                    };
                    system.stateVersion = "25.11";
                  }
                  (self.lib.mkContainer {
                    inherit config;
                    name = "on-root";
                    cfg = config.my.containers.on-root;
                  })
                  (self.lib.mkContainer {
                    inherit config;
                    name = "on-disk";
                    cfg = config.my.containers.on-disk;
                  })
                  (self.lib.mkContainer {
                    inherit config;
                    name = "on-nested-tmpfs";
                    cfg = config.my.containers.on-nested-tmpfs;
                  })
                  (self.lib.mkContainer {
                    inherit config;
                    name = "gantry-ns";
                    cfg = config.services.nix-gantry.containers.gantry-ns;
                  })
                ];
              }
            )
          ];
        }).config.environment.persistence."/persist".directories;
      dirsWithJournal = mkPersistEval { };
      dirsNoJournal = mkPersistEval { forwardJournal = false; };
      dirsDefault = mkPersistEval { ownOptions = false; };
      expectedRoot = {
        directory = "/var/lib/on-root";
        mode = "0755";
        user = "991";
        group = "992";
      };
      expectedNested = {
        directory = "/mnt/data/scratch/nested";
        mode = "0755";
        user = "1000";
        group = "100";
      };
      expectedGantryNs = {
        directory = "/var/lib/gantry-ns";
        mode = "0755";
        user = "1000";
        group = "100";
      };
      mentionsDisk = builtins.any (
        d: (if builtins.isAttrs d then d.directory else d) == "/mnt/data/on-disk"
      ) dirsWithJournal;
      mentionsDisabled = builtins.any (
        d: (if builtins.isAttrs d then d.directory else d) == "/var/lib/disabled-one"
      ) dirsWithJournal;
    in
    pkgs.runCommandLocal "nix-gantry-host-persistence-check" { } ''
      ${
        if builtins.elem expectedRoot dirsWithJournal then
          ""
        else
          throw "host-persistence: missing /var/lib/on-root with 991:992"
      }
      ${
        if builtins.elem expectedNested dirsWithJournal then
          ""
        else
          throw "host-persistence: nested tmpfs under ext4 not persisted"
      }
      ${
        if builtins.elem expectedGantryNs dirsWithJournal then
          ""
        else
          throw "host-persistence: services.nix-gantry.containers entry missing under custom persistPath"
      }
      ${if !mentionsDisk then "" else throw "host-persistence: ext4 path must not be persisted"}
      ${
        if !mentionsDisabled then "" else throw "host-persistence: disabled container must not be persisted"
      }
      ${
        if
          builtins.elem "/var/log/containers" dirsWithJournal
          && !(builtins.elem "/var/log/containers" dirsNoJournal)
        then
          ""
        else
          throw "host-persistence: /var/log/containers must follow journal.forward"
      }
      ${
        if builtins.elem expectedGantryNs dirsDefault && !(builtins.elem expectedRoot dirsDefault) then
          ""
        else
          throw "host-persistence: containerOptions must default to services.nix-gantry.containers only"
      }
      touch $out
    '';

  option-helpers =
    let
      presetModule =
        { config, lib, ... }:
        {
          options.demo = {
            ip = lib.mkOption { type = lib.types.str; };
            hostBridge = lib.mkOption { type = lib.types.str; };
            gpuRenderNode = lib.mkOption { type = lib.types.str; };
            memoryLimit = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            memorySwapMax = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            cpuLimit = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
          }
          // self.lib.tlsOptions { inherit lib; }
          // self.lib.oidcOptions {
            inherit lib;
            defaultName = "demo-app";
            issuerUrl = "https://idp.example/.well-known/openid-configuration";
          }
          // self.lib.egressOptions { inherit lib; };

          config = lib.mkMerge [
            {
              demo = {
                ip = "10.233.8.2/24";
                hostBridge = "cbr0";
                gpuRenderNode = "/dev/dri/renderD128";
                memoryLimit = "2G";
                memorySwapMax = "0";
                cpuLimit = "200%";
                egress.lanAllowlist = [ "10.0.0.53" ];
              };
              system.stateVersion = "25.11";
            }
            (self.lib.mkContainer {
              inherit config;
              name = "demo";
              cfg = config.demo;
              secretsFile = "/run/keys/demo.env";
              secretsFilePath = "/etc/demo.env";
              enableGPU = true;
              enableAudio = true;
              enableVideo = true;
              enableUSB = true;
              additionalCapabilities = [ "CAP_NET_ADMIN" ];
              healthCheck = {
                cmd = "true";
                interval = "30s";
                timeout = "5s";
              };
              innerConfig =
                { pkgs, ... }:
                {
                  environment.etc."fn-probe".text = pkgs.hello.pname;
                };
            })
            (self.lib.mkContainer {
              inherit config;
              name = "nested";
              cfg = {
                ip = "10.233.8.3/24";
                hostBridge = "cbr0";
                privateUsers = "pick";
                extraAllowedDevices = [
                  {
                    node = "/dev/ttyACM0";
                    modifier = "rw";
                  }
                ];
                extraCapabilities = [ "CAP_SYS_TIME" ];
              };
              enableNesting = true;
              healthCheck = "curl -fsS http://127.0.0.1/health";
            })
          ];
        };
      evaluated =
        (inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [ presetModule ];
        }).config;
      c = evaluated.containers.demo;
      nested = evaluated.containers.nested;
      svc = evaluated.systemd.services."container@demo".serviceConfig;
      nft = evaluated.networking.nftables.tables.zt-demo-egress.content;
      pos = needle: lib.stringLength (lib.head (lib.splitString needle nft));

      # oidcOptions without `issuerUrl` default must require the consumer to set it.
      oidcRequiredMissing = builtins.tryEval (
        builtins.seq
          (inputs.nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              (
                { lib, ... }:
                {
                  options.app = self.lib.oidcOptions {
                    inherit lib;
                    defaultName = "app";
                  };
                  config.system.stateVersion = "25.11";
                }
              )
            ];
          }).config.app.oidc.issuerUrl
          true
      );

      # Assertion checks on invalid TLS configs inside the guest evaluation.
      failedTlsAssertions =
        tlsOverride:
        let
          guestCfg =
            (inputs.nixpkgs.lib.nixosSystem {
              inherit system;
              modules = [
                (
                  { config, ... }:
                  {
                    inherit
                      (self.lib.mkContainer {
                        inherit config;
                        name = "bad-tls";
                        cfg = {
                          ip = "10.233.8.9/24";
                          hostBridge = "cbr0";
                          # Omit serverPort on the base raw attrset to exercise the
                          # default fallback in lib/factory.nix.
                          tls = {
                            enable = true;
                          }
                          // tlsOverride;
                        };
                      })
                      containers
                      ;
                    system.stateVersion = "25.11";
                  }
                )
              ];
            }).config.containers.bad-tls.config;
        in
        builtins.filter (a: !a.assertion) guestCfg.assertions;
      dupPortFails =
        failedTlsAssertions {
          upstreams = [
            {
              name = "a";
              target = "10.233.8.10";
              port = 5000;
            }
            {
              name = "b";
              target = "10.233.8.11";
              port = 5000;
            }
          ];
        } != [ ];
      inboundCollisionFails =
        failedTlsAssertions {
          serverPort = 8080;
          upstreams = [
            {
              name = "a";
              target = "10.233.8.10";
              port = 8080;
            }
          ];
        } != [ ];
      port443CollisionFails =
        failedTlsAssertions {
          serverPort = 8080;
          upstreams = [
            {
              name = "a";
              target = "10.233.8.10";
              port = 443;
            }
          ];
        } != [ ];
      clientsWithoutServerFails =
        failedTlsAssertions {
          allowedClients = [ "caller" ];
          upstreams = [
            {
              name = "a";
              target = "10.233.8.10";
              port = 5000;
            }
          ];
        } != [ ];

      # mkContainer input assertion guards.
      mkFail =
        args:
        builtins.any (a: !a.assertion)
          (self.lib.mkContainer (
            {
              config = { };
              name = "bad";
              cfg = {
                ip = "10.233.8.2/24";
                hostBridge = "cbr0";
              };
            }
            // args
          )).assertions;
      inputGuardsWork =
        mkFail { name = "_db"; }
        && mkFail { name = "-flag"; }
        && mkFail {
          cfg = {
            hostBridge = "cbr0";
          };
        }
        && mkFail {
          cfg = {
            ip = "10.233.8.2";
            hostBridge = "cbr0";
          };
        }
        && mkFail {
          cfg = {
            ip = "10.233.8/24";
            hostBridge = "cbr0";
          };
        }
        && mkFail {
          cfg = {
            ip = "10.233.8.2/24";
          };
        }
        && mkFail { enableGPU = true; }
        && mkFail { usesPodman = true; }
        && mkFail { subDirs = [ "db" ]; }
        && mkFail {
          cfg = {
            ip = "10.233.8.2/24";
            hostBridge = "cbr0";
            hostDataDir = "/var/lib/bad";
          };
          subDirs = [ ".." ];
        }
        && mkFail {
          cfg = {
            ip = "10.233.8.2/24";
            hostBridge = "cbr0";
            hostDataDir = "/var/lib/bad";
          };
          subDirs = [ "nested/dir" ];
        };
    in
    pkgs.runCommandLocal "nix-gantry-option-helpers-check" { } ''
      ${
        if evaluated.demo.oidc.clientId == "demo-app" && !oidcRequiredMissing.success then
          ""
        else
          throw "oidcOptions: default clientId or missing-issuerUrl check failed"
      }
      ${
        if evaluated.demo.egress.restrictLan then
          ""
        else
          throw "egressOptions: restrictLan must default to true"
      }
      ${
        if c.bindMounts ? "/etc/demo.env" then "" else throw "mkContainer: custom secretsFilePath missing"
      }
      ${
        if
          c.bindMounts ? "/dev/dri"
          && c.bindMounts ? "/dev/snd"
          && c.bindMounts ? "/dev/video0"
          && c.bindMounts ? "/dev/bus/usb"
        then
          ""
        else
          throw "mkContainer: hardware bindMounts missing"
      }
      ${
        if svc.MemoryMax == "2G" && svc.MemorySwapMax == "0" && svc.CPUQuota == "200%" then
          ""
        else
          throw "mkContainer: resource limits mismatch"
      }
      ${
        if
          c.config.systemd.timers."demo-healthcheck".timerConfig.OnUnitActiveSec == "30s"
          && c.config.environment.etc."fn-probe".text == "hello"
          && builtins.elem "CAP_NET_ADMIN" c.additionalCapabilities
        then
          ""
        else
          throw "mkContainer: healthCheck / function innerConfig / additionalCapabilities mismatch"
      }
      ${
        if
          nested.privateUsers == "pick"
          && nested.timeoutStartSec == "90s"
          && nested.bindMounts ? "/dev/fuse"
          && builtins.elem "CAP_BPF" nested.additionalCapabilities
          && builtins.elem "CAP_SYS_TIME" nested.additionalCapabilities
          && builtins.any (d: d.node == "/dev/ttyACM0") nested.allowedDevices
          && nested.config.systemd.timers."nested-healthcheck".timerConfig.OnUnitActiveSec == "1m"
          && nested.config.systemd.services."nested-healthcheck".serviceConfig.TimeoutSec == "15s"
        then
          ""
        else
          throw "mkContainer: enableNesting / string healthCheck / extra caps & devices mismatch"
      }
      ${
        if pos "ip daddr 10.0.0.53 accept" < pos "} drop" then
          ""
        else
          throw "egress: lanAllowlist must precede drop"
      }
      ${
        if dupPortFails && inboundCollisionFails && port443CollisionFails && clientsWithoutServerFails then
          ""
        else
          throw "tls assertions failed to catch invalid port/client config"
      }
      ${if inputGuardsWork then "" else throw "mkContainer input assertions failed to reject bad args"}
      touch $out
    '';

  module-options =
    let
      hostEval =
        (inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.default
            (
              { config, ... }:
              lib.mkMerge [
                {
                  services.nix-gantry = {
                    host = {
                      enable = true;
                      subnet = "10.233.7.0/24";
                      hostAddress = "10.233.7.1";
                      manifestUrl = "https://example.invalid/manifest.json";
                      excludeFromUpdater = [ "manual" ];
                    };
                    updater.activateLast = [ "cache" ];
                  };
                  system.stateVersion = "25.11";
                }
                (self.lib.mkContainer {
                  inherit config;
                  name = "app";
                  cfg = {
                    ip = "10.233.7.2/24";
                    hostBridge = "cbr0";
                  };
                })
                (self.lib.mkContainer {
                  inherit config;
                  name = "cache";
                  cfg = {
                    ip = "10.233.7.3/24";
                    hostBridge = "cbr0";
                  };
                })
                (self.lib.mkContainer {
                  inherit config;
                  name = "manual";
                  cfg = {
                    ip = "10.233.7.4/24";
                    hostBridge = "cbr0";
                  };
                })
              ]
            )
          ];
        }).config;

      customGuestEval =
        (inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            (
              { config, ... }:
              {
                inherit
                  (self.lib.mkContainer {
                    inherit config;
                    name = "custom";
                    cfg = {
                      ip = "10.233.7.9/24";
                      hostBridge = "cbr0";
                      nameservers = [ "9.9.9.9" ];
                      gateway = "10.233.7.254";
                      enableAvahi = false;
                      tls = {
                        enable = true;
                        pkiDir = "/etc/custom-pki";
                        serverPort = 8080;
                      };
                    };
                  })
                  containers
                  ;
                system.stateVersion = "25.11";
              }
            )
          ];
        }).config.containers.custom;

      # TLS without pkiDir has no fallback path.
      missingPkiDirFails =
        !(builtins.tryEval
          (inputs.nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              (
                { config, ... }:
                {
                  inherit
                    (self.lib.mkContainer {
                      inherit config;
                      name = "no-pki";
                      cfg = {
                        ip = "10.233.7.10/24";
                        hostBridge = "cbr0";
                        tls = {
                          enable = true;
                          serverPort = 8080;
                        };
                      };
                    })
                    containers
                    ;
                  system.stateVersion = "25.11";
                }
              )
            ];
          }).config.containers.no-pki.bindMounts."/etc/pki/internal/ca.crt".hostPath
        ).success;

      badContainerNameFails =
        builtins.any
          (
            a:
            !a.assertion
            && inputs.nixpkgs.lib.hasInfix "services.nix-gantry.updater.containers entries must match" a.message
          )
          (inputs.nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.updater
              {
                services.nix-gantry.updater = {
                  enable = true;
                  manifestUrl = "https://example.invalid/manifest.json";
                  containers = [ "_db" ];
                };
                system.stateVersion = "25.11";
              }
            ];
          }).config.assertions;

      bulkScript = hostEval.systemd.services.update-containers.script;
    in
    pkgs.runCommandLocal "nix-gantry-module-options-check" { } ''
      ${if badContainerNameFails then "" else throw "module-options: _db container name was not rejected"}
      ${if missingPkiDirFails then "" else throw "module-options: tls without pkiDir must fail"}
      ${
        if
          hostEval.services.nix-gantry.host.enable
          && hostEval.networking.nftables.enable
          &&
            hostEval.services.nix-gantry.updater.containers == [
              "app"
              "cache"
              "manual"
            ]
          && hostEval.services.nix-gantry.updater.excludeFromNightly == [ "manual" ]
          && hostEval.services.nix-gantry.updater.activateLast == [ "cache" ]
        then
          ""
        else
          throw "module-options: services.nix-gantry.host / updater wiring failed"
      }
      ${
        if
          lib.hasInfix "PHASE2_CONTAINERS=(app)" bulkScript
          && lib.hasInfix "PHASE3_CONTAINERS=(cache)" bulkScript
          && !(lib.hasInfix "manual" bulkScript)
        then
          ""
        else
          throw "module-options: activateLast / excludeFromUpdater partitioning mismatch: ${bulkScript}"
      }
      ${
        if !(customGuestEval.config.nixpkgs.config.allowUnfree or false) then
          ""
        else
          throw "module-options: mkContainer must not force allowUnfree inside guests"
      }
      ${
        if
          customGuestEval.config.networking.nameservers == [ "9.9.9.9" ]
          && customGuestEval.config.networking.defaultGateway.address == "10.233.7.254"
          && !customGuestEval.config.services.avahi.enable
          && customGuestEval.bindMounts."/etc/pki/internal/ca.crt".hostPath == "/etc/custom-pki/ca.crt"
        then
          ""
        else
          throw "module-options: custom guest overrides (DNS/gateway/avahi/pkiDir) failed"
      }
      touch $out
    '';

  publish-manifest-cli =
    let
      pkg = self.packages.${system}.nix-gantry;
      # What each fake cache holds: path -> info. cache-a answers like old Nix
      # (a list), the others with a path -> info|null map.
      storePath = n: "/nix/store/0000000000000000000000000000000${n}";
      info = refs: { references = map storePath refs; };
      cacheA = {
        ${storePath "1-good"} = info [
          "1-good"
          "2-dep"
        ];
        ${storePath "5-partial"} = info [
          "5-partial"
          "6-dep2"
        ];
        # Unsigned here; cache-b has a signed copy.
        ${storePath "6-dep2"} = info [ ];
      };
      cacheB = {
        ${storePath "2-dep"} = info [ ];
        ${storePath "6-dep2"} = info [ ];
      };
      # An unsigned copy of `good` that leaves out its dependency.
      cacheLiar = {
        ${storePath "1-good"} = info [ "1-good" ];
      };
      cacheDb = pkgs.writeText "caches.json" (
        builtins.toJSON {
          "https://cache-a.example" = cacheA;
          "https://cache-b.example" = cacheB;
          "https://cache-liar.example" = cacheLiar;
        }
      );
      # nix-store as publish-manifest calls it: validity in one cache, and the
      # dry-run realise that lists a closure over several.
      mockNixStore = pkgs.writeShellScriptBin "nix-store" ''
        set -euo pipefail
        printf '%s\n' "nix-store $*" >> "$NIX_LOG"
        store=$2
        if [ "$1" = --check-validity ]; then
          # A local .drv from the batch eval: valid unless a GC took it.
          [[ "$2" != *4-broken.drv ]] || exit 1
          exit 0
        fi
        case "$3" in
          --check-validity)
            shift 4
            [ "$store" != https://down.invalid ] || exit 1
            jq -r --arg s "$store" '.[$s] as $db | $ARGS.positional[] | select($db[.] == null)' \
              ${cacheDb} --args "$@"
            ;;
          --realise)
            # Answers cached by an earlier run would hide a path pushed or
            # collected since: the cache must be this run's own.
            [[ "''${XDG_CACHE_HOME:-}" == "''${TMPDIR:-/tmp}"/* && -d "$XDG_CACHE_HOME" && "''${NIX_CACHE_HOME:-}" == "$XDG_CACHE_HOME/nix" ]] || {
              echo "dry-run with a narinfo cache from outside this run" >&2
              exit 1
            }
            # Wording a future Nix might print: nothing this CLI knows to read.
            if [[ "$8" == *cache-garbled.example* ]]; then
              printf '%s\n' "fetching these paths:" "  $5"
              exit 0
            fi
            if [[ "$8" == *cache-flaky.example* ]]; then
              printf '%s\n' "warning: disabling binary cache 'https://cache-flaky.example' for 60 seconds" \
                "don't know how to build these paths:" "  $5"
              exit 0
            fi
            if [[ "$8" == *cache-garbled-miss.example* ]]; then
              printf '%s\n' "don't know how to build these paths:" "    $5 (1.0 KiB)"
              exit 0
            fi
            # $5 target, $8 substituters; the first one that has a path answers for it.
            jq -r --arg t "$5" --arg subs "$8" '
              ($subs | split(" ")) as $subs
              | . as $all
              | def info($p): first($subs[] | $all[.][$p] // empty) // null;
              {todo: [$t], seen: {}}
              | until(.todo == [];
                  .todo[0] as $p | .todo |= .[1:]
                  | if .seen | has($p) then . else
                      info($p) as $i | .seen[$p] = ($i != null) | .todo += ($i.references // [])
                    end)
              | .seen | to_entries
              | (map(select(.value) | .key)) as $have | (map(select(.value | not) | .key)) as $miss
              | (if ($have | length) == 1 then "this path will be fetched (1.0 KiB download, 1.0 KiB unpacked):"
                 elif ($have | length) > 1 then "these \($have | length) paths will be fetched (1.0 KiB download, 1.0 KiB unpacked):"
                 else empty end),
                ($have[] | "  " + .),
                (if ($miss | length) > 0 then "don\u0027t know how to build these paths:" else empty end),
                ($miss[] | "  " + .)
            ' ${cacheDb}
            ;;
          *)
            echo "unexpected mock nix-store call: $*" >&2
            exit 99
            ;;
        esac
      '';
      mockNix = pkgs.writeShellScriptBin "nix" ''
        set -euo pipefail
        # One line per call: --apply expressions span several.
        printf '%s\n' "''${*//$'\n'/ }" >> "$NIX_LOG"
        case "$1 $2" in
          "eval --json")
            case "$5" in
              *attrNames*)
                echo '["good","partial-sig","broken-build","uncached"]'
                ;;
              *)
                case "$3" in
                  *standalone-host*)
                    echo '{"standalone":{"out":"/var/lib/machines/standalone/current","drv":null}}'
                    ;;
                  # An error tryEval can't catch: the CLI falls back to one eval each.
                  *one-by-one*) exit 1 ;;
                  *)
                    jq -n '{
                      good: {out: "${storePath "1-good"}", drv: "${storePath "1-good"}.drv", output: "out"},
                      "partial-sig": {out: "${storePath "5-partial"}", drv: "${storePath "5-partial"}.drv", output: "out"},
                      "broken-build": {out: "${storePath "4-broken"}", drv: "${storePath "4-broken"}.drv", output: "out"},
                      uncached: {out: "${storePath "3-uncached"}", drv: "${storePath "3-uncached"}.drv", output: "out"},
                      throws: null
                    }'
                    ;;
                esac
                ;;
            esac
            ;;
          "eval --raw")
            case "$3" in
              *'"good"'*) echo "${storePath "1-good"}" ;;
              *'"partial-sig"'*) echo "${storePath "5-partial"}" ;;
              *'"broken-build"'*) echo "${storePath "4-broken"}" ;;
              *'"uncached"'*) echo "${storePath "3-uncached"}" ;;
              *) exit 1 ;;
            esac
            ;;
          "build --no-link")
            case "$3" in
              *broken*) exit 1 ;;
              *) exit 0 ;;
            esac
            ;;
          "path-info --recursive")
            case "$3" in
              *-good)
                printf '%s\n' "${storePath "1-good"}" "${storePath "2-dep"}"
                ;;
              *-partial)
                printf '%s\n' "${storePath "5-partial"}" "${storePath "6-dep2"}"
                ;;
              *-uncached)
                echo "${storePath "3-uncached"}"
                ;;
            esac
            ;;
          "path-info --store")
            [ -z "''${MOCK_NO_REFERENCES:-}" ] || exit 1
            if [ -n "''${MOCK_NO_REFERENCES_FIELD:-}" ]; then
              # A Nix that renamed or moved the field.
              shift 4
              [ "$1" != --json-format ] || shift 2
              jq -n '$ARGS.positional | map({key: ., value: {narSize: 1}}) | from_entries' --args "$@"
              exit 0
            fi
            store=$3
            shift 4
            if [ "$1" = --json-format ]; then
              # Nix before 2.35 doesn't know the flag.
              [ -z "''${MOCK_OLD_NIX:-}" ] || exit 1
              shift 2
            fi
            if [ "$store" = https://cache-a.example ]; then
              # Old Nix: a list of {path, ...} objects.
              jq --arg s "$store" '.[$s] as $db | $ARGS.positional | map({path: .} + $db[.])' \
                ${cacheDb} --args "$@"
            else
              jq --arg s "$store" '.[$s] as $db | $ARGS.positional | map({key: ., value: $db[.]}) | from_entries' \
                ${cacheDb} --args "$@"
            fi
            ;;
          "store info")
            [[ "$4" != https://down.invalid ]]
            ;;
          "store verify")
            if [[ "$*" != *"trusted:good"* ]]; then
              exit 1
            fi
            if [[ "$*" == *"cache-a.example"* && "$*" == *"00000000000000000000000000000006-dep2"* ]]; then
              exit 1
            fi
            if [[ "$*" == *"cache-liar.example"* ]]; then
              exit 1
            fi
            exit 0
            ;;
          *)
            echo "unexpected mock nix call: $*" >&2
            exit 99
            ;;
        esac
      '';
      mockSystemctl = pkgs.writeShellScriptBin "systemctl" ''
        echo "$*" >> "$SYSTEMCTL_LOG"
      '';
    in
    pkgs.runCommandLocal "nix-gantry-publish-manifest-cli-check"
      {
        nativeBuildInputs = [
          mockNix
          mockNixStore
          mockSystemctl
          pkgs.bash
          pkgs.coreutils
          pkgs.jq
        ];
      }
      ''
        SCRIPT=${../bin/nix-gantry.sh}
        # Set by the caller: the run must override it too.
        export NIX_CACHE_HOME="$PWD/shared-cache"
        export SYSTEMCTL_LOG="$PWD/systemctl.log"
        export NIX_LOG="$PWD/nix.log"

        # 1. Packaged CLI binaries: --version, --help on every subcommand, and argument guards.
        ${pkg}/bin/nix-gantry --version | grep -qx "nix-gantry ${pkg.version}"
        ${pkg}/bin/nix-gantry --help | grep -q "publish-manifest"
        ${pkg}/bin/publish-manifest --version | grep -qx "nix-gantry ${pkg.version}"
        ${pkg}/bin/publish-manifest --help | grep -q -- "--flake-ref"
        for sub in status stage activate update rollback; do
          ${pkg}/bin/nix-gantry "$sub" --help | grep -q "Usage:"
        done
        if ${pkg}/bin/publish-manifest --flake-ref >/dev/null 2>&1; then
          echo "dangling --flake-ref unexpectedly succeeded" >&2
          exit 1
        fi
        for bad in "" "bogus" "status --unknown" "status --root" "stage" "activate" "rollback" "rollback a b" \
                   "status ../evil" "stage a/b" "activate -flag" "update bad;name" "rollback ../evil"; do
          # shellcheck disable=SC2086
          if bash "$SCRIPT" $bad >/dev/null 2>&1; then
            echo "invalid CLI invocation '$bad' unexpectedly succeeded" >&2
            exit 1
          fi
        done

        # Unit action dispatch (stage, activate, bulk/targeted update, rollback).
        : > "$SYSTEMCTL_LOG"
        bash "$SCRIPT" stage alpha beta
        bash "$SCRIPT" activate alpha
        bash "$SCRIPT" update
        bash "$SCRIPT" update alpha
        bash "$SCRIPT" rollback alpha
        diff -u - "$SYSTEMCTL_LOG" <<'EOF'
        start --wait update-container-stage@alpha.service
        start --wait update-container-stage@beta.service
        start --wait update-container-activate@alpha.service
        start --wait update-containers.service
        start --wait update-container@alpha.service
        start --wait update-container-rollback@alpha.service
        EOF

        # Empty-host `status` (table and --json) + `/etc/nixos-containers/*.conf` discovery.
        mkdir -p empty-root
        ${pkg}/bin/nix-gantry status --root empty-root | grep -qx "No nix-gantry containers found."
        ${pkg}/bin/nix-gantry status --json --root empty-root | jq -e '. == []'

        mkdir -p root/etc/nixos-containers root/nix/var/nix/profiles/containers root/var/lib/machines/app root/run/container-updater
        touch root/etc/nixos-containers/unstaged.conf
        mkdir -p root/target-cur root/target-prev
        ln -s "$PWD/root/target-cur" root/nix/var/nix/profiles/containers/app-1-link
        ln -s app-1-link root/nix/var/nix/profiles/containers/app
        ln -s "$PWD/root/nix/var/nix/profiles/containers/app" root/var/lib/machines/app/current
        ln -s "$PWD/root/target-prev" root/var/lib/machines/app/previous
        touch root/run/container-updater/changed-app
        ${pkg}/bin/nix-gantry status --json --root root > status.json
        jq -e '
          length == 2
          and .[0].name == "app" and .[0].pendingRestart == true
          and (.[0].current | endswith("/target-cur")) and (.[0].previous | endswith("/target-prev"))
          and .[1].name == "unstaged" and .[1].pendingRestart == false
          and .[1].current == null and .[1].previous == null
        ' status.json
        ${pkg}/bin/nix-gantry status --root root | grep -E '^unstaged +unknown +no +-$' >/dev/null

        # 2. Missing required flags and unknown flags must fail.
        if bash "$SCRIPT" publish-manifest --flake-ref . >/dev/null 2>&1; then
          echo "missing required args unexpectedly succeeded" >&2
          exit 1
        fi
        if bash "$SCRIPT" publish-manifest --unknown-flag >/dev/null 2>&1; then
          echo "unknown flag unexpectedly succeeded" >&2
          exit 1
        fi

        # 3. Passing a standalone host config (whose .path is /var/lib/machines/*) must fail loudly.
        if bash "$SCRIPT" publish-manifest --flake-ref . --config standalone-host --system x86_64-linux >/dev/null 2>standalone.err; then
          echo "standalone host .path unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "not a /nix/store path" standalone.err

        # 4. Multi-substituter union + per-path signature fallback (`partial-sig` has one unsigned
        #    path on cache-a that cache-b signs) passes `good` + `partial-sig`, skips `broken-build` and `uncached`.
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:good" > out.json
        jq -e '.["x86_64-linux"] == {
          "good": "/nix/store/00000000000000000000000000000001-good",
          "partial-sig": "/nix/store/00000000000000000000000000000005-partial"
        }' out.json

        # With cache-a alone, `partial-sig`'s unsigned dependency is rejected by per-path fallback.
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --substituter https://cache-a.example \
          --trusted-public-keys "trusted:good" > cache-a-only.json
        jq -e '.["x86_64-linux"] == {}' cache-a-only.json

        # 5. Untrusted key drops everything too.
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:wrong" > untrusted.json
        jq -e '.["x86_64-linux"] == {}' untrusted.json

        # 6. Unreachable substituter with unaccounted paths must exit non-zero (never publish {}).
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --substituter https://down.invalid > down.json 2>/dev/null; then
          echo "unreachable substituter unexpectedly succeeded" >&2
          exit 1
        fi

        # 8. --no-build reads the closures from the substituters, split across
        #    two caches here, and neither builds nor asks the local store.
        : > "$NIX_LOG"
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:good" > no-build.json
        jq -e '.["x86_64-linux"] == {
          "good": "/nix/store/00000000000000000000000000000001-good",
          "partial-sig": "/nix/store/00000000000000000000000000000005-partial"
        }' no-build.json
        if grep -E '^(build|path-info --recursive) ' "$NIX_LOG"; then
          echo "--no-build built or read the local store" >&2
          exit 1
        fi
        # One evaluation for all containers, none per container.
        test "$(grep -c '^eval ' "$NIX_LOG")" -eq 1

        # A closure they can't complete must not publish: `good` lacks its
        # dependency on cache-a alone, and a cache that is down fails the run.
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build --substituter https://cache-a.example > no-build-a.json 2>no-build-a.err
        jq -e '.["x86_64-linux"] == {
          "partial-sig": "/nix/store/00000000000000000000000000000005-partial"
        }' no-build-a.json
        grep -q "closure paths in no substituter, e.g. /nix/store/00000000000000000000000000000002-dep" no-build-a.err
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build --substituter https://cache-a.example \
          --substituter https://down.invalid >/dev/null 2>&1; then
          echo "--no-build with an unreachable substituter unexpectedly succeeded" >&2
          exit 1
        fi
        # Without a substituter there is nothing to read a closure from.
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build >/dev/null 2>no-build.err; then
          echo "--no-build without --substituter unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "needs at least one --substituter" no-build.err

        # 9. An unsigned copy listed first hides `good`'s dependency from the
        #    closure. The signed copy on cache-a still names it, so `good` is
        #    dropped; without keys the first copy's word is all there is.
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-liar.example \
          --substituter https://cache-a.example \
          --trusted-public-keys "trusted:good" > liar.json 2>liar.err
        jq -e '.["x86_64-linux"] == {}' liar.json
        MOCK_OLD_NIX=1 bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-liar.example \
          --substituter https://cache-a.example \
          --trusted-public-keys "trusted:good" 2>liar-old.err | jq -e '.["x86_64-linux"] == {}'
        grep -q "https://cache-a.example has references outside the closure, e.g. /nix/store/00000000000000000000000000000002-dep" liar-old.err

        # Dry-run output it can't read, or a references query that fails, ends
        # the run: neither may shrink the fragment quietly.
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build --substituter https://cache-garbled.example >/dev/null 2>garbled.err; then
          echo "unreadable dry-run output unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "can't read nix-store's dry-run output" garbled.err
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build --substituter https://cache-garbled-miss.example >/dev/null 2>garbled-miss.err; then
          echo "an unreadable list of missing paths unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "can't read nix-store's dry-run output" garbled-miss.err
        # A cache Nix gave up on mid-run answers the probe afterwards: still
        # a failed query, not a missing closure.
        if bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build --substituter https://cache-flaky.example >/dev/null 2>flaky.err; then
          echo "a cache that failed during the dry-run unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "a substituter failed during the dry-run" flaky.err
        if MOCK_NO_REFERENCES=1 bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:good" >/dev/null 2>no-refs.err; then
          echo "a failed references query unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "could not read references from https://cache-a.example" no-refs.err
        if MOCK_NO_REFERENCES_FIELD=1 bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:good" >/dev/null 2>no-refs-field.err; then
          echo "path-info entries without references unexpectedly succeeded" >&2
          exit 1
        fi
        grep -q "could not read references from https://cache-a.example" no-refs-field.err
        grep -q "https://cache-a.example has references outside the closure, e.g. /nix/store/00000000000000000000000000000002-dep" liar.err
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          --no-build \
          --substituter https://cache-liar.example \
          --substituter https://cache-a.example > liar-no-keys.json
        jq -e '.["x86_64-linux"] | has("good")' liar-no-keys.json

        # 10. When the single evaluation fails, each container is evaluated on
        #     its own and built from its attribute.
        : > "$NIX_LOG"
        bash "$SCRIPT" publish-manifest --flake-ref . --config one-by-one --system x86_64-linux \
          --substituter https://cache-a.example \
          --substituter https://cache-b.example \
          --trusted-public-keys "trusted:good" > one-by-one.json
        diff -u out.json one-by-one.json
        grep -q '^build --no-link \.#nixosConfigurations\.one-by-one\.config\.containers\."good"\.path ' "$NIX_LOG"

        # 11. Arguments after -- reach every nix eval and nix build.
        : > "$NIX_LOG"
        bash "$SCRIPT" publish-manifest --flake-ref . --config factory --system x86_64-linux \
          -- --override-input secrets path:./dummy > passthrough.json
        test "$(grep -cE '^(eval|build) ' "$NIX_LOG")" -eq \
          "$(grep -cE '^(eval|build) .* --override-input secrets path:\./dummy$' "$NIX_LOG")"
        grep -q '^build --no-link /nix/store/00000000000000000000000000000001-good\.drv^out ' "$NIX_LOG"
        # broken-build's .drv is gone (as after a GC), so it builds from the attribute.
        grep -q '^build --no-link \.#nixosConfigurations\.factory\.config\.containers\."broken-build"\.path ' "$NIX_LOG"

        touch $out
      '';

  container-parity =
    let
      parity = self.lib.containerParity;
      # `greeting` ends up in the closure, `hostDataDir` stays on the host.
      preset =
        { config, lib, ... }:
        let
          cfg = config.services.nix-gantry.containers.greeter;
        in
        {
          options.services.nix-gantry.containers.greeter = {
            enable = lib.mkEnableOption "greeter";
            greeting = lib.mkOption {
              type = lib.types.str;
              default = "hello";
            };
            hostDataDir = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
            };
            standaloneRunner = lib.mkOption {
              type = lib.types.bool;
              default = false;
            };
            # No default and left unset on both sides.
            token = lib.mkOption { type = lib.types.str; };
          }
          # TLS off: its pkiDir stays unset on both sides.
          // self.lib.tlsOptions { inherit lib; };
          config = lib.mkIf cfg.enable (
            self.lib.mkContainer {
              inherit config;
              name = "greeter";
              cfg = cfg // {
                ip = "10.233.10.2/24";
                hostBridge = "cbr0";
              };
              innerConfig.environment.etc.greeting.text = cfg.greeting;
            }
          );
        };
      factory = inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          preset
          {
            services.nix-gantry.containers.greeter.enable = true;
            system.stateVersion = "25.11";
          }
        ];
      };
      mkHost =
        greeting:
        inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.updater
            preset
            # Pulled too, but built without an option set: nothing to compare.
            (
              { config, ... }:
              self.lib.mkContainer {
                inherit config;
                name = "plain";
                cfg = {
                  ip = "10.233.10.3/24";
                  hostBridge = "cbr0";
                };
              }
            )
            {
              services.nix-gantry = {
                updater = {
                  enable = true;
                  manifestUrl = "https://example.invalid/manifest.json";
                  # oci-job has no nspawn container, so the updater drops it.
                  containers = [
                    "greeter"
                    "plain"
                    "oci-job"
                  ];
                };
                containers.greeter = {
                  enable = true;
                  inherit greeting;
                  hostDataDir = "/var/lib/greeter";
                  # The factory still has to build, not point at /var/lib/machines.
                  standaloneRunner = true;
                };
              };
              system.stateVersion = "25.11";
            }
          ];
        };
      check =
        greeting: known:
        parity.check {
          hosts.dev = mkHost greeting;
          inherit factory known;
        };
      drifted = check "hi" [ ];
      stale = parity.staleKnown {
        hosts.dev = mkHost "hello";
        known = [
          "dev/greeter"
          "dev/gone"
          "dev/oci-job"
          "nohost/greeter"
        ];
      };
    in
    pkgs.runCommandLocal "nix-gantry-container-parity-check" { } ''
      ${
        if check "hello" [ ] == [ ] then "" else throw "container-parity: host-side hostDataDir was flagged"
      }
      ${
        if
          lib.length drifted == 1
          && lib.hasInfix "dev/greeter" (lib.head drifted)
          && lib.hasInfix "greeting" (lib.head drifted)
          && !(lib.hasInfix "tls" (lib.head drifted))
          && !(lib.hasInfix "standaloneRunner" (lib.head drifted))
        then
          ""
        else
          throw "container-parity: a host-only greeting wasn't flagged: ${builtins.toJSON drifted}"
      }
      ${
        if check "hi" [ "dev/greeter" ] == [ ] then
          ""
        else
          throw "container-parity: a known pair was flagged"
      }
      ${
        if lib.length (check "hello" [ "dev/greeter" ]) == 1 then
          ""
        else
          throw "container-parity: a known pair that matches now wasn't reported"
      }
      ${
        if lib.length stale == 3 then
          ""
        else
          throw "container-parity: staleKnown should flag dev/gone, dev/oci-job and nohost/greeter: ${builtins.toJSON stale}"
      }
      touch $out
    '';

  options-doc-freshness =
    pkgs.runCommandLocal "nix-gantry-options-doc-freshness-check"
      { nativeBuildInputs = [ pkgs.diffutils ]; }
      ''
        diff -u ${../docs/OPTIONS.md} ${self.packages.${system}.options-doc}
        touch $out
      '';
}
