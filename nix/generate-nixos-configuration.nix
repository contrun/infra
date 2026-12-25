{
  hostname,
  prefs,
  inputs,
  nixpkgsConfig,
  ...
}:
let
  inherit (prefs)
    isMinimalSystem
    isMaximalSystem
    isVirtualMachine
    ;

  moduleArgs = {
    inherit
      inputs
      hostname
      prefs
      nixpkgsConfig
      isMinimalSystem
      isMaximalSystem
      isVirtualMachine
      ;
  };

  readModulesDir =
    path:
    let
      entries = builtins.readDir path;
      files = builtins.concatLists (
        builtins.map (
          name:
          let
            fullPath = path + "/${name}";
            type = entries.${name};
          in
          if type == "directory" then
            readModulesDir fullPath
          else if type == "regular" && (builtins.match ".*\\.nix$" name != null) then
            [ fullPath ]
          else
            [ ]
        ) (builtins.attrNames entries)
      );
    in
    files;
in
{
  # TODO: Remove makeOverridable.
  # Workaround for `nixos-generate --flake`, see https://github.com/nix-community/nixos-generators/issues/110
  "${hostname}" = (with inputs.nixpkgs.lib; makeOverridable nixosSystem) {
    modules =
      (readModulesDir ./modules)
      ++ (
        let
          path = ./hosts + "/${hostname}.nix";
        in
        if builtins.pathExists path then [ path ] else [ ]
      );

    specialArgs = moduleArgs;
  };
}
