#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <string>
#include "velox/functions/prestosql/types/parser/TypeParser.h"

// No input is filtered out. The flex scanner has no rule for some bytes (e.g. '\n'; `nodefault`), and its
// fatal-error path (YY_FATAL_ERROR, "flex scanner jammed") calls exit() from inside parseType. An exit() is
// lifted to abort() so it is reported as a crash with the scanner frames below the handler
// (reproducer: mayhem/presto_type/known-findings/). The handler is registered on the first input, i.e.
// AFTER libFuzzer's own atexit hook, so it runs first (atexit handlers run in reverse order); it only
// fires while parseType is on the stack. The seeds keep libFuzzer's default "\n" input from being the first.
static bool g_in_parse = false;

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
  static const bool registered = [] {
    return std::atexit([] {
      if (g_in_parse) {
        std::abort();
      }
    }) == 0;
  }();
  (void)registered;
  if (size > 4096) {
    return -1;
  }
  const std::string text(reinterpret_cast<const char*>(data), size);
  try {
    g_in_parse = true;
    auto type = facebook::velox::functions::prestosql::parseType(text);
    g_in_parse = false;
    if (type) {
      (void)type->toString();
    }
  } catch (const std::exception&) {
    g_in_parse = false;
    return -1;
  }
  return 0;
}
