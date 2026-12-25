{
  config,
  inputs,
  lib,
  ...
}:
{
  system.configurationRevision = lib.mkIf (inputs.self ? rev) inputs.self.rev;
  system.stateVersion = config.prefs.legacy.systemStateVersion;
  system.nixos.label =
    lib.mkIf (inputs.self.sourceInfo ? lastModifiedDate && inputs.self.sourceInfo ? shortRev)
      "flake.${
        builtins.substring 0 8 inputs.self.sourceInfo.lastModifiedDate
      }.${inputs.self.sourceInfo.shortRev}";
}
