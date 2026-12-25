{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  sshKeyDir = cfg.sshKeyDir;
  sshPrivKey = "${sshKeyDir}/id_ed25519";

  allVmNames = builtins.attrNames cfg.vms;
  enabledVmNames = builtins.filter (name: cfg.vms.${name}.enable) allVmNames;

  mkEnsureVmSnippet = vmName: ip: ''
    mkdir -p "$HOME/.local/state"
    if [ ! -r "${sshPrivKey}" ]; then
      systemctl start microvm-ssh-keys.service
    fi
    if ! systemctl is-active --quiet "microvm@${vmName}.service"; then
      echo "Starting microvm@${vmName}..." >&2
      systemctl start "microvm@${vmName}.service"
    fi
    for _ in $(seq 1 60); do
      if ${lib.getExe' pkgs.netcat "nc"} -z -w 1 ${ip} 22 2>/dev/null; then
        break
      fi
      sleep 0.25
    done
  '';

  # General Waypipe-over-VSOCK GUI launcher for any GPU-enabled MicroVM.
  # - Uses direct uncompressed AF_VSOCK (`--vsock --compress none`) to avoid OpenSSH
  #   encryption, TCP/TAP framing, and LZ4 CPU overhead on video frames.
  # - Attaches Sway/Wayland security-context-v1 (`--secctx`) isolation.
  # - When `defaultCommand` is set, invoking with no arguments runs `defaultCommand`;
  #   otherwise a command must be supplied on the command line (e.g. `vm-aidev-gui <cmd>`).
  mkVmGuiLauncher =
    {
      name,
      vmName,
      user ? cfg.vms.${vmName}.user,
      ip ? cfg.vms.${vmName}.ip,
      defaultCommand ? null,
      titlePrefix ? "[${vmName}] ",
      secctx ? "microvm-${vmName}",
    }:
    let
      sshTarget =
        if user == cfg.vms.${vmName}.user && ip == cfg.vms.${vmName}.ip then
          "${cfg.vms.${vmName}.name}.vm"
        else
          "${user}@${ip}";
    in
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = with pkgs; [
        systemd
        openssh
        waypipe
        netcat
        coreutils
      ];
      text = ''
        ${
          if defaultCommand == null then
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
        ${mkEnsureVmSnippet vmName ip}
        port=$(shuf -i 20000-60000 -n 1)
        waypipe --vsock -s "$port" --compress none --secctx ${lib.escapeShellArg secctx} --title-prefix ${lib.escapeShellArg titlePrefix} client &
        wp_pid=$!
        cleanup() {
          kill "$wp_pid" 2>/dev/null || true
          wait "$wp_pid" 2>/dev/null || true
        }
        trap cleanup EXIT INT TERM
        sleep 0.2
        remote_cmd=$(printf '%q ' "$@")
        # shellcheck disable=SC2029
        ssh ${sshTarget} "exec waypipe --vsock -s 2:$port --compress none server -- $remote_cmd"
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
      nameSuffix ? " (MicroVM)",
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
            src_desktop = candidates[0]

        lines = src_desktop.read_text(encoding="utf-8").splitlines()

        # Detect original Icon= in [Desktop Entry] so we can expose matching package icons
        # under a non-colliding `${desktopId}` name.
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
      defaultCommand ? null,
      desktopFile ? null,
      desktopName ? null,
      nameSuffix ? " (MicroVM)",
      extraKeywords ? [ ],
    }:
    let
      resolvedLauncher =
        if launcher != null then
          launcher
        else if binName != null then
          mkVmGuiLauncher {
            name = binName;
            inherit vmName user defaultCommand;
          }
        else if vmName == "browser" then
          vmBrowser
        else if vmName == "aidev" then
          vmAidevGui
        else
          mkVmGuiLauncher {
            name = "vm-${vmName}-gui";
            inherit vmName user defaultCommand;
          };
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
    lib.optional (binName != null && launcher == null) resolvedLauncher ++ [ desktop ];

  vmBrowser = mkVmGuiLauncher {
    name = "vm-browser";
    vmName = "browser";
    defaultCommand = "firefox-devedition";
  };

  # Wrapped desktop entries (and optional CLI shims) for GUI apps running in the browser MicroVM.
  # Additional apps (e.g. zotero) can be added here with a single `mkVmApp` call once installed in the VM.
  browserVmApps = lib.concatLists [
    (mkVmApp {
      pkg = pkgs.firefox-devedition;
      desktopId = "vm-browser";
      vmName = "browser";
      launcher = vmBrowser;
      desktopFile = "firefox-devedition.desktop";
      desktopName = "VM Browser (Firefox Developer Edition)";
      extraKeywords = [
        "vm-browser"
        "browser"
        "firefox"
      ];
    })
    (mkVmApp {
      pkg = pkgs.chromium;
      desktopId = "vm-chromium";
      vmName = "browser";
      binName = "vm-chromium";
      defaultCommand = "chromium";
      desktopFile = "chromium-browser.desktop";
      desktopName = "VM Chromium";
      extraKeywords = [
        "vm-chromium"
        "browser"
        "chromium"
        "chrome"
      ];
    })
  ];

  vmAidev = pkgs.writeShellApplication {
    name = "vm-aidev";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      netcat
      coreutils
    ];
    text = ''
      ${mkEnsureVmSnippet "aidev" cfg.vms.aidev.ip}
      if [ "$#" -eq 0 ]; then
        exec ssh -t ${cfg.vms.aidev.name}.vm "cd /workspace && exec \$SHELL -l"
      else
        exec ssh -t ${cfg.vms.aidev.name}.vm -- "$@"
      fi
    '';
  };

  vmAidevGui = mkVmGuiLauncher {
    name = "vm-aidev-gui";
    vmName = "aidev";
  };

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
      for vm in netproxy fileshare browser aidev; do
        state=$(systemctl is-active "microvm@$vm.service" 2>/dev/null || true)
        printf "%-12s %s\n" "$vm" "$state"
      done
    '';
  };

  # Dynamic runtime controller for WireGuard-based per-VM proxy routing and netproxy's TUN proxy.
  vmProxy = pkgs.writeShellApplication {
    name = "vm-proxy";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      coreutils
    ];
    text = ''
      usage() {
        cat >&2 <<'EOF'
      Usage:
        vm-proxy status                     Show wg-proxy state per VM & netproxy TUN state
        vm-proxy on  <browser|aidev|fileshare|host>   Route target through netproxy via WireGuard
        vm-proxy off <browser|aidev|fileshare|host>   Bypass netproxy (direct NAT) for target
        vm-proxy tun <on|off|status>        Enable/disable sing-box TUN capture inside netproxy
      EOF
        exit 1
      }

      vm_ip() {
        case "$1" in
          netproxy)  echo "${cfg.vms.netproxy.ip}" ;;
          fileshare) echo "${cfg.vms.fileshare.ip}" ;;
          browser)   echo "${cfg.vms.browser.ip}" ;;
          aidev)     echo "${cfg.vms.aidev.ip}" ;;
          *)         return 1 ;;
        esac
      }

      ssh_vm() {
        local ip="$1"
        shift
        mkdir -p "$HOME/.local/state"
        if [ ! -r "${sshPrivKey}" ]; then
          systemctl start microvm-ssh-keys.service
        fi
        ssh "root@$ip" -- "$@"
      }

      cmd="''${1:-status}"
      case "$cmd" in
        status)
          net_state=$(systemctl is-active microvm@netproxy.service 2>/dev/null || true)
          if [ "$net_state" = "active" ]; then
            tun_state=$(ssh_vm "${cfg.vms.netproxy.ip}" "systemctl is-active sing-box.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
            wg_srv=$(ssh_vm "${cfg.vms.netproxy.ip}" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
          else
            tun_state="vm-stopped"
            wg_srv="vm-stopped"
          fi
          printf "%-12s vm=%-10s wg-server=%-12s sing-box-tun=%s\n" "netproxy" "$net_state" "$wg_srv" "$tun_state"

          host_wg=$(systemctl is-active wg-proxy-host.service 2>/dev/null || true)
          printf "%-12s vm=%-10s wg-proxy=%s\n" "host" "bare-metal" "$host_wg"

          for vm in fileshare browser aidev; do
            st=$(systemctl is-active "microvm@$vm.service" 2>/dev/null || true)
            if [ "$st" = "active" ]; then
              ip=$(vm_ip "$vm")
              wg_st=$(ssh_vm "$ip" "systemctl is-active wg-proxy.service 2>/dev/null || true" 2>/dev/null || echo "unreachable")
            else
              wg_st="vm-stopped"
            fi
            printf "%-12s vm=%-10s wg-proxy=%s\n" "$vm" "$st" "$wg_st"
          done
          ;;

        on|off)
          target="''${2:-}"
          [ -n "$target" ] || usage
          action="start"
          [ "$cmd" = "off" ] && action="stop"

          if [ "$target" = "host" ]; then
            exec systemctl "$action" wg-proxy-host.service
          fi

          ip=$(vm_ip "$target") || usage
          if ! systemctl is-active --quiet "microvm@$target.service"; then
            echo "microvm@$target.service is not running." >&2
            exit 1
          fi
          if [ "$cmd" = "on" ] && ! systemctl is-active --quiet microvm@netproxy.service; then
            echo "Starting microvm@netproxy.service first..." >&2
            systemctl start microvm@netproxy.service
          fi
          ssh_vm "$ip" "systemctl $action wg-proxy.service"
          echo "$target: wg-proxy $cmd"
          ;;

        tun)
          sub="''${2:-status}"
          if ! systemctl is-active --quiet microvm@netproxy.service; then
            echo "microvm@netproxy.service is not running." >&2
            exit 1
          fi
          case "$sub" in
            on)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl start sing-box.service"
              echo "netproxy: sing-box TUN enabled"
              ;;
            off)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl stop sing-box.service"
              echo "netproxy: sing-box TUN disabled (direct NAT forwarding)"
              ;;
            status)
              ssh_vm "${cfg.vms.netproxy.ip}" "systemctl status sing-box.service --no-pager"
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
  config = lib.mkIf cfg.enable {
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

            chown "${prefs.owner}:${prefs.ownerGroup}" "$KEY_DIR/id_ed25519"
            chmod 0400 "$KEY_DIR/id_ed25519"

            install -m 0444 -o root -g root "$KEY_DIR/id_ed25519.pub" "$PUB_DIR/authorized_keys"
          '';
        };
      };

    # Configure host SSH client so direct `ssh aidev.vm`, `ssh browser.vm`, `ssh <vm-ip>`,
    # launchers, and VS Code Remote-SSH share a single source of truth for per-VM HostName,
    # User, ephemeral key, and hardened connection options.
    environment.etc."ssh/ssh_config.d/90-microvm-isolation.conf".text = ''
      ${lib.concatMapStringsSep "\n" (
        vmName:
        let
          vm = cfg.vms.${vmName};
        in
        ''
          Host ${vm.name}.vm ${vm.ip}
            HostName ${vm.ip}
            User ${vm.user}
        ''
      ) allVmNames}
      Host ${lib.concatMapStringsSep " " (vmName: "${cfg.vms.${vmName}.name}.vm ${cfg.vms.${vmName}.ip}") allVmNames}
        IdentityFile ${sshPrivKey}
        IdentitiesOnly yes
        ForwardAgent no
        ForwardX11 no
        StrictHostKeyChecking accept-new
        UserKnownHostsFile ~/.local/state/microvm-known-hosts
        ConnectTimeout 5
        ServerAliveInterval 30
    '';

    # Dedicated host-side directories shared into specific MicroVMs (least privilege).
    systemd.tmpfiles.rules =
      lib.optional cfg.vms.browser.enable "d ${prefs.home}/Downloads/browser-vm 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.aidev.enable "d ${prefs.home}/Workspace/sandbox 0750 ${prefs.owner} ${prefs.ownerGroup} -"
      ++ lib.optional cfg.vms.fileshare.enable "d /var/lib/microvms/fileshare/shared 0770 ${prefs.owner} ${prefs.ownerGroup} -";

    # Allow members of @wheel to start/stop/restart MicroVMs, keygen, and wg-proxy-host without interactive sudo prompts.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            (/^(microvm@[a-z0-9_-]+|microvm-ssh-keys|wg-proxy-host)\.service$/.test(action.lookup("unit"))) &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';

    environment.systemPackages =
      [
        pkgs.waypipe
        vmStatus
      ]
      ++ lib.optional (cfg.wgProxy.enable && cfg.vms.netproxy.enable) vmProxy
      ++ lib.optionals cfg.vms.browser.enable ([ vmBrowser ] ++ browserVmApps)
      ++ lib.optionals cfg.vms.aidev.enable [
        vmAidev
        vmAidevGui
      ]
      ++ lib.optional cfg.vms.fileshare.enable (vmCtl "fileshare")
      ++ lib.optional cfg.vms.netproxy.enable (vmCtl "netproxy");
  };
}
