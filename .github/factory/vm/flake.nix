# The Firecracker microVM the factory's reviewer runs in, adapted from
# modelplane's review VM
# (https://github.com/modelplaneai/modelplane/blob/79590622c7e6ee7e01b4ef959bc3a5621930dfb2/hack/review-vm/flake.nix).
#
# The VM shares nothing with the runner and holds no credential. Its job
# arrives as a tar on a read-only disk (vm-job.sh and prepare-review.sh build
# it), and run-job writes its results as a tar to a second disk, which the
# runner reads without mounting. Its only network is a tap device on which the
# runner's firewall lets it reach the model guard at 192.168.100.1:8787 and
# nothing else: no route, no DNS, no IPv6.
{
  description = "Firecracker microVM for the function-kro factory's reviewer";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    # Only the agent CLI comes from unstable, whose package takes a release
    # manifest; agent-cli-manifest.json pins the version and its checksum.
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
              # The agent CLI at the version and checksums in
              # agent-cli-manifest.json, Anthropic's release manifest for
              # 2.1.345. model-guard.py's beta list was measured against this
              # version, so a bump needs both.
              agentCli = unstable.claude-code.override {
                manifest = lib.importJSON ./agent-cli-manifest.json;
              };

              # What the reviewer's commands get. Go and golangci-lint come
              # from the runner, at the versions verify used. gcc is for cgo,
              # which go test -race needs.
              agentTools = with pkgs; [
                bash
                coreutils
                curl
                diffutils
                file
                findutils
                gawk
                gcc
                git
                gnugrep
                gnumake
                gnused
                gnutar
                gzip
                jq
                patch
                procps
                python3
                ripgrep
                util-linux
                which
              ];

              # The CLI's shell prefix: it gets each Bash command as one
              # argument and runs it without the model endpoint and the
              # placeholder key, which only the CLI needs.
              commandEnv = pkgs.writeShellScript "command-env" ''
                exec ${pkgs.coreutils}/bin/env -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY ${pkgs.bash}/bin/bash -c "$1"
              '';

              runJob = pkgs.writeShellApplication {
                name = "run-job";
                runtimeInputs = with pkgs; [
                  bash
                  coreutils
                  getent
                  gnugrep
                  gawk
                  findutils
                  gnutar
                  iproute2
                  iputils
                  jq
                  procps
                  util-linux
                ];
                runtimeEnv = {
                  AGENT_CLI = lib.getExe agentCli;
                  AGENT_PATH = lib.makeBinPath agentTools;
                  # Its own store path, so it's in the VM's closure; a path
                  # into the flake's source would point at a copy of the whole
                  # repo the VM doesn't have.
                  COMMANDS_JQ = pkgs.writeText "commands.jq" (builtins.readFile ./commands.jq);
                  COMMAND_ENV = commandEnv;
                };
                text = builtins.readFile ./run-job.sh;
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
              };

              # The reviewer runs as agent, and the checkout it reads is
              # root's, so git needs telling the checkout is safe to read.
              users.users.agent = {
                isNormalUser = true;
                home = "/work/home";
                createHome = false;
              };
              programs.git = {
                enable = true;
                config.safe.directory = "/work/job/target";
              };
              # No unprivileged process may trace another, so the PR code the
              # reviewer runs, which runs as agent like the CLI, can't reach
              # into the CLI's memory to change its answer.
              boot.kernel.sysctl."kernel.yama.ptrace_scope" = 2;

              # Firecracker has no power-off device, so a halted guest leaves
              # it running. It exits on a guest reboot.
              systemd.services.agent = {
                wantedBy = [ "multi-user.target" ];
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];
                path = with pkgs; [
                  coreutils
                  gnugrep
                  gnutar
                  util-linux
                  runJob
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
                    if [ "$(tar -tf "$d" 2>/dev/null | head -n 1)" = factory-in ]; then in=$d; fi
                    if [ "$(blockdev --getsize64 "$d")" = 1073741824 ]; then out=$d; fi
                  done
                  echo "factory: in=$in out=$out"
                  mkdir -p /work/job /work/out
                  tar -xf "$in" -C /work/job --no-same-owner
                  run-job /work/job /work/out
                  echo "factory: run-job exited $?"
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
