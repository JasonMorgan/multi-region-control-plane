#!/bin/sh
# Idempotent schema/ownership grants for the Platform's database.
# Runs as the database superuser (PGUSER/PGPASSWORD from the db-superuser
# Secret, which an ExternalSecret produces from OpenBao) before the
# Platform's first start, for every user in DB_IAM_USERS (space-separated):
#   - GRANT ALL ON SCHEMA public, so the user can create kine's tables;
#   - membership in the NOLOGIN role platform-kine-owner, which owns the
#     database and the kine table, so any of those users can use and alter
#     them whichever created them;
#   - the user granted to the superuser, which ALTER ... OWNER needs on
#     Cloud SQL (its postgres user is cloudsqlsuperuser, not a real
#     superuser). Skipped when the user is the superuser itself.
# Plain GRANT is idempotent, so rerunning (each region runs this) is safe.
#
# Never use the dollar-brace variable form in this file: Flux's
# post-build substitution would treat it as a variable to fill in (and
# fail the build), and a doubled dollar sign is its escape for one. Plain
# $VAR is left alone.
set -eu

require() { [ -n "$2" ] || { echo "$1 is empty" >&2; exit 1; }; }
require PGHOST "$PGHOST"
require PGUSER "$PGUSER"
require PGPASSWORD "$PGPASSWORD"
require PGDATABASE "$PGDATABASE"
require DB_IAM_USERS "$DB_IAM_USERS"

tries=0
until pg_isready -q -t 5; do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || { echo "database $PGHOST never became reachable" >&2; exit 1; }
  echo "waiting for $PGHOST ..."
  sleep 5
done

sql=/tmp/grants.sql
: > "$sql"
for u in $DB_IAM_USERS; do
  printf 'GRANT ALL ON SCHEMA public TO "%s";\n' "$u" >> "$sql"
done
cat >> "$sql" <<'SQL'
DO $kine_owner_role$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'platform-kine-owner') THEN
    CREATE ROLE "platform-kine-owner" NOLOGIN;
  END IF;
END $kine_owner_role$;
SQL
for u in $DB_IAM_USERS; do
  printf 'GRANT "platform-kine-owner" TO "%s";\n' "$u" >> "$sql"
  if [ "$u" != "$PGUSER" ]; then
    printf 'GRANT "%s" TO "%s";\n' "$u" "$PGUSER" >> "$sql"
  fi
done
printf 'ALTER DATABASE "%s" OWNER TO "platform-kine-owner";\n' "$PGDATABASE" >> "$sql"
cat >> "$sql" <<'SQL'
DO $kine_owner_table$ BEGIN
  IF to_regclass('public.kine') IS NOT NULL THEN
    EXECUTE 'ALTER TABLE kine OWNER TO "platform-kine-owner"';
  END IF;
END $kine_owner_table$;
SQL

echo "granting to: $DB_IAM_USERS"
psql -v ON_ERROR_STOP=1 -f "$sql"
echo "done"
