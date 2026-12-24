#!/usr/bin/env bash
set -euo pipefail

# Runs after supabase/postgres's migrate.sh (mounted as zz-99-set-role-passwords.sh).
# Set login passwords for GoTrue (supabase_auth_admin), PostgREST (authenticator),
# and postgres so all containers connect cleanly on first boot.
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER:-supabase_admin}" --dbname "postgres" <<-SQL
  DO \$\$
  BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'postgres') THEN
      EXECUTE format('ALTER ROLE postgres WITH LOGIN PASSWORD %L', '${POSTGRES_PASSWORD}');
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN
      EXECUTE format('ALTER ROLE supabase_auth_admin WITH LOGIN PASSWORD %L', '${POSTGRES_PASSWORD}');
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
      EXECUTE format('ALTER ROLE authenticator WITH LOGIN PASSWORD %L', '${POSTGRES_PASSWORD}');
    END IF;
  END
  \$\$;
SQL
