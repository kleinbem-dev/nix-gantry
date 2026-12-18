# A standalone container runs the closure the factory built, so a container
# setting on the deploying host only takes effect if the factory has it too.
# For every container a host pulls, `check` rebuilds the factory's closure
# with the host's settings and compares the derivations. Containers without
# an option set on both sides have nothing to compare and are skipped. Both
# return a list of messages, empty when everything matches.
{ lib }:
let
  # What the updater pulls: its list without OCI/podman names, which have no
  # nspawn container.
  pulled =
    host:
    lib.filter (c: host.config.containers ? ${c}) (
      host.config.services.nix-gantry.updater.containers or [ ]
    );
in
{
  check =
    {
      # Evaluated nixosConfigurations: name -> host, and the factory of the
      # same system.
      hosts,
      factory,
      # Where the presets declare their per-container options.
      optionPath ? [
        "services"
        "nix-gantry"
        "containers"
      ],
      # Option name -> container names, where a preset's container is named
      # differently from its option set.
      realNames ? { },
      # "<host>/<container>" pairs known to differ today.
      known ? [ ],
    }:
    let
      optionOf =
        name: lib.findFirst (o: lib.elem name (realNames.${o} or [ ])) name (lib.attrNames realNames);
      optionsIn = system: lib.attrByPath optionPath { } system.config;

      # Packages stay the factory's: their defaults come from each system's own
      # pkgs, and a factory may carry overlays the hosts don't. Options left
      # unset (no default) stay unset in the factory too.
      hostSettings =
        host: o:
        lib.filterAttrs (
          _: v:
          let
            r = builtins.tryEval v;
          in
          r.success && !(lib.isDerivation r.value)
        ) (optionsIn host).${o};

      # Leaf by leaf, so an option unset on both sides (no default) counts as equal.
      sameValue =
        a: b:
        let
          ra = builtins.tryEval a;
          rb = builtins.tryEval b;
        in
        if !ra.success || !rb.success then
          ra.success == rb.success
        else if lib.isAttrs a && lib.isAttrs b && !lib.isDerivation a && !lib.isDerivation b then
          lib.attrNames a == lib.attrNames b && lib.all (k: sameValue a.${k} b.${k}) (lib.attrNames a)
        else
          let
            r = builtins.tryEval (a == b);
          in
          r.success && r.value;

      pairs = lib.concatLists (
        lib.mapAttrsToList (
          hostName: host:
          let
            names = lib.filter (
              n:
              factory.config.containers ? ${n}
              && (optionsIn host) ? ${optionOf n}
              && (optionsIn factory) ? ${optionOf n}
            ) (pulled host);
            # The factory builds the closure even where the host only runs it.
            buildMode =
              o: lib.optionalAttrs ((optionsIn factory).${o} ? standaloneRunner) { standaloneRunner = false; };
            withHostSettings = factory.extendModules {
              modules = [
                (lib.setAttrByPath optionPath (
                  lib.genAttrs (map optionOf names) (
                    o: lib.mkForce (hostSettings host o // { enable = true; } // buildMode o)
                  )
                ))
              ];
            };
            drv =
              system: name: builtins.unsafeDiscardStringContext system.config.containers.${name}.path.drvPath;
            # Not the keys check overrides itself: setting them in the factory
            # would be wrong advice.
            differing =
              o:
              lib.filter (
                k:
                !(lib.elem k [
                  "enable"
                  "standaloneRunner"
                ])
                && !(sameValue (optionsIn host).${o}.${k} (optionsIn factory).${o}.${k})
              ) (lib.attrNames (hostSettings host o));
          in
          map (name: {
            id = "${hostName}/${name}";
            same = drv factory name == drv withHostSettings name;
            options = differing (optionOf name);
          }) names
        ) hosts
      );
    in
    map (
      p:
      "${p.id}: the host's container settings build a different closure than the factory's, which is the one deployed. Set them in the factory. Options that differ (host-side ones such as data dirs, secret paths and limits are harmless): ${lib.concatStringsSep ", " p.options}"
    ) (lib.filter (p: !p.same && !(lib.elem p.id known)) pairs)
    ++ map (p: "${p.id}: matches the factory now; remove it from the known list") (
      lib.filter (p: p.same && lib.elem p.id known) pairs
    );

  # Known entries that name no container a host pulls (removed, renamed or
  # misspelt). Cheap, so it can run once over every host.
  staleKnown =
    { hosts, known }:
    map (id: "${id}: in the known list but not a container any host pulls; remove it") (
      lib.filter (
        id:
        let
          parts = lib.splitString "/" id;
          host = lib.head parts;
        in
        !(lib.length parts == 2 && hosts ? ${host} && lib.elem (lib.last parts) (pulled hosts.${host}))
      ) known
    );
}
