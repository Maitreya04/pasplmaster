#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DB="${PARTNER_SALES_GUARD_TEST_DB:-paspl_partner_sales_guard_test}"
if ! sudo -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='$DB'" | grep -q 1; then
  sudo -u postgres createdb "$DB"
fi

cd "$ROOT/supabase/scripts"
sudo -u postgres psql -v ON_ERROR_STOP=1 -d "$DB" -f test_partner_company_sales_volume_guard.sql