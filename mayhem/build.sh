#!/usr/bin/env bash
# Builds, from the in-image dependency cache (/opt/toolchains/velox-deps, no network):
#   * sanitized Velox type/parse libs + the four fuzz harnesses (+ -standalone reproducers)
#   * a normal-flag (Release) tree with upstream's gtest suites for the fuzzed libraries
#     (/mayhem/_build/tests/*) and a known-answer oracle (/mayhem/_build/bin/velox_oracle); mayhem/test.sh runs them
# The fuzz tree is a Debug build (no -DNDEBUG), so VELOX_DCHECK*, folly/glog DCHECK and assert() stay live.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; export CC CXX ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
export HOME="${HOME:-/tmp}"
[ -w "$HOME" ] || export HOME=/tmp
D=/opt/toolchains/velox-deps
cd "$SRC"

TARGETS="velox_type velox_type_fbhive velox_presto_type_parser velox_functions_lib_date_time_formatter velox_presto_serializer"
# The presto type-parser gtest suite also needs the presto custom types (enum types).
ORACLE_TARGETS="$TARGETS velox_presto_types"
GTESTS="velox/type/fbhive/tests/HiveTypeParserTests.cpp velox/functions/prestosql/types/parser/tests/TypeParserTest.cpp
 velox/functions/prestosql/json/tests/JsonExtractorTest.cpp velox/functions/prestosql/json/tests/JsonPathTokenizerTest.cpp
 velox/functions/prestosql/json/tests/SIMDJsonExtractorTest.cpp velox/type/tests/TimestampConversionTest.cpp
 velox/functions/lib/tests/DateTimeFormatterTest.cpp"
HARNESSES="hive_type datetime_format json_extract timestamp_parse presto_page subfield_path"
JSON_SRCS="velox/functions/prestosql/json/JsonExtractor.cpp velox/functions/prestosql/json/JsonPathTokenizer.cpp
 velox/functions/prestosql/json/JsonStringUtil.cpp velox/functions/prestosql/json/SIMDJsonExtractor.cpp
 velox/functions/prestosql/json/SIMDJsonUtil.cpp velox/functions/lib/Utf8Utils.cpp"
CXXSTD="-std=gnu++20 -fPIC -mavx2 -mfma -mavx -mf16c -mlzcnt -mbmi2 -DUSE_VELOX_COMMON_BASE -DHAS_UNCAUGHT_EXCEPTIONS -fsized-deallocation -pthread -Wno-everything"
INCS="-I$SRC -isystem $SRC/velox -isystem $SRC/velox/external -isystem $D/include"
DEPLIBS="-Wl,--start-group $D/lib/*.a -Wl,--end-group -lglog -lgflags -ldouble-conversion -levent -lre2 -lboost_context -lboost_filesystem -lboost_program_options -lboost_regex -lboost_system -lboost_atomic -lboost_thread -lboost_chrono -licuuc -licui18n -licudata -lssl -lcrypto -lz -lzstd -llz4 -lsnappy -lbz2 -llzma -lsodium -lunwind -lstemmer -ldl -lrt"

# build_libs <dir> <build type> <opt flags> <extra defines> <sanitizer+debug flags> <ninja targets>:
# configure + build the Velox libs and the JSON sources.
build_libs() {
  local dir="$1" bt="$2" opt="$3" defs="$4" fl="$5" targets="$6"
  local btu
  btu="$(echo "$bt" | tr '[:lower:]' '[:upper:]')"
  # A cache from another compiler path (ccache masquerade vs /usr/bin) makes cmake wipe it AND drop -D flags.
  rm -rf "$dir/CMakeCache.txt" "$dir/CMakeFiles"
  cmake -S "$SRC" -B "$dir" -G Ninja \
    -DCMAKE_BUILD_TYPE="$bt" -DCMAKE_CXX_SCAN_FOR_MODULES=OFF \
    -DCMAKE_C_FLAGS_"$btu"="$opt $defs" -DCMAKE_CXX_FLAGS_"$btu"="$opt $defs" \
    -DCMAKE_C_FLAGS="$fl" -DCMAKE_CXX_FLAGS="$fl" -DCMAKE_PREFIX_PATH="$D" \
    -DVELOX_DEPENDENCY_SOURCE=SYSTEM -DVELOX_BUILD_MINIMAL=ON -DVELOX_BUILD_TESTING=OFF \
    -DVELOX_ENABLE_BENCHMARKS=OFF -DVELOX_ENABLE_BENCHMARKS_BASIC=OFF -DVELOX_MONO_LIBRARY=OFF \
    -DVELOX_BUILD_SHARED=OFF -DVELOX_ENABLE_PARSE=OFF -DVELOX_ENABLE_GEO=OFF \
    -DVELOX_ENABLE_ICEBERG_FUNCTIONS=OFF -DVELOX_ENABLE_CCACHE=OFF -DVELOX_ENABLE_PARQUET=OFF \
    -DVELOX_ENABLE_REMOTE_FUNCTIONS=OFF -DVELOX_ENABLE_LOCAL_RUNNER_SERVICE=OFF
  # shellcheck disable=SC2086
  ninja -C "$dir" -j"$MAYHEM_JOBS" $targets
  mkdir -p "$dir/json"
  local objs=() s o
  for s in $JSON_SRCS; do
    o="$dir/json/$(basename "$s").o"
    # shellcheck disable=SC2086
    $CXX $opt $defs $fl $CXXSTD $INCS -DSIMDJSON_EXPERIMENTAL_ALLOW_INCOMPLETE_JSON -c "$s" -o "$o" &
    objs+=("$o")
    while [ "$(jobs -rp | wc -l)" -ge "$MAYHEM_JOBS" ]; do wait -n; done
  done
  wait
  rm -f "$dir/libmayhem_json.a"
  ar rcs "$dir/libmayhem_json.a" "${objs[@]}"
}

lib_args() { echo "$1/libmayhem_json.a -Wl,--start-group $(find "$1" -name 'lib*.a' ! -name libmayhem_json.a | sort | tr '\n' ' ') -Wl,--end-group"; }

mkdir -p "$SRC/_build/bin"

# 1) Normal-flag tree (separate; Release, no sanitizers): upstream's gtest suites + the known-answer oracle.
# VELOX_BUILD_MINIMAL forces upstream's test targets off (and the full test build needs DuckDB), so the
# suites for the fuzzed libraries are compiled directly against the built libs, like the JSON sources.
build_libs "$SRC/_build/oracle" Release "-O1" "-DNDEBUG" "$COVERAGE_FLAGS" "$ORACLE_TARGETS"
# shellcheck disable=SC2046,SC2086
$CXX -O1 -DNDEBUG $COVERAGE_FLAGS $CXXSTD $INCS "$SRC/mayhem/oracle.cc" $(lib_args "$SRC/_build/oracle") $DEPLIBS -o "$SRC/_build/bin/velox_oracle"
mkdir -p "$SRC/_build/tests"
for t in $GTESTS; do
  # shellcheck disable=SC2046,SC2086
  $CXX -O1 -DNDEBUG $COVERAGE_FLAGS $CXXSTD $INCS -DSIMDJSON_EXPERIMENTAL_ALLOW_INCOMPLETE_JSON "$t" \
    $(lib_args "$SRC/_build/oracle") -lgmock -lgtest_main -lgtest $DEPLIBS -o "$SRC/_build/tests/$(basename "$t" .cpp)" &
  while [ "$(jobs -rp | wc -l)" -ge "$MAYHEM_JOBS" ]; do wait -n; done
done
for j in $(jobs -p); do wait "$j"; done

# 2) Sanitized fuzz tree
# UBSan's `alignment` check is relaxed (only it; ASan and the rest of UBSan stay halting): Velox's
# simd::memcpy (velox/common/base/SimdUtil-inl.h CopyWord) copies with unaligned word loads by design,
# and BufferInputStream::readBytes uses it for every multi-byte read, so presto_page halted on the
# first int of every page. x86 permits unaligned loads; this is not a memory-safety defect.
FUZZ_FL="$SANITIZER_FLAGS -fno-sanitize=alignment $DEBUG_FLAGS -fsanitize=fuzzer-no-link"
# Debug, no -DNDEBUG: the fuzzed code keeps its debug checks.
build_libs "$SRC/_build/fuzz" Debug "-O1" "" "$FUZZ_FL" "$TARGETS"

$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$SRC/_build/lsan_off.o"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$SRC/_build/standalone_main.o"
for h in $HARNESSES; do
  # shellcheck disable=SC2046,SC2086
  {
    $CXX $FUZZ_FL -O1 $CXXSTD $INCS -c "$SRC/mayhem/$h/harness.cc" -o "$SRC/_build/$h.o"
    $CXX $SANITIZER_FLAGS -fno-sanitize=alignment $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$SRC/_build/$h.o" "$SRC/_build/lsan_off.o" \
      $(lib_args "$SRC/_build/fuzz") $DEPLIBS -o "$SRC/_build/bin/$h"
    $CXX $SANITIZER_FLAGS -fno-sanitize=alignment $DEBUG_FLAGS "$SRC/_build/$h.o" "$SRC/_build/lsan_off.o" "$SRC/_build/standalone_main.o" \
      $(lib_args "$SRC/_build/fuzz") $DEPLIBS -o "$SRC/_build/bin/$h-standalone"
  }
done
echo "build ok"
