{
  config,
  lib,
  ...
}:

let
  cfg = config.prefs.ssl;
in
{
  options.prefs.ssl = {
    # [Fix ssl.SSLCertVerificationError with uv's Standalone Python - Guides - NixOS Discourse](https://discourse.nixos.org/t/fix-ssl-sslcertverificationerror-with-uvs-standalone-python/71138)
    # uv’s standalone Python looks for CA certificates at /etc/ssl/cert.pem, but NixOS uses /etc/ssl/certs/ca-bundle.crt.
    enableEtcSslCertPem = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable symlink from /etc/ssl/certs/ca-bundle.crt to /etc/ssl/cert.pem";
    };
  };

  config = lib.mkIf cfg.enableEtcSslCertPem {
    # Fix uv python ssl.SSLCertVerificationError
    environment.etc.certfile = {
      source = "/etc/ssl/certs/ca-bundle.crt";
      target = "ssl/cert.pem";
    };
  };
}
