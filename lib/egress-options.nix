# egress-options.nix — Reusable egress containment option submodule.
# Prevents compromised or untrusted containers from pivoting into the LAN / other subnets while allowing internet access.
{ lib }:
{
  egress = {
    restrictLan = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Block new connections from this container to private addresses (RFC1918 / CGNAT), routed or to the host's own addresses.";
    };
    lanAllowlist = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "List of specific LAN IPs or subnets permitted even when restrictLan is enabled.";
    };
    allowGateway = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        With restrictLan, still allow new connections to the host's address on
        the container bridge (the container's gateway). Turn off for containers
        that need no host service.
      '';
    };
  };
}
