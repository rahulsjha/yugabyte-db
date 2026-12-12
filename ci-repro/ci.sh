#!/bin/bash
# Runs inside yugabyteci/yb_build_infra_almalinux9_x86_64 as a non-root user.
# Builds the branch's parent (stock master) and runs the #38543 repro, then
# applies only the router.c fix, rebuilds odyssey, and runs it again. Each time
# it also runs the new Java regression test.
set -uo pipefail
cd /src
FIX_SHA=$(git log -1 --format=%H --grep="^\[#38543\]")   # the fix commit; later commits only add ci-repro/
[ -n "$FIX_SHA" ] || { echo "fix commit not found"; exit 1; }
OUT=/out
mkdir -p "$OUT"
export PATH="$HOME/.local/bin:$PATH"
python3 -m pip install --user -q uv

# Same subset yb_build.sh builds for the Connection Manager Java tests.
TARGETS=(yb-master yb-tserver yb-admin yb-ts-cli gen_auto_flags_json postgres
  update_ysql_conn_mgr_template update_ysql_migrations odyssey)
build() {
  local args=()
  for t in "$@"; do args+=(--target "$t"); done
  ./yb_build.sh release "${args[@]}" --sj --skip-pg-parquet --skip-extra-pg-extensions --no-ybc > "$OUT/build-$1-$$.log" 2>&1
  local rc=$?
  tail -40 "$OUT/build-$1-$$.log"
  echo "build exit code: $rc"
  return $rc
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

JTEST='org.yb.ysqlconnmgr.TestDroppedObjectRoutes#testDroppedRoleClosesItsSessionsAfterClientReset'
run_java() {
  local label=$1
  echo "===== java test on $label"
  ./yb_build.sh release --skip-cxx-build --java-test "$JTEST" --sj --no-ybc > "$OUT/java-$label.log" 2>&1
  local rc=$?
  grep -E "Tests run:|FAILURE|BUILD SUCCESS|BUILD FAILURE|Expected the session|AssertionError" "$OUT/java-$label.log" | tail -20
  echo "java test exit code on $label: $rc"
  mkdir -p "$OUT/java-$label"
  find java -path '*surefire-reports*' -name '*TestDroppedObjectRoutes*' -exec cp {} "$OUT/java-$label/" \; 2>/dev/null
}

echo "===== stock: router.c from $FIX_SHA~1"
git checkout -q "$FIX_SHA~1" -- src/odyssey/sources/router.c
git diff --stat "$FIX_SHA" -- src/odyssey/sources/router.c
build "${TARGETS[@]}" initial_sys_catalog_snapshot || exit 1
run_repro stock
run_java stock

echo "===== fixed: router.c from $FIX_SHA"
git checkout -q "$FIX_SHA" -- src/odyssey/sources/router.c
git diff --stat "$FIX_SHA" -- src/odyssey/sources/router.c
build odyssey || exit 1
run_repro fixed
run_java fixed
