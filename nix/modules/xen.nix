{
  config,
  options,
  lib,
  ...
}:

let
  cfg = config.prefs.xen;
in
{
  options.prefs.xen = {
    inherit (options.virtualisation.xen) enable;
  };

  config = {
    virtualisation.xen = {
      inherit (cfg) enable;
    };
  };
}
