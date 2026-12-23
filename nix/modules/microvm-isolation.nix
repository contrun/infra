{
  config,
  lib,
  pkgs,
  prefs,
  ...
}:

let
  cfg = config.prefs.microvmIsolation;
  subnet = cfg.subnetPrefix;

  vmMeta = {
    fileshare = {
      ip = "${subnet}.10";
      user = "share";
      tap = "vm-fileshare";
    };
    netproxy = {
      ip = "${subnet}.11";
      user = "root";
      tap = "vm-netproxy";
    };
    browser = {
      ip = "${subnet}.20";
      user = "user";
      tap = "vm-browser";
    };
    aidev = {
      ip = "${subnet}.30";
      user = "dev";
      tap = "vm-aidev";
    };
  };

  sshBaseArgs = [
    "-o"
    "ForwardAgent=no"
    "-o"
    "ForwardX11=no"
    "-o"
    "StrictHostKeyChecking=accept-new"
    "-o"
    "UserKnownHostsFile=$HOME/.local/state/microvm-known-hosts"
    "-o"
    "ConnectTimeout=5"
    "-o"
    "ServerAliveInterval=30"
  ];

  sshArgsStr = lib.concatStringsSep " " sshBaseArgs;

  mkEnsureVmSnippet = vmName: ip: ''
    mkdir -p "$HOME/.local/state"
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

  vmBrowser = pkgs.writeShellApplication {
    name = "vm-browser";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      waypipe
      netcat
      coreutils
    ];
    text = ''
      ${mkEnsureVmSnippet "browser" vmMeta.browser.ip}
      cmd="''${*:-firefox-devedition}"
      exec waypipe --compress lz4 ssh ${sshArgsStr} ${vmMeta.browser.user}@${vmMeta.browser.ip} -- "$cmd"
    '';
  };

  vmAidev = pkgs.writeShellApplication {
    name = "vm-aidev";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      netcat
      coreutils
    ];
    text = ''
      ${mkEnsureVmSnippet "aidev" vmMeta.aidev.ip}
      if [ "$#" -eq 0 ]; then
        exec ssh -t ${sshArgsStr} ${vmMeta.aidev.user}@${vmMeta.aidev.ip} "cd /workspace && exec \$SHELL -l"
      else
        exec ssh -t ${sshArgsStr} ${vmMeta.aidev.user}@${vmMeta.aidev.ip} -- "$@"
      fi
    '';
  };

  vmAidevGui = pkgs.writeShellApplication {
    name = "vm-aidev-gui";
    runtimeInputs = with pkgs; [
      systemd
      openssh
      waypipe
      netcat
      coreutils
    ];
    text = ''
      if [ "$#" -eq 0 ]; then
        echo "Usage: vm-aidev-gui <command> [args...]" >&2
        exit 1
      fi
      ${mkEnsureVmSnippet "aidev" vmMeta.aidev.ip}
      exec waypipe --compress lz4 ssh ${sshArgsStr} ${vmMeta.aidev.user}@${vmMeta.aidev.ip} -- "$@"
    '';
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
in
{
  options.prefs.microvmIsolation = {
    enable = lib.mkEnableOption "host hardening and compartmentalized MicroVM isolation (netproxy, fileshare, browser, aidev)";

    hardenHost = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Apply host-level security hardening (firewall, SSH lockdown, sysctl hardening, localhost-only CUPS).";
    };

    subnetPrefix = lib.mkOption {
      type = lib.types.str;
      default = "10.177.0";
      description = "IPv4 /24 prefix for the dedicated microbr0 bridge.";
    };

    enableNetproxyLocalForward = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Forward host 127.0.0.1:7890 and [::1]:7890 to netproxy MicroVM (10.177.0.11:7890) via sandboxed systemd-socket-proxyd.";
    };

    exposeFileshareToLan = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Forward SMB (445/tcp) from host LAN interface into the fileshare MicroVM. Disabled by default for laptop safety.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Dedicated bridge + L2-isolated TAP ports for MicroVMs.
        # Untrusted VMs (fileshare, browser, aidev) have Isolated=true on the Linux bridge,
        # preventing direct L2/ARP/IP communication between them.
        # vm-netproxy is non-isolated so browser/aidev can reach its proxy port (7890),
        # while netproxy's own firewall strictly permits only 7890 from 10.177.0.0/24.
        systemd.network = {
          netdevs."30-microbr0" = {
            netdevConfig = {
              Kind = "bridge";
              Name = "microbr0";
            };
          };

          networks."30-microbr0" = {
            matchConfig.Name = "microbr0";
            address = [ "${subnet}.1/24" ];
            networkConfig = {
              ConfigureWithoutCarrier = true;
              IPMasquerade = "no";
            };
            linkConfig.RequiredForOnline = "no";
          };

          networks."31-vm-netproxy" = {
            matchConfig.Name = vmMeta.netproxy.tap;
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = false;
            linkConfig.RequiredForOnline = "no";
          };

          networks."32-vm-isolated" = {
            matchConfig.Name = [
              vmMeta.fileshare.tap
              vmMeta.browser.tap
              vmMeta.aidev.tap
            ];
            networkConfig.Bridge = "microbr0";
            bridgeConfig.Isolated = true;
            linkConfig.RequiredForOnline = "no";
          };
        };

        networking.extraHosts = ''
          ${vmMeta.fileshare.ip} fileshare.vm
          ${vmMeta.netproxy.ip} netproxy.vm
          ${vmMeta.browser.ip} browser.vm
          ${vmMeta.aidev.ip} aidev.vm
        '';

        # NAT outbound traffic from microbr0 over whichever uplink (wlan0/eno2) is active.
        networking.nat = {
          enable = true;
          internalInterfaces = [ "microbr0" ];
          forwardPorts = lib.optionals cfg.exposeFileshareToLan [
            {
              sourcePort = 445;
              proto = "tcp";
              destination = "${vmMeta.fileshare.ip}:445";
            }
          ];
        };

        # Dedicated host-side directories shared into specific MicroVMs (least privilege).
        systemd.tmpfiles.rules = [
          "d ${prefs.home}/Downloads/browser-vm 0750 ${prefs.owner} ${prefs.ownerGroup} -"
          "d ${prefs.home}/Workspace/sandbox 0750 ${prefs.owner} ${prefs.ownerGroup} -"
          "d /var/lib/microvms/fileshare/shared 0770 ${prefs.owner} ${prefs.ownerGroup} -"
        ];

        # Allow members of @wheel to start/stop/restart MicroVMs without interactive sudo prompts
        # when launching `vm-browser` or `vm-aidev`.
        security.polkit.extraConfig = ''
          polkit.addRule(function(action, subject) {
            if (action.id == "org.freedesktop.systemd1.manage-units" &&
                /^microvm@[a-z0-9_-]+\.service$/.test(action.lookup("unit")) &&
                subject.isInGroup("wheel")) {
              return polkit.Result.YES;
            }
          });
        '';

        environment.systemPackages = [
          pkgs.waypipe
          vmBrowser
          vmAidev
          vmAidevGui
          (vmCtl "fileshare")
          (vmCtl "netproxy")
          vmStatus
        ];
      }

      # Transparent localhost:7890 -> netproxy VM (10.177.0.11:7890) forwarder so
      # existing host applications configured for 127.0.0.1:7890 continue working seamlessly
      # without running sing-box or clash-verge as root on the host.
      (lib.mkIf cfg.enableNetproxyLocalForward {
        systemd.sockets.netproxy-local-forward = {
          description = "Localhost proxy socket forwarded to netproxy MicroVM";
          wantedBy = [ "sockets.target" ];
          socketConfig = {
            ListenStream = [
              "127.0.0.1:7890"
              "[::1]:7890"
            ];
            ReusePort = true;
          };
        };

        systemd.services.netproxy-local-forward = {
          description = "Forward localhost:7890 to netproxy MicroVM";
          requires = [ "netproxy-local-forward.socket" ];
          after = [
            "netproxy-local-forward.socket"
            "microvm@netproxy.service"
          ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=5m ${vmMeta.netproxy.ip}:7890";
            DynamicUser = true;
            NoNewPrivileges = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
            ];
          };
        };
      })

      # Host security hardening + strict nftables VM egress/isolation rules.
      (lib.mkIf cfg.hardenHost {
        networking.firewall = {
          enable = lib.mkForce true;
          # Loose rpfilter is required so Tailscale and VPN return traffic work cleanly.
          checkReversePath = "loose";
          filterForward = true;

          # Keep Tailscale mesh access working; do NOT trust microbr0 (VMs cannot initiate connections to host).
          trustedInterfaces = [ "tailscale0" ];

          # Only open minimal host ports needed for laptop UX (Tailscale UDP, Syncthing, KDE Connect).
          allowedTCPPorts = [
            22000 # Syncthing
          ];
          allowedUDPPorts = [
            config.services.tailscale.port
            22000 # Syncthing QUIC
            21027 # Syncthing discovery
          ];
          allowedTCPPortRanges = [
            {
              from = 1714;
              to = 1764;
            } # KDE Connect
          ];
          allowedUDPPortRanges = [
            {
              from = 1714;
              to = 1764;
            } # KDE Connect
          ];

          # Forward-allow rules (nftables inet nixos-fw):
          # - Run BEFORE networking.nat's `iifname { "microbr0" } accept` via lib.mkBefore.
          # - Explicitly DROP MicroVM traffic to RFC1918 LANs, Tailscale CGNAT (100.64.0.0/10),
          #   link-local, or private IPv6 ranges; public internet traffic then falls through
          #   to networking.nat's internalInterfaces accept rule.
          # - Preserve existing libvirtd / podman forwarding when used.
          extraForwardRules = lib.mkBefore ''
            iifname "microbr0" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } drop comment "Block MicroVMs from LAN, Tailscale, and private IPv4"
            iifname "microbr0" ip6 daddr { fc00::/7, fe80::/10 } drop comment "Block MicroVMs from private IPv6"
            iifname { "virbr0", "podman*" } accept comment "Allow legacy libvirt/podman forwarding"
            oifname { "virbr0", "podman*" } accept comment "Allow return traffic to libvirt/podman"
          '';
        };

        # Lock down host SSH daemon.
        services.openssh.settings = {
          PermitRootLogin = lib.mkForce "no";
          PasswordAuthentication = lib.mkDefault false;
          GatewayPorts = lib.mkForce "no";
        };

        # Eliminate cups-browsed RCE vector and keep CUPS strictly localhost-only if enabled.
        services.printing = {
          browsing = lib.mkForce false;
          listenAddresses = lib.mkForce [ "127.0.0.1:631" ];
        };

        # Harden kernel sysctls against local privilege escalation / info leaks.
        boot.kernel.sysctl = {
          "kernel.kptr_restrict" = lib.mkForce 2;
          "kernel.dmesg_restrict" = lib.mkDefault 1;
          "kernel.perf_event_paranoid" = lib.mkForce 2;
          "kernel.unprivileged_bpf_disabled" = lib.mkDefault 1;
          "net.ipv4.conf.all.route_localnet" = lib.mkForce 0;
          "net.ipv4.conf.default.route_localnet" = lib.mkForce 0;
        };
      })
    ]
  );
}
