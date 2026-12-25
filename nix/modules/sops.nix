{
  inputs,
  lib,
  prefs,
  ...
}:
let
  sopsSecretsFile = prefs.getNixConfig "/sops/secrets.yaml";
  enableSops = builtins.pathExists sopsSecretsFile;
in
{
  imports = [ inputs.sops-nix.nixosModules.sops ];

  config = lib.mkIf enableSops {
    sops = {
      validateSopsFiles = false;
      defaultSopsFile = "${builtins.path {
        name = "sops-secrets";
        path = sopsSecretsFile;
      }}";
      secrets = {
        "id_ed25519.pub" = {
          mode = "0400";
          owner = prefs.owner;
          group = prefs.ownerGroup;
        };
        id_ed25519 = {
          mode = "0400";
          owner = prefs.owner;
          group = prefs.ownerGroup;
        };
      }
      //
        builtins.foldl'
          (
            acc: e:
            let
              go = e: if e.enable or true then e.config else { };
            in
            acc // go e
          )
          { }
          [
            {
              enable = prefs.enableWireguard;
              config = {
                wireguard-post-up = {
                  mode = "0550";
                };
                "wireguard-private-key-${builtins.toString prefs.wireguardHostIndex}" = {
                  mode = "0400";
                  path = "/run/wireguard-private-key";
                };
              };
            }
            {
              enable = prefs.enablePrometheus;
              config = {
                prometheus-env = {
                  mode = "0400";
                  owner = "prometheus";
                };
                prometheus-remote-write-password = {
                  mode = "0400";
                  owner = "prometheus";
                };
              };
            }
          ];
    };
  };
}
