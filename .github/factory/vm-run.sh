#!/usr/bin/env bash
# vm-run.sh: boots the VM on this runner, runs the job vm-job.sh prepared in
# $JOB in it (vm/run-job.sh), and copies its results to $OUT. Fails when the
# VM couldn't run the job at all, so a broken VM fails the job rather than
# passing as a review that merely didn't finish.
#
# Env: FACTORY (factory checkout), JOB, OUT, VM_TIMEOUT_MINUTES, RUNNER_TEMP.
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

# The VM's network ends at this runner. It gets a tap device and no IPv6 on
# it. Nothing it sends is forwarded (Docker turns forwarding on for the
# whole runner), so it has no way to the internet, the metadata service or
# any private range, and on the runner itself it reaches the model guard's
# port and nothing else. proxy.sh already drops that port on every other
# interface.
sudo ip tuntap add vm0 mode tap user "$USER"
sudo ip addr add 192.168.100.1/30 dev vm0
sudo sysctl -qw net.ipv6.conf.vm0.disable_ipv6=1
sudo ip link set vm0 up
sudo iptables -I FORWARD 1 -i vm0 -j DROP
sudo iptables -I FORWARD 1 -o vm0 -j DROP
sudo iptables -I INPUT 1 -i vm0 -j DROP
sudo iptables -I INPUT 1 -i vm0 -p tcp -d 192.168.100.1 --dport 8787 -j ACCEPT

echo "::group::nix build the VM"
nix build "$FACTORY/.github/factory/vm#nixosConfigurations.agent.config.microvm.declaredRunner" -o "$RUNNER_TEMP/vmrun"
echo "::endgroup::"

# The VM's service finds the job disk by its first member, factory-in.
vmdir=$RUNNER_TEMP/vm
mkdir -p "$vmdir"
touch "$JOB/factory-in"
find "$JOB" -mindepth 1 -maxdepth 1 ! -name factory-in -printf '%f\0' | tar -cf "$vmdir/in.tar" -C "$JOB" factory-in --null -T -
truncate -s 1G "$vmdir/out.tar"
echo "job disk: $(du -h "$vmdir/in.tar" | cut -f1)"

# Everything from the VM prints with workflow commands stopped, under a token
# the VM never sees, so nothing it prints acts on this run. Firecracker logs
# a flood of harmless MissingAddressRange port-IO lines.
stop=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
echo "::group::VM console"
echo "::stop-commands::${stop}"
rc=0
(cd "$vmdir" && timeout "${VM_TIMEOUT_MINUTES}m" "$RUNNER_TEMP/vmrun/bin/microvm-run" < /dev/null 2>&1) \
  | grep --line-buffered -v MissingAddressRange || rc=$?
echo "::${stop}::"
echo "::endgroup::"
echo "VM exited (pipeline status ${rc})"

bash "$FACTORY/.github/factory/take-out.sh" "$vmdir/out.tar" "$OUT"

echo "::group::model guard log"
echo "::stop-commands::${stop}"
cat "$RUNNER_TEMP/model-guard.log" || true
echo "::${stop}::"
echo "::endgroup::"

if [ ! -f "$OUT/cost.json" ]; then
  echo "::error::The VM didn't finish its job: no cost.json in its output."
  exit 1
fi
# What the guard forwarded and what the answers cost at list prices, from
# its state file, which only the guard writes, next to the CLI's own counters.
jq --slurpfile g "$RUNNER_TEMP/model-guard-state.json" \
  '.model_requests = $g[0].forwarded | .model_spent_usd = $g[0].spent_usd' "$OUT/cost.json" > "$OUT/cost.tmp"
mv "$OUT/cost.tmp" "$OUT/cost.json"
jq . "$OUT/cost.json"
