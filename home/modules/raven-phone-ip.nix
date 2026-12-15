# Not a home-manager module: a package, imported by ssh.nix and
# raven-scrcpy.nix (mantle only).
#
# `raven-phone-ip` prints the Pixel's current LAN IPv4, found by its ethernet
# MAC. Nothing hardcodes the phone's address, so `r` / raven-scrcpy survive
# router swaps, subnet changes and DHCP lease churn (it has moved
# .1.197 -> .0.197 -> .1.19 so far). Exits 1 if the phone isn't on any LAN
# mantle is attached to; callers fall back to Tailscale.
{ pkgs, lib }:

pkgs.writeShellScriptBin "raven-phone-ip" ''
  PATH=${
    lib.makeBinPath [
      pkgs.iproute2
      pkgs.gawk
      pkgs.coreutils
      pkgs.fping
      pkgs.netcat-openbsd
    ]
  }
  mac=6c:1f:f7:74:32:59
  port=8022

  # Neighbor-table IPs for the phone's MAC. $1 = "fresh" lists only
  # entries the kernel confirmed recently; otherwise STALE ones too, fresh first.
  lookup() {
    ip -4 neigh show | awk -v m="$mac" -v only="$1" '
      tolower($0) ~ m {
        s = $NF
        if (s ~ /^(REACHABLE|DELAY|PROBE|PERMANENT)$/) print 0, $1
        else if (only != "fresh" && s != "FAILED" && s != "INCOMPLETE") print 1, $1
      }' | sort -n | awk '{print $2}'
  }

  # Ping-sweep every directly attached LAN so the kernel ARPs the phone.
  # An idle (dozing) phone takes ~2s to answer ARP — longer than fping waits —
  # so the caller keeps polling the neighbor table after this returns.
  sweep() {
    ip -4 route show scope link | awk '$2 == "dev" && $3 !~ /^(virbr|tailscale|docker|br-|veth|lo)/ {print $1}' |
      while read -r net; do
        fping -q -r 1 -i 1 -t 1000 -g "$net" >/dev/null 2>&1 || true
      done
  }

  a=$(lookup fresh | head -n1)
  if [ -z "$a" ]; then
    # Only a STALE entry (or none): trust it if sshd answers, else re-sweep.
    for c in $(lookup); do
      if nc -z -w 3 "$c" "$port" 2>/dev/null; then a=$c; break; fi
    done
  fi
  if [ -z "$a" ]; then
    sweep
    # The kernel keeps resolving the sweep's INCOMPLETE entries (3 ARP
    # probes, 1s apart) after fping exits; wait up to 5s for the phone.
    for _ in $(seq 20); do
      a=$(lookup | head -n1)
      [ -n "$a" ] && break
      sleep 0.25
    done
  fi
  if [ -z "$a" ]; then
    echo "raven-phone-ip: $mac not found on any attached LAN" >&2
    exit 1
  fi
  echo "$a"
''
