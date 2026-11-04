#!/usr/bin/env bash
#
# mayhem/test.sh — RUN what mayhem/build.sh built with normal flags (Release, no sanitizers):
#   * upstream's gtest suites for the fuzzed libraries (/mayhem/_build/tests/*): Hive and Presto type
#     parsers, JSON extract / path tokenizer, date-time formatter, timestamp conversion;
#   * the known-answer oracle (velox_oracle), counted by its PASS/FAIL lines and DONE marker.
# A suite that is missing, lists no tests, exits non-zero or reports fewer passes than it lists fails.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
cd "$SRC"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}


TESTS_DIR="$SRC/_build/tests"
SUITES="HiveTypeParserTests TypeParserTest JsonExtractorTest JsonPathTokenizerTest SIMDJsonExtractorTest
 TimestampConversionTest DateTimeFormatterTest"
passed=0; failed=0
for s in $SUITES; do
  bin="$TESTS_DIR/$s"
  if [ ! -x "$bin" ]; then
    echo "FAIL $s: missing $bin (mayhem/build.sh should have built it)" >&2
    failed=$(( failed + 1 )); continue
  fi
  listed="$(timeout 120 "$bin" --gtest_list_tests 2>/dev/null | grep -c '^  ')"
  out="$(timeout 600 "$bin" --gtest_color=no 2>&1)"; rc=$?
  ok="$(printf '%s\n' "$out" | grep -c '^\[       OK \] ')"
  bad="$(printf '%s\n' "$out" | grep -cE '^\[  FAILED  \] .* \([0-9]+ ms\)$')"
  printf '%s\n' "$out" | grep -E '^\[  (PASSED|FAILED)  \]|^\[==========\]' | sed "s/^/$s: /"
  if [ "$listed" -lt 1 ] || [ "$rc" -ne 0 ] || [ "$ok" -ne "$listed" ]; then
    missing=$(( listed - ok - bad )); [ "$missing" -lt 0 ] && missing=0
    n=$(( bad + missing )); [ "$n" -lt 1 ] && n=1
    echo "FAIL $s: rc=$rc listed=$listed ok=$ok failed=$bad" >&2
    passed=$(( passed + ok )); failed=$(( failed + n ))
  else
    passed=$(( passed + ok ))
  fi
done

ORACLE="$SRC/_build/bin/velox_oracle"
EXPECTED=18
if [ ! -x "$ORACLE" ]; then
  echo "FAIL velox_oracle: missing $ORACLE (mayhem/build.sh should have built it)" >&2
  failed=$(( failed + EXPECTED ))
else
  out="$(timeout 300 "$ORACLE" 2>/dev/null)"; rc=$?
  printf '%s\n' "$out"
  kp="$(printf '%s\n' "$out" | grep -c '^PASS ')"
  kf="$(printf '%s\n' "$out" | grep -c '^FAIL ')"
  done_n="$(printf '%s\n' "$out" | sed -n 's/^DONE \([0-9][0-9]*\)$/\1/p' | tail -1)"
  # Missing checks (early exit, crash, wrong count) count as failures.
  if [ "$rc" -ne 0 ] || [ "${done_n:-}" != "$EXPECTED" ] || [ "$kp" -ne "$EXPECTED" ]; then
    missing=$(( EXPECTED - kp - kf )); [ "$missing" -lt 0 ] && missing=0
    n=$(( kf + missing )); [ "$n" -lt 1 ] && n=1
    passed=$(( passed + kp )); failed=$(( failed + n ))
  else
    passed=$(( passed + kp ))
  fi
fi
emit_ctrf "gtest+velox-kat" "$passed" "$failed" 0
