#!/bin/bash
# Runs inside yugabyteci/yb_build_infra_almalinux9_x86_64 as a non-root user.
# Builds the branch's parent (stock master) and runs the #38543 repro, then
# applies only the router.c fix, rebuilds odyssey, and runs it again.
set -uo pipefail
cd /src
FIX_SHA=$(git rev-parse HEAD~1)      # the #38543 fix commit; HEAD adds ci-repro/
OUT=/out
mkdir -p "$OUT"
export PATH="$HOME/.local/bin:$PATH"
python3 -m pip install --user -q uv

build() {
  ./yb_build.sh release "$@" --sj --skip-pg-parquet --no-ybc 2>&1 | tail -40
}

run_repro() {
  local label=$1 base=/tmp/yb-$1
  python3 bin/yugabyted start --advertise_address 127.0.0.1 --base_dir "$base" \
    --tserver_flags="enable_ysql_conn_mgr=true,allowed_preview_flags_csv={enable_ysql_conn_mgr},ysql_conn_mgr_log_settings=log_debug" \
    > "$OUT/yugabyted-$label.txt" 2>&1 || { tail -30 "$OUT/yugabyted-$label.txt"; return 1; }
  for i in $(seq 1 60); do
    build/latest/postgres/bin/ysqlsh -h 127.0.0.1 -p 5433 -U yugabyte -c 'select 1' >/dev/null 2>&1 && break
    sleep 2
  done
  echo "===== repro on $label"
  uv run ci-repro/repro.py --host 127.0.0.1 --port 5433 --tries "${TRIES:-40}" 2>&1 | tee "$OUT/repro-$label.txt"
  mkdir -p "$OUT/logs-$label"
  cp "$base"/logs/tserver/ysql-conn-mgr* "$OUT/logs-$label/" 2>/dev/null || find "$base" -name 'ysql-conn-mgr*' -exec cp {} "$OUT/logs-$label/" \;
  echo "IOV-pending detaches on $label: $(cat "$OUT/logs-$label"/* 2>/dev/null | grep -c "Client disconnected and server's IOV buffer has pending data")"
  echo "YbObjectDropped seen on $label: $(cat "$OUT/logs-$label"/* 2>/dev/null | grep -c "YbObjectDropped")"
  echo "conn mgr crashes on $label: $(find "$base" -name 'yb-tserver.INFO' -exec cat {} + 2>/dev/null | grep -c "terminated with signal")"
  python3 bin/yugabyted stop --base_dir "$base" >/dev/null 2>&1 || true
}

echo "===== stock: router.c from $FIX_SHA~1"
git checkout -q "$FIX_SHA~1" -- src/odyssey/sources/router.c
git diff --stat "$FIX_SHA" -- src/odyssey/sources/router.c
build daemons initdb odyssey
run_repro stock

echo "===== fixed: router.c from $FIX_SHA"
git checkout -q "$FIX_SHA" -- src/odyssey/sources/router.c
git diff --stat "$FIX_SHA" -- src/odyssey/sources/router.c
build odyssey
run_repro fixed
