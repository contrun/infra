import os


def setup_ssl_cert() -> None:
    """Ensure SSL_CERT_FILE is set for environments like Nix or standalone Python."""
    if not os.environ.get("SSL_CERT_FILE"):
        try:
            import certifi

            os.environ["SSL_CERT_FILE"] = certifi.where()
            return
        except ImportError:
            pass

        for path in (
            "/etc/ssl/certs/ca-certificates.crt",
            "/etc/ssl/certs/ca-bundle.crt",
            "/etc/pki/tls/certs/ca-bundle.crt",
        ):
            if os.path.isfile(path):
                os.environ["SSL_CERT_FILE"] = path
                return
