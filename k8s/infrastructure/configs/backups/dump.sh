#!/usr/bin/env bash
# Dumps every database into DUMP_DIR/<database>/{hourly,daily}/.
# Connection settings come from the PG* environment variables.
# Exits non-zero if any database fails.
set -euo pipefail
umask 077

: "${DUMP_DIR:?}"
keep_hourly=${KEEP_HOURLY:-48}
keep_daily=${KEEP_DAILY:-14}
now=$(date -u +%Y%m%dT%H%M%SZ)

# Removes all but the newest $2 dumps in $1. Names sort by time. It counts
# files rather than age, so failing dumps never expire the good ones.
prune() {
  local files excess
  shopt -s nullglob
  files=("$1"/*.dump)
  shopt -u nullglob
  excess=$((${#files[@]} - $2))
  if ((excess > 0)); then
    rm -f -- "${files[@]:0:excess}"
  fi
}

# Called in an "if", where set -e does nothing: every step checks itself.
dump_one() {
  local db=$1 dir out
  case $db in
    */* | .*)
      echo "cannot use database name as a folder: $db" >&2
      return 1
      ;;
  esac
  dir=$DUMP_DIR/$db
  out=$dir/hourly/$now.dump
  mkdir -p "$dir/hourly" "$dir/daily" || return 1
  # Left behind by a run that was killed.
  rm -f -- "$dir"/hourly/*.tmp

  if ! PGDATABASE=$db pg_dump -w -Fc -f "$out.tmp" </dev/null; then
    rm -f -- "$out.tmp"
    return 1
  fi
  if [[ ! -s $out.tmp ]]; then
    echo "empty dump" >&2
    rm -f -- "$out.tmp"
    return 1
  fi
  mv -- "$out.tmp" "$out" || return 1
  # The day's daily is its latest good hourly, as a hard link.
  ln -f -- "$out" "$dir/daily/${now%T*}.dump" || return 1
  prune "$dir/hourly" "$keep_hourly" && prune "$dir/daily" "$keep_daily"
}

# Listed through "app", CloudNativePG's default database, which any role can
# connect to. "postgres" is left out: CNPG closes it and it holds no app data.
# Nothing else is filtered, so a database that cannot be read fails the run.
databases=$(PGDATABASE=app psql -w -XAt -v ON_ERROR_STOP=1 -c \
  "SELECT datname FROM pg_database WHERE NOT datistemplate AND datallowconn AND datname <> 'postgres' ORDER BY 1")
if [[ -z $databases ]]; then
  echo "the server listed no databases" >&2
  exit 1
fi

mkdir -p "$DUMP_DIR"
chmod 700 "$DUMP_DIR"

status=0
while IFS= read -r db; do
  if dump_one "$db"; then
    echo "dumped $db"
  else
    echo "FAILED $db" >&2
    status=1
  fi
done <<<"$databases"
exit "$status"
