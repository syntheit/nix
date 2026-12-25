#!/usr/bin/env bash
# Lets foyer read the phone's CPU temperatures and nothing else. Run on raven,
# once per Termux install; running it again changes nothing.
#
# Adds foyer's key (secrets/raven-foyer-phone.yaml) to Termux's authorized_keys,
# tied to a script that prints one °C value per CPU cluster. Other keys stay.
set -euo pipefail

PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINjQlc7bGzNNyH/Hy0VYq4NHmME5q0BwSu9K+qSgrfJU foyer@raven phone temperatures"
GATEWAY=$(ip route | awk '/default/ {print $3; exit}')
phone() { ssh -p 8022 -i ~/.ssh/mainkey -o BatchMode=yes -o StrictHostKeyChecking=no "$GATEWAY" "$@"; }

# Android's sh can't write the temp files heredocs need, so both scripts go over stdin.
phone 'cat > "$HOME/foyer-temps.sh"' <<'TEMPS'
for z in /sys/class/thermal/thermal_zone*/; do
  case "$(cat "$z/type" 2>/dev/null)" in
    BIG|MID|LITTLE) echo $(( $(cat "$z/temp") / 1000 )) ;;
  esac
done
TEMPS

phone "PUBKEY='$PUBKEY' sh -s" <<'KEYS'
set -eu
keys="$HOME/.ssh/authorized_keys"
if grep -qF "$PUBKEY" "$keys"; then
  echo "Key already authorized."
else
  cp "$keys" "$keys.before-foyer"
  # A last line without a newline would swallow the new entry.
  [ -z "$(tail -c1 "$keys")" ] || echo >> "$keys"
  printf 'restrict,command="sh %s/foyer-temps.sh" %s\n' "$HOME" "$PUBKEY" >> "$keys"
  echo "Key added."
fi
echo "Temperatures now:"
sh "$HOME/foyer-temps.sh"
KEYS
