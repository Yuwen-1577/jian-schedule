#!/usr/bin/env bash
set -euo pipefail

# Runs after supabase/postgres's migrate.sh (mounted as zz-99-set-role-passwords.sh).
# Set login passwords for GoTrue (supabase_auth_admin), PostgREST (authenticator),
# and postgres using psql variable quoting (:'pg_pass') so arbitrary special characters never break SQL.
psql -v ON_ERROR_STOP=1 -v pg_pass="${POSTGRES_PASSWORD}" --username "${POSTGRES_USER:-supabase_admin}" --dbname "postgres" <<'SQL'
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', rolname, :'pg_pass')
FROM pg_roles
WHERE rolname IN ('postgres', 'supabase_auth_admin', 'authenticator')
\gexec
SQL
