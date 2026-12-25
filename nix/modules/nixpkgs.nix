{
  inputs,
  prefs,
  nixpkgsConfig,
  ...
}:
{
  nixpkgs = {
    hostPlatform = prefs.system;
    overlays = inputs.self.overlayList;
    config = nixpkgsConfig;
  };
}
