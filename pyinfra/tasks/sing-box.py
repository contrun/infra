import io
import json
import posixpath
import shlex
import urllib.request

from lib.keepass import must_get_keepass_entry
from lib.ssl import setup_ssl_cert
from pyinfra.context import host
from pyinfra.facts.server import Command
from pyinfra.operations import files, server, systemd


def _is_truthy(value: object) -> bool:
    if isinstance(value, str):
        return value.strip().lower() in ("1", "true", "yes", "on")
    return bool(value)


setup_ssl_cert()

CERT_PATH = "/etc/sing-box/ssl-cert.pem"
KEY_PATH = "/etc/sing-box/ssl-cert.key"

force = _is_truthy(host.data.get("force", False))

entry = must_get_keepass_entry(
    group_name="network",
    entry_title="sing-box",
)

# Custom KeePass fields for VLESS Reality & TUIC
# Generate once via: `sing-box generate uuid` and `sing-box generate reality-keypair`
user_uuid = entry.custom_properties["uuid"]
reality_private_key = entry.custom_properties["reality_private_key"]
reality_short_id = entry.custom_properties.get("reality_short_id", "a1b2c3d4")
reality_sni = entry.custom_properties.get("reality_sni", "www.microsoft.com")
tls_sni = entry.custom_properties.get("tls_sni") or reality_sni

req = urllib.request.Request(
    "https://api.github.com/repos/SagerNet/sing-box/releases/latest",
)
with urllib.request.urlopen(req) as resp:
    data = json.loads(resp.read().decode())
    latest_version = data["tag_name"].lstrip("v")

if not latest_version:
    raise RuntimeError("Failed to fetch latest sing-box version from GitHub API")

installed_version = (
    host.get_fact(
        Command,
        "if [ -x /usr/local/bin/sing-box ]; then /usr/local/bin/sing-box version; fi",
    )
    or ""
)

installation_required = latest_version not in installed_version

if installation_required:
    tar_url = f"https://github.com/SagerNet/sing-box/releases/download/v{latest_version}/sing-box-{latest_version}-linux-amd64.tar.gz"

    server.shell(
        name=f"Download and update sing-box to v{latest_version}",
        commands=[
            f"curl -sSL -o /tmp/sing-box.tar.gz '{tar_url}'",
            "tar -xzf /tmp/sing-box.tar.gz -C /tmp --strip-components=1 --wildcards '*/sing-box'",
            "chmod +x /tmp/sing-box",
            "mv /tmp/sing-box /usr/local/bin/sing-box",
            "rm -f /tmp/sing-box.tar.gz",
        ],
    )

certs_exist = (
    host.get_fact(
        Command,
        f"if [ -f {shlex.quote(CERT_PATH)} ] && [ -s {shlex.quote(CERT_PATH)} ] "
        f"&& [ -f {shlex.quote(KEY_PATH)} ] && [ -s {shlex.quote(KEY_PATH)} ]; then "
        "echo present; fi",
    )
    == "present"
)

certs_generation_required = force or not certs_exist

if certs_generation_required:
    files.directory(
        name="Ensure SSL certificate directory exists",
        path=posixpath.dirname(CERT_PATH),
        present=True,
    )
    files.directory(
        name="Ensure SSL private key directory exists",
        path=posixpath.dirname(KEY_PATH),
        present=True,
    )

    quoted_cert_path = shlex.quote(CERT_PATH)
    quoted_key_path = shlex.quote(KEY_PATH)
    quoted_subj = shlex.quote(f"/CN={tls_sni}")
    quoted_san = shlex.quote(f"subjectAltName=DNS:{tls_sni}")

    server.shell(
        name=(
            "Regenerate self-signed TLS certificate and key"
            if certs_exist
            else "Generate self-signed TLS certificate and key"
        ),
        commands=[
            "\n".join(
                [
                    "set -eu",
                    "umask 077",
                    "tmp_dir=$(mktemp -d)",
                    "trap 'rm -rf \"$tmp_dir\"' EXIT",
                    (
                        "openssl req -x509 -nodes "
                        "-newkey ec -pkeyopt ec_paramgen_curve:secp384r1 "
                        '-keyout "$tmp_dir/ssl-cert.key" '
                        '-out "$tmp_dir/ssl-cert.pem" '
                        "-days 3650 "
                        f"-subj {quoted_subj} "
                        f"-addext {quoted_san}"
                    ),
                    'chmod 600 "$tmp_dir/ssl-cert.key"',
                    'chmod 644 "$tmp_dir/ssl-cert.pem"',
                    f'mv -f "$tmp_dir/ssl-cert.key" {quoted_key_path}',
                    f'mv -f "$tmp_dir/ssl-cert.pem" {quoted_cert_path}',
                ]
            )
        ],
    )

files.directory(
    name="Create /etc/sing-box directory",
    path="/etc/sing-box",
    present=True,
    mode="755",
)

CONFIG_JSON = json.dumps(
    {
        "log": {"level": "info", "timestamp": True},
        "inbounds": [
            {
                "type": "http",
                "tag": "http-in",
                "listen": "::",
                "listen_port": 2330,
                "users": [{"username": entry.username, "password": entry.password}],
            },
            {
                "type": "socks",
                "tag": "socks-in",
                "listen": "::",
                "listen_port": 2331,
                "users": [{"username": entry.username, "password": entry.password}],
            },
            {
                "type": "vless",
                "tag": "vless-reality-in",
                "listen": "::",
                "listen_port": 2332,
                "users": [
                    {
                        "uuid": user_uuid,
                        "flow": "xtls-rprx-vision",
                    }
                ],
                "tls": {
                    "enabled": True,
                    "server_name": reality_sni,
                    "reality": {
                        "enabled": True,
                        "handshake": {
                            "server": reality_sni,
                            "server_port": 2443,
                        },
                        "private_key": reality_private_key,
                        "short_id": [reality_short_id],
                    },
                },
            },
            {
                "type": "shadowsocks",
                "tag": "ss-in",
                "listen": "::",
                "listen_port": 2333,
                "method": "chacha20-ietf-poly1305",
                "password": entry.password,
            },
            {
                "type": "hysteria2",
                "tag": "hy2-in",
                "listen": "::",
                "listen_port": 2334,
                "users": [
                    {
                        "name": entry.username,
                        "password": entry.password,
                    }
                ],
                "tls": {
                    "enabled": True,
                    "certificate_path": CERT_PATH,
                    "key_path": KEY_PATH,
                },
            },
            {
                "type": "tuic",
                "tag": "tuic-in",
                "listen": "::",
                "listen_port": 2335,
                "users": [
                    {
                        "name": entry.username,
                        "uuid": user_uuid,
                        "password": entry.password,
                    }
                ],
                "congestion_control": "bbr",
                "tls": {
                    "enabled": True,
                    "alpn": ["h3"],
                    "certificate_path": CERT_PATH,
                    "key_path": KEY_PATH,
                },
            },
        ],
        "outbounds": [{"type": "direct", "tag": "direct"}],
    },
    indent=2,
)

config_file = files.put(
    name="Deploy sing-box configuration file",
    src=io.StringIO(CONFIG_JSON),
    dest="/etc/sing-box/config.json",
    mode="600",
)

if config_file.changed or certs_generation_required:
    server.shell(
        name="Validate sing-box configuration",
        commands=["/usr/local/bin/sing-box check -c /etc/sing-box/config.json"],
    )

SYSTEMD_SERVICE = """[Unit]
Description=sing-box service
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP $MAINPID
Restart=always
RestartSec=3s
LimitNOFILE=8388608

[Install]
WantedBy=multi-user.target
"""

service_file = files.put(
    name="Deploy systemd service unit",
    src=io.StringIO(SYSTEMD_SERVICE),
    dest="/etc/systemd/system/sing-box.service",
    mode="644",
)

# Reload daemon if the service unit changed
if service_file.changed:
    server.shell(
        name="Reload systemd daemon",
        commands=["systemctl daemon-reload"],
    )

systemd.service(
    name="Ensure sing-box service is running and enabled",
    service="sing-box",
    running=True,
    enabled=True,
    restarted=(
        installation_required
        or certs_generation_required
        or config_file.changed
        or service_file.changed
    ),
)
