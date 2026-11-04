#include <cstddef>
#include <cstdint>
#include <exception>
#include <string>
#include "velox/type/Subfield.h"

// Parses a subfield path such as `a.b["key"][3].*`: the column / filter paths that arrive in a query plan
// from the coordinator (Presto's TupleDomain filters, Hive column projections). Subfield's constructor
// tokenizes the string with Tokenizer; toString() re-serializes the parsed path elements.
using facebook::velox::common::Subfield;

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
  if (size > 4096) {
    return -1;
  }
  try {
    const std::string path(reinterpret_cast<const char*>(data), size);
    Subfield subfield(path);
    (void)subfield.toString();
    (void)subfield.valid();
  } catch (const std::exception&) {
    return -1;
  }
  return 0;
}
