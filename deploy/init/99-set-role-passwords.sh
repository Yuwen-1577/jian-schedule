#!/usr/bin/env bash
set -euo pipefail

# Set login passwords for GoTrue (supabase_auth_admin) and PostgREST (authenticator)
# on first PostgreSQL initialization so auth & rest connect cleanly on first boot.
psql -v ON_ERROR_STOP=1 --username "postgres" --dbname "postgres" <<-SQL
  DO \$\$
  BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN
      EXECUTE format('ALTER ROLE supabase_auth_admin WITH LOGIN PASSWORD %L', '${POSTGRES_PASSWORD}');
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
      EXECUTE format('ALTER ROLE authenticator WITH LOGIN PASSWORD %L', '${POSTGRES_PASSWORD}');
    END IF;
  END
  \$\$;
SQL
