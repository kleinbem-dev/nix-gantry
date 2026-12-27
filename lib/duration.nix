{ lib }:
let
  # Seconds in a systemd duration ("90s", "15min", "1h 30min"; bare int = seconds).
  unitSeconds = {
    "" = 1;
    s = 1;
    sec = 1;
    second = 1;
    seconds = 1;
    m = 60;
    min = 60;
    minute = 60;
    minutes = 60;
    h = 3600;
    hr = 3600;
    hour = 3600;
    hours = 3600;
    d = 86400;
    day = 86400;
    days = 86400;
    w = 604800;
    week = 604800;
    weeks = 604800;
  };
  subSecond = {
    ms = 1000;
    msec = 1000;
    us = 1000000;
    usec = 1000000;
  };
  toSeconds =
    t:
    let
      parts = builtins.split "([0-9]+) *([a-z]*)" t;
      tokens = lib.filter builtins.isList parts;
      rest = lib.concatStrings (lib.filter builtins.isString parts);
      n = tok: lib.toIntBase10 (lib.head tok);
      u = tok: lib.elemAt tok 1;
      # Sub-second units round up so an upper bound never shrinks.
      sec =
        tok:
        if subSecond ? ${u tok} then
          (n tok + subSecond.${u tok} - 1) / subSecond.${u tok}
        else
          n tok
          * (unitSeconds.${u tok} or (throw "nix-gantry: unknown time unit in container timeout \"${t}\""));
      total = lib.foldl' (acc: tok: acc + sec tok) 0 tokens;
    in
    if t == "infinity" then
      null
    else if tokens == [ ] || builtins.match " *" rest == null then
      throw "nix-gantry: can't read container timeout \"${t}\"; use e.g. \"90s\", \"15min\" or \"1h 30min\""
    else if total == 0 then
      null
    else
      total;

in
{
  inherit toSeconds;
}
