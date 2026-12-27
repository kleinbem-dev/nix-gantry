# Architecture

High-level delivery pipeline, module boundaries, and invariants for `nix-gantry`.

## System Overview

```mermaid
flowchart LR
  Factory["CI Factory Build (lib/factory.nix)"] --> Cache["Binary Cache (Attic / Cachix)"]
  Factory --> Publish["publish-manifest (.github/workflows/publish-manifest.yaml)"]
  Publish --> Manifest["Cache-Verified JSON Manifest"]
  Manifest --> Stage["Host Stage Timer (modules/updater.nix + bin/nix-gantry.sh)"]
  Cache --> Stage
  Stage --> Symlink["/var/lib/machines/<name>/current"]
  Symlink --> Activate["Activate (Restart + Healthcheck + Rollback)"]
```

## Layout & Key Entry Points

| Path | Role | Key Entry Points |
|---|---|---|
| `flake.nix` | Flake interface exposing `lib`, `nixosModules`, `packages`, `apps`, and `checks`. | `flake.nix` |
| `lib/` | Container builder (`lib/factory.nix`), closure-parity check (`lib/container-parity.nix`), duration parser (`lib/duration.nix`), and shared option types (`lib/egress-options.nix`, `lib/oidc-options.nix`, `lib/tls-options.nix`). | `lib/factory.nix`, `lib/container-parity.nix`, `lib/duration.nix` |
| `modules/` | Host-side NixOS modules for pull-based staging/activation (`modules/updater.nix`, `modules/updater-ctl.nix`), networking/bridge (`modules/host.nix`), and opt-in impermanence (`modules/host-persistence.nix`). | `modules/updater.nix`, `modules/updater-ctl.nix`, `modules/host.nix`, `modules/host-persistence.nix` |
| `bin/nix-gantry.sh`, `bin/lib-publish.sh`, `package.nix` | Wrapped CLI implementing `publish-manifest` (`bin/lib-publish.sh`), `status`, `stage`, `activate`, `update`, and `rollback`. | `bin/nix-gantry.sh`, `bin/lib-publish.sh`, `package.nix` |
| `tests/`, `examples/` | NixOS checks (`tests/default.nix`) and standalone end-to-end example flake (`examples/flake.nix`). | `tests/default.nix`, `examples/flake.nix` |
| `docs/` | Generated option reference (`docs/OPTIONS.md`), `mkContainer` reference (`docs/MKCONTAINER.md`), and this overview. | `docs/OPTIONS.md`, `docs/MKCONTAINER.md` |

## Invariants

1. **Zero evaluation on target hosts:** Hosts realise pre-built store paths from binary caches via `bin/nix-gantry.sh` and never evaluate flakes during updates.
2. **Cache-verified manifests only:** `publish-manifest` verifies every closure path exists in the configured substituter before emitting a manifest.
3. **Atomic stage-then-activate with rollback:** Staging realises the closure and swaps `/var/lib/machines/<name>/current` without disturbing the running container; activation restarts the container onto the staged closure, runs health checks, and rolls back automatically on failure.
4. **Consumer-agnostic library:** `lib/factory.nix` never reads external fleet option paths, keeping `nix-gantry` reusable across unrelated NixOS configurations.
