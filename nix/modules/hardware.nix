{
  inputs,
  lib,
  hostname,
  prefs,
  isMinimalSystem,
  isMaximalSystem,
  isVirtualMachine,
  ...
}:
let
  pathOr = path: default: if builtins.pathExists path then path else default;
  hostHwFile = prefs.getNixConfig "hardware/hardware-configuration.${hostname}.nix";
  hwFile =
    if isMinimalSystem || isMaximalSystem then
      pathOr hostHwFile (prefs.getNixConfig "hardware/hardware-configuration.example.nix")
    else
      pathOr hostHwFile /etc/nixos/hardware-configuration.nix;
in
{
  imports = [
    inputs.nixpkgs.nixosModules.notDetected
  ]
  ++ lib.optional (!isVirtualMachine) hwFile;
}
