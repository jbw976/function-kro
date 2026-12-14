# The Firecracker microVM the factory's agents run in, adapted from
# modelplane's review VM
# (https://github.com/modelplaneai/modelplane/blob/79590622c7e6ee7e01b4ef959bc3a5621930dfb2/hack/review-vm/flake.nix).
#
# The VM shares nothing with the runner and holds no credential. Its job
# arrives as a tar on a read-only disk (the repo, the prompt and config.json),
# and run-agent writes its results as a tar to a second disk, which the runner
# reads without mounting. Its only network is a tap device the runner
# firewalls: the model proxy at 192.168.100.1:8787 and the public internet,
# which go needs for modules and toolchains.
{
  description = "Firecracker microVM for the function-kro factory agents";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    # Only the agent CLI comes from unstable: 26.05 ships a much older Claude
    # Code. flake.lock pins both, so the CLI version only moves with the lock.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      nixpkgs-unstable,
      microvm,
      ...
    }:
    {
      nixosConfigurations.agent = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          microvm.nixosModules.microvm
          (
            { pkgs, lib, ... }:
            let
              unstable = import nixpkgs-unstable {
                system = "x86_64-linux";
                config.allowUnfreePredicate = pkg: lib.getName pkg == "claude-code";
              };

              runAgent = pkgs.writeShellApplication {
                name = "run-agent";
                runtimeInputs = with pkgs; [
                  coreutils
                  git
                  jq
                  procps
                  util-linux
                ];
                # The adapter calls the CLI by its store path, so the agent's
                # PATH doesn't decide which binary runs.
                runtimeEnv.AGENT_CLI = lib.getExe unstable.claude-code;
                text = builtins.readFile ./run-agent.sh;
              };
            in
            {
              system.stateVersion = "26.05";

              microvm = {
                hypervisor = "firecracker";
                vcpu = 4;
                mem = 10240;

                interfaces = [
                  {
                    type = "tap";
                    id = "vm0";
                    mac = "02:00:00:00:00:01";
                  }
                ];

                # The runner creates the tars in the directory it starts the
                # VM from. The service finds them by content and size rather
                # than by device name.
                volumes = [
                  {
                    image = "work.img";
                    mountPoint = "/work";
                    size = 20480;
                  }
                  {
                    image = "in.tar";
                    mountPoint = null;
                    autoCreate = false;
                    readOnly = true;
                  }
                  {
                    image = "out.tar";
                    mountPoint = null;
                    autoCreate = false;
                  }
                ];
              };

              networking = {
                hostName = "agent";
                useNetworkd = true;
                useDHCP = false;
                enableIPv6 = false;
                firewall.enable = false;
              };
              systemd.network.networks."10-vm0" = {
                matchConfig.MACAddress = "02:00:00:00:00:01";
                address = [ "192.168.100.2/30" ];
                routes = [ { Gateway = "192.168.100.1"; } ];
                dns = [
                  "1.1.1.1"
                  "8.8.8.8"
                ];
              };

              # The agent runs unprivileged: Claude Code refuses to skip
              # permission prompts as root, and run-agent's own files stay out
              # of the agent's reach.
              users.users.agent = {
                isNormalUser = true;
                home = "/work/home";
                createHome = false;
              };

              # Firecracker has no power-off device, so a halted guest leaves
              # it running. It exits on a guest reboot.
              systemd.services.agent = {
                wantedBy = [ "multi-user.target" ];
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                path = with pkgs; [
                  bash
                  coreutils
                  curl
                  diffutils
                  findutils
                  gawk
                  git
                  gnugrep
                  gnumake
                  gnused
                  gnutar
                  go
                  jq
                  procps
                  ripgrep
                  util-linux
                  runAgent
                ];
                serviceConfig = {
                  Type = "oneshot";
                  StandardOutput = "journal+console";
                  StandardError = "journal+console";
                };
                script = ''
                  set +e
                  in="" out=""
                  for d in /dev/vd?; do
                    if tar -tf "$d" 2>/dev/null | grep -qx factory-in; then in=$d; fi
                    if [ "$(blockdev --getsize64 "$d")" = 1073741824 ]; then out=$d; fi
                  done
                  echo "factory: in=$in out=$out"
                  mkdir -p /work/job /work/out
                  tar -xf "$in" -C /work/job
                  run-agent /work/job /work/out
                  echo "factory: run-agent exited $?"
                  tar -cf "$out" -C /work/out .
                  sync
                  ${lib.getExe' pkgs.systemd "systemctl"} reboot
                '';
              };
            }
          )
        ];
      };
    };
}
