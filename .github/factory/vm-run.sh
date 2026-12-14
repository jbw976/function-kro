#!/usr/bin/env bash
# vm-run.sh: boots the agent VM on this runner, runs one job in it, and copies
# its results out.
#
# Env: FACTORY (factory checkout), JOB (dir from prepare.sh), OUT (results
# dir), VM_TIMEOUT_MINUTES, RUNNER_TEMP.
#
# The proxy must already be up (proxy.sh). This script never sees the key.
set -euo pipefail

# KVM: modelplane's udev rule, with --settle so the check doesn't race it.
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules > /dev/null
sudo udevadm control --reload-rules
sudo udevadm trigger --settle --name-match=kvm 2> /dev/null || true
if [ ! -w /dev/kvm ]; then
  echo "::error::No usable /dev/kvm on this runner. Re-run the job to get another runner."
  exit 1
fi

# The VM's network: a tap device with NAT to the internet. Docker sets
# FORWARD to drop, hence the explicit accepts.
sudo ip tuntap add vm0 mode tap user "$USER"
sudo ip addr add 192.168.100.1/30 dev vm0
sudo ip link set vm0 up
sudo sysctl -qw net.ipv4.ip_forward=1
uplink=$(ip route show default | awk '{print $5; exit}')
sudo iptables -t nat -A POSTROUTING -s 192.168.100.0/30 -o "$uplink" -j MASQUERADE
sudo iptables -I FORWARD 1 -o vm0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
sudo iptables -I FORWARD 1 -i vm0 -o "$uplink" -j ACCEPT
# Inserted last so they're checked first: no private ranges, link-local
# (cloud metadata) or Azure's host endpoint, which the runner itself trusts.
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 168.63.129.16/32; do
  sudo iptables -I FORWARD 1 -i vm0 -d "$net" -j DROP
done
# On the runner itself the VM may reach the proxy port and nothing else.
sudo iptables -I INPUT 1 -i vm0 -j DROP
sudo iptables -I INPUT 1 -i vm0 -p tcp -d 192.168.100.1 --dport 8787 -j ACCEPT
sudo iptables -I INPUT 1 -i vm0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

echo "::group::nix build the VM"
nix build "$FACTORY/.github/factory/vm#nixosConfigurations.agent.config.microvm.declaredRunner" -o "$RUNNER_TEMP/vmrun"
echo "::endgroup::"

vmdir=$RUNNER_TEMP/vm
mkdir -p "$vmdir"
touch "$JOB/factory-in"
tar -cf "$vmdir/in.tar" -C "$JOB" factory-in repo prompt.md config.json
truncate -s 1G "$vmdir/out.tar"

# Firecracker logs a flood of harmless MissingAddressRange port-IO lines.
echo "::group::VM console"
rc=0
(cd "$vmdir" && timeout "${VM_TIMEOUT_MINUTES}m" "$RUNNER_TEMP/vmrun/bin/microvm-run" < /dev/null 2>&1) \
  | grep --line-buffered -v MissingAddressRange || rc=$?
echo "::endgroup::"
echo "VM exited (pipeline status ${rc})"

# Only the files the contract names leave the VM's tar. A missing result.json
# means the run didn't finish, and the next job treats it that way.
mkdir -p "$OUT"
for f in result.json diff.patch summary.md findings.json; do
  tar -xf "$vmdir/out.tar" -C "$OUT" "./$f" 2> /dev/null || true
done
ls -l "$OUT"
if [ ! -s "$OUT/result.json" ]; then
  echo '{"finished": false, "subtype": "no result from the VM"}' > "$OUT/result.json"
fi
cat "$OUT/result.json"
