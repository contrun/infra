{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  legacy = config.prefs.legacy;
  sshKeyDir = cfg.sshKeyDir;
  sshPrivKey = "${sshKeyDir}/id_ed25519";

  enabledVms = builtins.filter (vm: vm.enable) (builtins.attrValues cfg.vms);
  enabledVmNames = map (vm: vm.name) enabledVms;

  wgServerVms = builtins.filter (vm: vm.wgRole == "server") enabledVms;
  wgServerNames = map (vm: vm.name) wgServerVms;
  wgClientVms = builtins.filter (
    vm:
    vm.wgRole == "client"
    && vm.proxyGateway != null
    && (cfg.vms ? ${vm.proxyGateway})
    && cfg.vms.${vm.proxyGateway}.enable
    && cfg.vms.${vm.proxyGateway}.wgRole == "server"
  ) enabledVms;
  wgEnabled = cfg.wgProxy.enable && wgServerVms != [ ];
  defaultGw = cfg.wgProxy.defaultGateway;

  # Determine VSOCK SSH HostName matching `microvm -s`:
  # - cloud-hypervisor exposes a Unix socket multiplexer at `/var/lib/microvms/<name>/notify.vsock`
  # - qemu / crosvm / kvmtool expose native kernel AF_VSOCK by guest CID
  vsockHostName =
    vm:
    if vm.hypervisor == "cloud-hypervisor" then
      "vsock-mux//var/lib/microvms/${vm.name}/notify.vsock"
    else
      "vsock/${toString vm.cid}";

  mkEnsureVmSnippet = vmName: ''
    mkdir -p "$HOME/.local/state"
    if [ ! -r "${sshPrivKey}" ]; then
      systemctl start microvm-ssh-keys.service
    fi
    if ! systemctl is-active --quiet "microvm@${vmName}.service"; then
      echo "Starting microvm@${vmName}..." >&2
      systemctl start "microvm@${vmName}.service"
      for _ in $(seq 1 60); do
        if ssh -o BatchMode=yes -o ConnectTimeout=2 "${vmName}.vm" true 2>/dev/null; then
          break
        fi
        sleep 0.25
      done
    fi
  '';

  # General Waypipe-over-VSOCK GUI launcher for any GPU-enabled MicroVM instance.
  # - Uses waypipe's native `waypipe --vsock -s <port> ssh` mode so waypipe itself binds the
  #   AF_VSOCK listener BEFORE invoking ssh (completely race-free, no background process or sleep).
  # - Runs uncompressed (`--compress none`) over AF_VSOCK with Sway security-context-v1 (`--secctx`).
  # - Connects SSH itself over AF_VSOCK via `/etc/ssh/ssh_config.d/90-microvm-isolation.conf`.
  mkVmGuiLauncher =
    {
      vmName,
      binName ? null,
      user ? cfg.vms.${vmName}.user,
      lockedCommand ? null,
      defaultCommand ? null,
      titlePrefix ? "[${vmName}] ",
      secctx ? "microvm-${vmName}",
    }:
    let
      name = if binName != null then binName else "vm-${vmName}-gui";
      sshTarget = "${user}@${cfg.vms.${vmName}.name}.vm";
    in
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = with pkgs; [
        systemd
        openssh
        waypipe
        iproute2
        gnugrep
        coreutils
      ];
      text = ''
        ${
          if lockedCommand != null then
            ''
              set -- ${lib.escapeShellArgs (lib.toList lockedCommand)} "$@"
            ''
          else if defaultCommand == null then
            ''
              if [ "$#" -eq 0 ]; then
                echo "Usage: ${name} <command> [args...]" >&2
                exit 1
              fi
            ''
          else
            ''
              if [ "$#" -eq 0 ]; then
                set -- ${lib.escapeShellArgs (lib.toList defaultCommand)}
              fi
            ''
        }
        ${mkEnsureVmSnippet vmName}
        port=$(shuf -i 20000-60000 -n 1)
        while ss --vsock -lnH "sport = :$port" | grep -qE ":''${port}([^0-9]|$)"; do
          port=$(shuf -i 20000-60000 -n 1)
        done
        exec waypipe --vsock -s "$port" --compress none --secctx ${lib.escapeShellArg secctx} --title-prefix ${lib.escapeShellArg titlePrefix} ssh ${sshTarget} -- "$@"
      '';
    };

  # General desktop-entry wrapper for any package whose GUI app runs inside a MicroVM.
  # Adapts an upstream `.desktop` file from `pkg/share/applications/` so that:
  # - Every `Exec=` line (main entry + all `[Desktop Action ...]` sections) runs via `launcher`.
  # - `TryExec=` is rewritten to `launcher` so host launchers never hide VM-only apps.
  # - `Name=` (and localized `Name[...]=`) in `[Desktop Entry]` clearly labels the MicroVM.
  # - `Keywords=` merges MicroVM search terms and list keys are normalized with trailing `;`.
  # - Icons from `pkg/share/icons` are symlinked under a non-colliding `${desktopId}` name so
  #   apps not installed bare-metal on the host (e.g. chromium, zotero) still render icons.
  mkVmDesktopEntry =
    {
      pkg,
      desktopId,
      launcher,
      vmName,
      desktopFile ? null,
      desktopName ? null,
      nameSuffix ? " (vm ${vmName})",
      extraKeywords ? [ ],
    }:
    let
      launcherBin = lib.getExe launcher;
      allKeywords = lib.unique (
        [
          desktopId
          vmName
          "microvm"
          "isolated"
          "sandbox"
        ]
        ++ extraKeywords
      );
    in
    pkgs.runCommand "${desktopId}-desktop"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs.desktop-file-utils
        ];
        env = {
          SRC_PKG = "${pkg}";
          DESKTOP_ID = desktopId;
          DESKTOP_FILE = if desktopFile == null then "" else desktopFile;
          LAUNCHER_BIN = launcherBin;
          DESKTOP_NAME = if desktopName == null then "" else desktopName;
          NAME_SUFFIX = nameSuffix;
          EXTRA_KEYWORDS = lib.concatStringsSep ";" allKeywords;
        };
      }
      ''
        python3 - <<'PY'
        import os
        import pathlib
        import re

        src_pkg = pathlib.Path(os.environ["SRC_PKG"])
        desktop_id = os.environ["DESKTOP_ID"]
        desktop_file = os.environ["DESKTOP_FILE"]
        launcher_bin = os.environ["LAUNCHER_BIN"]
        desktop_name = os.environ["DESKTOP_NAME"]
        name_suffix = os.environ["NAME_SUFFIX"]
        extra_keywords = [k for k in os.environ["EXTRA_KEYWORDS"].split(";") if k]
        out_dir = pathlib.Path(os.environ["out"])

        apps_dir = src_pkg / "share" / "applications"
        if desktop_file:
            src_desktop = apps_dir / desktop_file
            if not src_desktop.is_file():
                raise SystemExit(f"Desktop file not found: {src_desktop}")
        else:
            candidates = sorted(apps_dir.glob("*.desktop"))
            if not candidates:
                raise SystemExit(f"No .desktop files found in {apps_dir}")
            if len(candidates) > 1:
                raise SystemExit(f"Multiple desktop files found in {apps_dir}: {candidates}")
            src_desktop = candidates[0]

        lines = src_desktop.read_text(encoding="utf-8").splitlines()

        orig_icon = None
        section = None
        for line in lines:
            stripped = line.strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                section = stripped
            elif section == "[Desktop Entry]" and line.startswith("Icon="):
                orig_icon = line.split("=", 1)[1].strip()
                break

        installed_icon = False
        if orig_icon and "/" not in orig_icon:
            icons_root = src_pkg / "share" / "icons"
            if icons_root.exists():
                for dirpath, _, filenames in os.walk(icons_root, followlinks=True):
                    for fname in filenames:
                        stem, ext = os.path.splitext(fname)
                        if stem == orig_icon and ext in (".png", ".svg", ".xpm"):
                            rel_dir = pathlib.Path(dirpath).relative_to(icons_root)
                            target_dir = out_dir / "share" / "icons" / rel_dir
                            target_dir.mkdir(parents=True, exist_ok=True)
                            link_path = target_dir / f"{desktop_id}{ext}"
                            if not link_path.exists():
                                link_path.symlink_to(pathlib.Path(dirpath) / fname)
                            installed_icon = True

        store_bin_re = re.compile(r'^"?/nix/store/[^/\s]+/bin/([^/\s"]+)"?(.*)$')

        def rewrite_exec(val: str) -> str:
            val = val.strip()
            m = store_bin_re.match(val)
            if m:
                val = f"{m.group(1)}{m.group(2)}"
            return f"{launcher_bin} {val}"

        def merge_list(existing: str, additions: list[str]) -> str:
            items = [x for x in existing.split(";") if x]
            for item in additions:
                if item not in items:
                    items.append(item)
            return ";".join(items) + ";"

        out_lines = []
        section = None
        has_keywords = False
        list_keys = {"Actions", "Categories", "MimeType", "Keywords"}

        def flush_desktop_entry_tail():
            global has_keywords
            if section == "[Desktop Entry]" and not has_keywords and extra_keywords:
                out_lines.append("Keywords=" + ";".join(extra_keywords) + ";")
                has_keywords = True

        for line in lines:
            stripped = line.strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                flush_desktop_entry_tail()
                section = stripped
                out_lines.append(line)
                continue

            if not stripped or stripped.startswith("#") or "=" not in line:
                out_lines.append(line)
                continue

            key, val = line.split("=", 1)

            if key == "Exec":
                out_lines.append(f"Exec={rewrite_exec(val)}")
                continue

            if section == "[Desktop Entry]":
                if key == "TryExec":
                    out_lines.append(f"TryExec={launcher_bin}")
                    continue
                if key == "Name":
                    new_name = desktop_name if desktop_name else f"{val}{name_suffix}"
                    out_lines.append(f"Name={new_name}")
                    continue
                if key.startswith("Name[") and key.endswith("]"):
                    new_name = desktop_name if desktop_name else f"{val}{name_suffix}"
                    out_lines.append(f"{key}={new_name}")
                    continue
                if key == "Icon" and installed_icon:
                    out_lines.append(f"Icon={desktop_id}")
                    continue
                if key == "Keywords":
                    out_lines.append(f"Keywords={merge_list(val, extra_keywords)}")
                    has_keywords = True
                    continue
                if key in list_keys and val and not val.endswith(";"):
                    out_lines.append(f"{key}={val};")
                    continue

            out_lines.append(line)

        flush_desktop_entry_tail()

        out_apps = out_dir / "share" / "applications"
        out_apps.mkdir(parents=True, exist_ok=True)
        out_desktop = out_apps / f"{desktop_id}.desktop"
        out_desktop.write_text("\n".join(out_lines) + "\n", encoding="utf-8")
        PY

        desktop-file-validate "$out/share/applications/${desktopId}.desktop"
      '';

  # Shared typed submodule for GUI app entries passed to `mkVmApp` (used by `browser.apps`, `aidev.apps`, etc.).
  vmAppSubmodule = lib.types.submodule {
    options = {
      pkg = lib.mkOption {
        type = lib.types.package;
        description = "Host package providing the upstream `.desktop` file and icons.";
      };
      desktopId = lib.mkOption {
        type = lib.types.str;
        description = "Output `.desktop` ID and non-colliding icon stem.";
      };
      binName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional per-app CLI launcher binary name.";
      };
      lockedCommand = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Fixed command always executed inside the VM (all user arguments are passed to it).";
      };
      defaultCommand = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Default command invoked inside the VM when no arguments are passed.";
      };
      desktopFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Upstream `.desktop` filename inside `pkg/share/applications/`.";
      };
      desktopName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Display name shown in the host application launcher.";
      };
      nameSuffix = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional suffix appended to the upstream desktop name (defaults to `\" (vm <vmName>)\"`).";
      };
      extraKeywords = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional search keywords merged into the `.desktop` entry.";
      };
    };
  };

  # Convenience wrapper combining a GUI MicroVM launcher (optional per-app CLI) and
  # a host `.desktop` entry for any package (e.g. firefox-devedition, chromium, zotero).
  mkVmApp =
    {
      pkg,
      desktopId,
      vmName,
      user ? cfg.vms.${vmName}.user,
      launcher ? null,
      binName ? null,
      lockedCommand ? null,
      defaultCommand ? null,
      desktopFile ? null,
      desktopName ? null,
      nameSuffix ? " (vm ${vmName})",
      extraKeywords ? [ ],
    }:
    let
      shouldBuildLauncher = launcher == null;
      resolvedLauncher =
        if shouldBuildLauncher then
          mkVmGuiLauncher {
            inherit
              vmName
              binName
              user
              lockedCommand
              defaultCommand
              ;
          }
        else
          launcher;
      desktop = mkVmDesktopEntry {
        inherit
          pkg
          desktopId
          vmName
          desktopFile
          desktopName
          nameSuffix
          extraKeywords
          ;
        launcher = resolvedLauncher;
      };
    in
    lib.optional shouldBuildLauncher resolvedLauncher ++ [ desktop ];

  vmCtl =
    vmName:
    pkgs.writeShellApplication {
      name = "vm-${vmName}";
      runtimeInputs = with pkgs; [ systemd ];
      text = ''
        action="''${1:-status}"
        case "$action" in
          start|stop|restart|status)
            exec systemctl "$action" "microvm@${vmName}.service"
            ;;
          logs)
            exec journalctl -u "microvm@${vmName}.service" -n 100 -f
            ;;
          *)
            echo "Usage: vm-${vmName} {start|stop|restart|status|logs}" >&2
            exit 1
            ;;
        esac
      '';
    };

  vmStatus = pkgs.writeShellApplication {
    name = "vm-status";
    runtimeInputs = with pkgs; [ systemd ];
    text = ''
      printf "%-18s %-18s %-15s %s\n" "INSTANCE" "ROLES" "IP" "STATE"
      ${lib.concatMapStringsSep "\n" (
        vm:
        let
          roleLabel = if vm.roles == [ ] then "custom" else lib.concatStringsSep "," vm.roles;
        in
        ''
          state=$(systemctl is-active "microvm@${vm.name}.service" 2>/dev/null || true)
          printf "%-18s %-18s %-15s %s\n" ${lib.escapeShellArg vm.name} ${lib.escapeShellArg roleLabel} ${lib.escapeShellArg vm.ip} "$state"
        ''
      ) enabledVms}
    '';
  };

  # Dynamic runtime controller for WireGuard-based per-VM proxy routing and gateway TUN proxies.
  # Supports multiple `wgRole = "server"` gateway instances (e.g. `netproxy`, `netproxy-us`).
  vmProxy =
    let
      clientNames = map (vm: vm.name) wgClientVms;
      targetHint = lib.concatStringsSep "|" (clientNames ++ [ "host" ]);
      gwHint = lib.concatStringsSep "|" wgServerNames;
    in
    pkgs.writeShellApplication {
      name = "vm-proxy";
      runtimeInputs = with pkgs; [
        systemd
        openssh
        coreutils
      ];
      text = ''
        DEFAULT_GW="${defaultGw}"
        GATEWAYS=( ${lib.escapeShellArgs wgServerNames} )
        CLIENTS=( ${lib.escapeShellArgs clientNames} )

        usage() {
          cat >&2 <<'EOF'
        Usage:
          vm-proxy status                         Show wg-proxy state per VM & gateway TUN state
          vm-proxy on  <${targetHint}> [${gwHint}]   Route target through its WireGuard gateway
          vm-proxy off <${targetHint}> [${gwHint}]   Bypass WireGuard gateway (direct NAT) for target
          vm-proxy tun <on|off|status> [${gwHint}]   Enable/disable sing-box TUN inside a gateway VM
        EOF
          exit 1
        }

        vm_gateway() {
          case "$1" in
            ${lib.concatMapStringsSep "\n" (vm: "${vm.name}) echo \"${vm.proxyGateway}\" ;;") wgClientVms}
            *) return 1 ;;
          esac
        }

        is_gateway() {
          case "$1" in
            ${lib.concatMapStringsSep "\n" (name: "${name}) return 0 ;;") wgServerNames}
            *) return 1 ;;
          esac
        }

        ssh_vm() {
          local vm="$1"
          shift
          mkdir -p "$HOME/.local/state"
          if [ ! -r "${sshPrivKey}" ]; then
            systemctl start microvm-ssh-keys.service
          fi
          ssh "root@''${vm}.vm" -- "$@"
        }

        cmd="''${1:-status}"
        case "$cmd" in
          status)
            for gw in "''${GATEWAYS[@]}"; do
              net_state=$(systemctl is-active "microvm@$gw.service" 2>/dev/null || true)
              if [ "$net_state" = "active" ]; then
                tun_state=$(ssh_vm "$gw" "systemctl is-active sing-box.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
                wg_srv=$(ssh_vm "$gw" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
              else
                tun_state="vm-stopped"
                wg_srv="vm-stopped"
              fi
              printf "%-16s vm=%-10s wg-server=%-12s sing-box-tun=%s\n" "$gw" "$net_state" "$wg_srv" "$tun_state"
            done

            active_host_gw="inactive"
            for gw in "''${GATEWAYS[@]}"; do
              if systemctl is-active --quiet "wg-proxy-host-$gw.service"; then
                active_host_gw="active ($gw)"
                break
              fi
            done
            printf "%-16s vm=%-10s wg-proxy=%s\n" "host" "bare-metal" "$active_host_gw"

            for vm in "''${CLIENTS[@]}"; do
              st=$(systemctl is-active "microvm@$vm.service" 2>/dev/null || true)
              gw=$(vm_gateway "$vm")
              if [ "$st" = "active" ]; then
                wg_st=$(ssh_vm "$vm" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
              else
                wg_st="vm-stopped"
              fi
              printf "%-16s vm=%-10s gw=%-12s wg-proxy=%s\n" "$vm" "$st" "$gw" "$wg_st"
            done
            ;;

          on|off)
            target="''${2:-}"
            [ -n "$target" ] || usage
            action="start"
            [ "$cmd" = "off" ] && action="stop"

            if [ "$target" = "host" ]; then
              gw="''${3:-$DEFAULT_GW}"
              is_gateway "$gw" || usage
              if [ "$cmd" = "off" ] && [ -z "''${3:-}" ]; then
                for g in "''${GATEWAYS[@]}"; do
                  systemctl stop "wg-proxy-host-$g.service" 2>/dev/null || true
                done
                exit 0
              fi
              exec systemctl "$action" "wg-proxy-host-$gw.service"
            fi

            gw=$(vm_gateway "$target") || usage
            if ! systemctl is-active --quiet "microvm@$target.service"; then
              echo "microvm@$target.service is not running." >&2
              exit 1
            fi
            if [ "$cmd" = "on" ] && ! systemctl is-active --quiet "microvm@$gw.service"; then
              echo "Starting microvm@$gw.service first..." >&2
              systemctl start "microvm@$gw.service"
            fi
            ssh_vm "$target" "systemctl $action wg-proxy.service"
            echo "$target: wg-proxy $cmd (via $gw)"
            ;;

          tun)
            sub="''${2:-status}"
            gw="''${3:-$DEFAULT_GW}"
            is_gateway "$gw" || usage
            if ! systemctl is-active --quiet "microvm@$gw.service"; then
              echo "microvm@$gw.service is not running." >&2
              exit 1
            fi
            case "$sub" in
              on)
                ssh_vm "$gw" "systemctl start sing-box.service"
                echo "$gw: sing-box TUN enabled"
                ;;
              off)
                ssh_vm "$gw" "systemctl stop sing-box.service"
                echo "$gw: sing-box TUN disabled (direct NAT forwarding)"
                ;;
              status)
                ssh_vm "$gw" "systemctl status sing-box.service --no-pager"
                ;;
              *) usage ;;
            esac
            ;;

          *)
            usage
            ;;
        esac
      '';
    };
in
{
  config = lib.mkMerge [
    {
      # Expose reusable launcher/desktop-wrapper helpers to per-VM role modules.
      prefs.microvmIsolation.lib = {
        inherit
          mkEnsureVmSnippet
          mkVmGuiLauncher
          mkVmDesktopEntry
          mkVmApp
          vmAppSubmodule
          vmCtl
          ;
      };
    }
    (lib.mkIf cfg.enable {
      # Generate an ephemeral per-boot Ed25519 keypair in tmpfs (/run/microvm-ssh) so
      # the host can seamlessly log into every MicroVM without relying on personal/TPM keys.
      # Only `<sshKeyDir>/pub` (public key only) is mounted read-only into guests; the private
      # key stays strictly on the host with mode 0400 owned by the host user.
      systemd.services =
        builtins.listToAttrs (
          map (name: {
            name = "microvm-virtiofsd@${name}";
            value = {
              wants = [ "microvm-ssh-keys.service" ];
              after = [ "microvm-ssh-keys.service" ];
            };
          }) enabledVmNames
        )
        // {
          microvm-ssh-keys = {
            description = "Generate ephemeral per-boot SSH keypair for host-to-MicroVM access";
            wantedBy = [ "multi-user.target" ];
            before = [
              "microvms.target"
            ]
            ++ map (name: "microvm@${name}.service") enabledVmNames
            ++ map (name: "microvm-virtiofsd@${name}.service") enabledVmNames;
            path = [
              pkgs.coreutils
              pkgs.openssh
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
            };
            script = ''
              set -euo pipefail
              KEY_DIR="${sshKeyDir}"
              PUB_DIR="$KEY_DIR/pub"

              # Enforce strict root ownership and 0755 permissions on pub dir so guest sshd
              # StrictModes accepts /run/microvm-ssh-pub/authorized_keys even if tmpfiles
              # pre-created the directory with group-writable permissions.
              install -d -m 0755 -o root -g root "$KEY_DIR" "$PUB_DIR"
              chown root:root "$KEY_DIR" "$PUB_DIR"
              chmod 0755 "$KEY_DIR" "$PUB_DIR"

              if [ ! -s "$KEY_DIR/id_ed25519" ]; then
                rm -f "$KEY_DIR/id_ed25519" "$KEY_DIR/id_ed25519.pub"
                ssh-keygen -q -t ed25519 -N "" -C "microvm-host-ephemeral" -f "$KEY_DIR/id_ed25519"
              fi

              chown "${legacy.owner}:${legacy.ownerGroup}" "$KEY_DIR/id_ed25519"
              chmod 0400 "$KEY_DIR/id_ed25519"

              install -m 0444 -o root -g root "$KEY_DIR/id_ed25519.pub" "$PUB_DIR/authorized_keys"
            '';
          };
        };

      # Single source of truth for per-VM SSH access:
      # - `<name>.vm` connects directly over VSOCK via systemd-ssh-proxy (matching `microvm -s`):
      #   `vsock-mux//var/lib/microvms/<name>/notify.vsock` for cloud-hypervisor and
      #   `vsock/<cid>` for QEMU/crosvm/kvmtool — bypassing guest IP/firewall entirely.
      # - `<ip>` remains available as a direct TCP fallback with the same ephemeral key.
      environment.etc."ssh/ssh_config.d/90-microvm-isolation.conf" = lib.mkIf (enabledVms != [ ]) {
        text = ''
          ${lib.concatMapStringsSep "\n" (vm: ''
            Host ${vm.name}.vm
              HostName ${vsockHostName vm}
              User ${vm.user}
          '') enabledVms}
          Host ${lib.concatMapStringsSep " " (vm: "${vm.name}.vm") enabledVms}
            ProxyCommand ${pkgs.systemd}/lib/systemd/systemd-ssh-proxy %h %p
            ProxyUseFdpass yes
            CheckHostIP no

          ${lib.concatMapStringsSep "\n" (vm: ''
            Host ${vm.ip}
              User ${vm.user}
          '') enabledVms}
          Host ${lib.concatMapStringsSep " " (vm: "${vm.name}.vm ${vm.ip}") enabledVms}
            IdentityFile ${sshPrivKey}
            IdentitiesOnly yes
            ForwardAgent no
            ForwardX11 no
            StrictHostKeyChecking no
            LogLevel ERROR
            UserKnownHostsFile /dev/null
            ConnectTimeout 5
            ServerAliveInterval 30
        '';
      };

      # Allow members of @wheel to start/stop/restart MicroVMs, keygen, and wg-proxy-host-* without interactive sudo prompts.
      security.polkit.extraConfig = ''
        polkit.addRule(function(action, subject) {
          if (action.id == "org.freedesktop.systemd1.manage-units" &&
              (/^(microvm@[a-z0-9_-]+|microvm-ssh-keys|wg-proxy-host(-[a-z0-9_-]+)?)\.service$/.test(action.lookup("unit"))) &&
              subject.isInGroup("wheel")) {
            return polkit.Result.YES;
          }
        });
      '';

      environment.systemPackages = [
        pkgs.waypipe
        vmStatus
      ]
      ++ lib.optional wgEnabled vmProxy;
    })
  ];
}
