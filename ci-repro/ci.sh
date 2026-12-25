#!/bin/bash
# Runs inside yugabyteci/yb_build_infra_almalinux9_x86_64 as a non-root user.
# Builds with router.c from master (STOCK_SHA) and runs the #38543 repro and the
# Java tests, then puts in router.c from the review head (FIXED_SHA), rebuilds
# odyssey, and runs them again. The Java test sources are the review head's on
# both runs, so the stock run shows the new test catches the bug.
set -uo pipefail
cd /src
git fetch -q --deepen=50 origin 2>&1 | tail -2
STOCK_SHA=6d4668f3a7          # origin/master, merged into the PR branch in bc5bb7ed26
FIXED_SHA=bd263dbdfc          # the review head: router.c with the fix
for s in "$STOCK_SHA" "$FIXED_SHA"; do git cat-file -e "$s" || { echo "$s is not in the clone"; exit 1; }; done

# YB's Java tests run on JDK 8 (or 11); newer JDKs refuse the minicluster's reflection.
ls /usr/lib/jvm 2>/dev/null
for d in /usr/lib/jvm/java-1.8.0* /usr/lib/jvm/java-11*; do
  if [ -x "$d/bin/java" ]; then export JAVA_HOME=$d; export PATH="$d/bin:$PATH"; break; fi
done
echo "JAVA_HOME=${JAVA_HOME:-unset}"; java -version 2>&1 | head -1
# Only JDK 17 is in this image. ProcessUtil.pidOfProcess reads ProcessImpl.pid by
# reflection, so the test JVM needs java.lang opened. Pass it to surefire's argLine
# only (pom.xml: argLine=${testArgLine}) through a java @argfile, keeping the pom's
# default test args.
cat > /tmp/yb-test-jvm.args <<'ARGS'
-enableassertions -Xmx3000m -Djava.security.egd=file:/dev/./urandom
-Djava.net.preferIPv4Stack=true -Djava.awt.headless=true
--add-opens=java.base/java.lang=ALL-UNNAMED --add-opens=java.base/java.util=ALL-UNNAMED
--add-opens=java.base/java.io=ALL-UNNAMED
ARGS
# yb_build.sh resets user_mvn_opts_for_java_test when it sources common-test-env.sh,
# so hand the property to Maven through .mvn/maven.config, which every mvn run reads.
mkdir -p java/.mvn && echo "-DtestArgLine=@/tmp/yb-test-jvm.args" > java/.mvn/maven.config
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
JTEST_EXISTING='org.yb.ysqlconnmgr.TestDroppedObjectRoutes#testDroppedRoleClosesItsSessions'
run_java() {
  local label=$1 test=$2 name=${2##*#}
  echo "===== java $name on $label"
  ./yb_build.sh release --skip-cxx-build --java-test "$test" --no-ybc > "$OUT/java-$label-$name.log" 2>&1
  local rc=$?
  grep -E "Tests run:|Expected the session|AssertionError|Exception:|\[ERROR\]" "$OUT/java-$label-$name.log" | head -12
  echo "java $name exit code on $label: $rc"
  mkdir -p "$OUT/java-$label-$name"
  find java -path "*surefire-reports*$name*" -type f -exec cp {} "$OUT/java-$label-$name/" \; 2>/dev/null
}

echo "===== stock: router.c from $STOCK_SHA"
git checkout -q "$STOCK_SHA" -- src/odyssey/sources/router.c || exit 1
git diff --stat "$FIXED_SHA" -- src/odyssey/sources/router.c
build "${TARGETS[@]}" initial_sys_catalog_snapshot || exit 1
echo "stock router.c yb_apply_dropped_object calls: $(grep -c yb_apply_dropped_object src/odyssey/sources/router.c)"
STOCK_SUM=$(sha256sum build/latest/bin/odyssey | cut -c1-16); echo "stock odyssey sha256: $STOCK_SUM"
run_repro stock
run_java stock "$JTEST_EXISTING"
run_java stock "$JTEST"

echo "===== fixed: router.c from $FIXED_SHA"
git checkout -q "$FIXED_SHA" -- src/odyssey/sources/router.c || exit 1
git diff --stat "$FIXED_SHA" -- src/odyssey/sources/router.c
build odyssey || exit 1
echo "fixed router.c yb_apply_dropped_object calls: $(grep -c yb_apply_dropped_object src/odyssey/sources/router.c)"
FIXED_SUM=$(sha256sum build/latest/bin/odyssey | cut -c1-16); echo "fixed odyssey sha256: $FIXED_SUM"
[ "$STOCK_SUM" != "$FIXED_SUM" ] || { echo "stock and fixed odyssey are the same binary"; exit 1; }
run_repro fixed
run_java fixed "$JTEST"
run_java fixed2 "$JTEST"
run_java fixed3 "$JTEST"
run_java fixed org.yb.ysqlconnmgr.TestDroppedObjectRoutes
run_java fixed org.yb.ysqlconnmgr.TestClientHangupWhilePaused
