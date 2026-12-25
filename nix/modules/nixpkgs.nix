{
  inputs,
  nixpkgsConfig,
  ...
}:
{
  nixpkgs = {
    overlays = inputs.self.overlayList;
    config = nixpkgsConfig;
  };
}
