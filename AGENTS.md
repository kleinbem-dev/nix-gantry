# nix-gantry

Decoupled NixOS `systemd-nspawn` container delivery: CI builds and cache-verifies container closures once and publishes a manifest; hosts pull, atomically swap `/var/lib/machines/<name>/current`, and restart with zero Nix evaluation on the host. `CLAUDE.md` is a symlink to this file.

## Layout

| Path | What lives here |
|---|---|
| `flake.nix` | Exports `lib.{mkContainer,containerParity}`, `nixosModules.{default,updater,host,host-persistence}`, `packages.nix-gantry`, `apps`, and `checks`. |
| `lib/` | Pure Nix container factory (`factory.nix`), parity checker (`container-parity.nix`), and modular option schemas (`egress-options.nix`, `oidc-options.nix`, `tls-options.nix`). |
| `modules/` | Host-side NixOS modules: `updater.nix` (stage/activate/rollback systemd units), `host.nix` (bridge/firewall), and opt-in `host-persistence.nix` (impermanence). |
| `bin/nix-gantry.sh`, `package.nix` | CLI implementation (`publish-manifest`, `status`, `stage`, `activate`, `update`, `rollback`) and Nix derivation. |
| `tests/`, `examples/` | Evaluation/VM tests (`tests/default.nix`) and minimal runnable consumer flake (`examples/flake.nix`). |
| `docs/` | `OPTIONS.md`, `MKCONTAINER.md`, and `architecture.md`. |

## Conventions

- **Option-path agnostic:** `lib/factory.nix` (`lib.mkContainer`) must never read fleet-specific option paths; required host fields (`cfg.hostBridge`, `cfg.gpuRenderNode`) are passed explicitly.
- **Zero host evaluation:** Host-side `modules/updater.nix` and host subcommands of `bin/nix-gantry.sh` (`status`, `stage`, `activate`, `update`, `rollback`) rely strictly on `curl` + `nix-store --realise` against published manifests, never `nix eval` or `nix build` (only the CI-side `publish-manifest` subcommand evaluates/builds).
- **Versioning:** Pre-`1.0` (`0.MINOR` = breaking, `0.PATCH` = non-breaking); keep `CHANGELOG.md` and `docs/OPTIONS.md` in sync with module option changes.
- Run `nix flake check` before pushing.

## Protected paths (human review required)

Unattended runs must open `--draft` PRs without auto-merge for changes touching:
- `modules/updater.nix`, `modules/updater-ctl.nix`, `modules/host.nix` (container activation, rollback, and nftables egress/spoof rules)
- `lib/factory.nix`, `bin/nix-gantry.sh`, `package.nix`, `flake.nix`
- `.github/workflows/` and `AGENTS.md`
