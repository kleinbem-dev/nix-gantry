# `lib.mkContainer` reference

`lib.mkContainer` returns a NixOS config fragment for one systemd-nspawn
container. Merge the whole result into your host or preset (for example as
one element of `lib.mkMerge`), not only its `.containers`: it also sets the
`container@<name>` unit, tmpfiles rules, assertions and the host's nftables
tables.

```nix
# nix-gantry is the flake input, e.g. passed in `specialArgs`.
{ config, lib, nix-gantry, ... }:
let
  cfg = config.services.nix-gantry.containers.hello;
in
{
  options.services.nix-gantry.containers.hello = {
    enable = lib.mkEnableOption "hello";
    ip = lib.mkOption { type = lib.types.str; };
    hostBridge = lib.mkOption {
      type = lib.types.str;
      default = "cbr0";
    };
  }
  // nix-gantry.lib.egressOptions { inherit lib; };

  config = lib.mkIf cfg.enable (nix-gantry.lib.mkContainer {
    inherit config cfg;
    name = "hello";
    innerConfig = { services.nginx.enable = true; };
  });
}
```

To default fields like `hostBridge` for all your presets at once, wrap
`mkContainer`, as [`nix-presets`](https://github.com/kleinbem/nix-presets)
does.

## Arguments

| Argument | Default | Meaning |
|---|---|---|
| `name` | required | Container name, `[a-zA-Z0-9][a-zA-Z0-9_-]*`. Names over 12 characters must differ in their first 8 on one host (nspawn shortens the veth name). |
| `cfg` | required | The container's settings, usually its option set. Fields below. |
| `config` | required | The host's `config`. |
| `innerConfig` | `{ }` | NixOS config of the guest: a module or a function of the guest's module arguments. |
| `bindMounts` | `{ }` | Extra `containers.<name>.bindMounts`. |
| `timeout` | `"90s"` (`"15m"` with `usesPodman`) | Start timeout of `container@<name>`. |
| `enableNesting` | `false` | `/dev/fuse` and `CAP_SYS_ADMIN`, `CAP_MKNOD`, `CAP_SETFCAP`, `CAP_BPF`, for containers inside the container. |
| `usesPodman` | `false` | Podman inside nspawn: implies `enableNesting`, enables podman in the guest with `docker.io` as search registry, and keeps its storage in `<hostDataDir>/containers`. Needs `cfg.hostDataDir`. |
| `subDirs` | `[ ]` | One-level directories created under `cfg.hostDataDir` on the host, owned like it. Needs `cfg.hostDataDir`. |
| `secretsFile` | `null` | Host path of an env file, mounted read-only at `secretsFilePath`. |
| `secretsFilePath` | `"/run/secrets/<name>.env"` | Where `secretsFile` appears in the guest. |
| `enableGPU` | `false` | Passes `cfg.gpuRenderNode` and `/dev/dri` through. Needs `cfg.gpuRenderNode`. |
| `enableAudio`, `enableVideo`, `enableUSB` | `false` | Pass `/dev/snd`, `/dev/video0` and `/dev/video1`, `/dev/bus/usb` through. |
| `additionalCapabilities` | `[ ]` | Capabilities added to the container. |
| `healthCheck` | `null` | A command (string), or `{ cmd, timeout ? "15s", interval ? "1m" }`, run in the guest by a `<name>-healthcheck` timer. The updater's post-activation check is `services.nix-gantry.updater.healthchecks`. |

## `cfg` fields

### Network

| Field | Default | Meaning |
|---|---|---|
| `ip` | required | IPv4 address with prefix, e.g. `"10.233.1.2/24"`. |
| `hostBridge` | required | Host bridge the container's veth joins. |
| `gateway` | `.1` of the container's /24 | Default route in the guest; `null` for none. |
| `nameservers` | `[ "1.1.1.1" "8.8.8.8" ]` | The guest's resolvers. |
| `hostName` | `name` | The guest's host name. |
| `enableAvahi` | `true` | mDNS publishing and lookup in the guest. |

### Runtime

| Field | Default | Meaning |
|---|---|---|
| `autoStart` | `true` | Start with the host. |
| `privateUsers` | `"no"` | nspawn `--private-users`. |
| `memoryLimit`, `memorySwapMax` | unset | `MemoryMax=` and `MemorySwapMax=` of `container@<name>`. |
| `cpuLimit` | unset | `CPUQuota=`, e.g. `"200%"`. |
| `extraAllowedDevices` | `[ ]` | More `containers.<name>.allowedDevices` entries. |
| `extraCapabilities` | `[ ]` | More capabilities, like `additionalCapabilities`. |
| `standaloneRunner` | `false` | Run the closure at `/var/lib/machines/<name>/current` instead of one built with the host. A container in `services.nix-gantry.updater.containers` is standalone anyway. |

### Data

| Field | Default | Meaning |
|---|---|---|
| `hostDataDir` | unset | Host directory for the container's state, created by tmpfiles. Mount it into the guest yourself with `bindMounts`. On tmpfs it is lost on reboot unless `nixosModules.host-persistence` persists it: that needs `services.nix-gantry.host.enable` and `enablePersistence`, and the container's options in `services.nix-gantry.host.containerOptions`. |
| `dataDirOwner`, `dataDirGroup` | `1000`, `100` | Owner and group of `hostDataDir` and `subDirs` when created. An existing directory keeps its owner. |
| `gpuRenderNode` | unset | Render node for `enableGPU`, e.g. `"/dev/dri/renderD128"`. |

### `egress` (host-side containment)

Declare these with `lib.egressOptions`. Without an `egress` attribute the
container isn't contained.

| Field | Default | Meaning |
|---|---|---|
| `egress.restrictLan` | `true` with `lib.egressOptions` | Drop new connections from the container to private addresses (RFC 1918, CGNAT, link-local), routed or to the host's own addresses, and all IPv6 it sends. |
| `egress.lanAllowlist` | `[ ]` | Addresses or subnets allowed anyway. |
| `egress.allowGateway` | `true` | With `restrictLan`, still allow the host's address on the bridge. |

With `networking.nftables.enable` (which `nixosModules.host` sets), every
container also gets a bridge-port table that drops IPv4 and ARP from any
source address but its own, and VLAN-tagged frames.

### `tls` (mTLS sidecar)

Declare these with `lib.tlsOptions`. A Caddy sidecar in the guest terminates
and originates mutual TLS with certificates from an internal CA.

| Field | Default | Meaning |
|---|---|---|
| `tls.enable` | `false` | Run the sidecar and mount `ca.crt` and `certs/<name>.{crt,key}` from `pkiDir`. |
| `tls.pkiDir` | required with `enable` | Host directory holding the CA and the container's certificate. |
| `tls.serverPort` | `0` | Plain-HTTP port in the guest to serve as mTLS on `:443`; `0` for no inbound listener. |
| `tls.allowedClients` | `[ ]` | Client certificate names (first DNS SAN) allowed inbound; others get a 403. Empty means no name check: any certificate from the internal CA gets in. Needs `serverPort`. |
| `tls.upstreams` | `[ ]` | `{ name, target, port }`: `localhost:<port>` in the guest proxies to `<target>:443` over mTLS, checking the certificate is `name`'s. |
| `tls.airlock` | `false` | Reject the guest's outbound traffic except to its own /24, its upstreams, loopback, mDNS and IPv6 link-local. |

`lib.oidcOptions` declares `oidc.*` for presets of services with their own
OIDC login. `mkContainer` doesn't read it.
