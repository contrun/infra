{
  inputs,
  lib,
  system,
  ...
}:
{
  nixpkgs = {
    hostPlatform = lib.mkDefault system;
    overlays = inputs.self.overlayList;
    config = import ../nixpkgs-config.nix;
  };
}
