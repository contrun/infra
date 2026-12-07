{
  config,
  lib,
  ...
}:

let
  cfg = config.prefs.clash-verge;
in
{
  options.prefs.clash-verge = {
    enable = lib.mkEnableOption "Whether to enable sing-box";
    autoStart = lib.mkEnableOption "Whether to auto start clash service";
  };

  config = lib.mkIf cfg.enable {
    programs.clash-verge = {
      enable = true;
      tunMode = true;
      serviceMode = true;
      inherit (cfg) autoStart;
    };
  };
}
