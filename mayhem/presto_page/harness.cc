#include <cstddef>
#include <cstdint>
#include <exception>
#include <memory>
#include <vector>
#include "velox/common/memory/ByteStream.h"
#include "velox/common/memory/Memory.h"
#include "velox/serializers/CompactRowSerializer.h"
#include "velox/serializers/PrestoSerializer.h"
#include "velox/serializers/UnsafeRowSerializer.h"
#include "velox/type/Type.h"

// Deserializes an untrusted exchange page: the bytes another worker sends over the network. Velox reads
// them through VectorSerde::deserialize(ByteInputStream*, pool, RowType, RowVector*, options), the same
// call the exchange client makes.
//   byte 0, bits 0-1: which serde (0/3 = Presto page, 1 = CompactRow, 2 = UnsafeRow)
//   byte 0, bit 2/3 : PrestoOptions useLosslessTimestamp / nullsFirst
//   rest            : the serialized page
// The row type is fixed (the receiving side always knows the schema from the plan). Each input gets a
// fresh leaf pool under a capped root pool, so a huge declared size raises a Velox error instead of
// exhausting host memory, and nothing allocated by one input survives to the next.
using namespace facebook::velox;

namespace {
memory::MemoryPool* rootPool() {
  static std::shared_ptr<memory::MemoryPool> root = [] {
    memory::MemoryManager::initialize(memory::MemoryManager::Options{});
    return memory::memoryManager()->addRootPool("presto_page_fuzz", 512LL << 20);
  }();
  return root.get();
}

RowTypePtr pageType() {
  static RowTypePtr type = ROW(
      {"b", "i", "s", "v", "d", "t", "dec", "ldec", "arr", "m", "r"},
      {BOOLEAN(), INTEGER(), SMALLINT(), VARCHAR(), DOUBLE(), TIMESTAMP(), DECIMAL(10, 2), DECIMAL(30, 5),
       ARRAY(BIGINT()), MAP(VARCHAR(), INTEGER()), ROW({"x", "y"}, {TINYINT(), VARBINARY()})});
  return type;
}
} // namespace

extern "C" int LLVMFuzzerInitialize(int*, char***) {
  (void)rootPool();
  (void)pageType();
  return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
  if (size < 2) {
    return -1;
  }
  const uint8_t mode = data[0];
  // BufferInputStream reads from a mutable ByteRange, so give it a private copy of the page.
  std::vector<uint8_t> page(data + 1, data + size);
  auto pool = rootPool()->addLeafChild("page");
  try {
    std::vector<ByteRange> ranges{{page.data(), static_cast<int64_t>(page.size()), 0}};
    BufferInputStream in(std::move(ranges));
    RowVectorPtr result;
    switch (mode & 3) {
      case 1: {
        serializer::CompactRowVectorSerde serde;
        serde.deserialize(&in, pool.get(), pageType(), &result, nullptr);
        break;
      }
      case 2: {
        serializer::spark::UnsafeRowVectorSerde serde;
        serde.deserialize(&in, pool.get(), pageType(), &result, nullptr);
        break;
      }
      default: {
        serializer::presto::PrestoVectorSerde serde;
        serializer::presto::PrestoVectorSerde::PrestoOptions opts;
        opts.useLosslessTimestamp = (mode & 4) != 0;
        opts.nullsFirst = (mode & 8) != 0;
        serde.deserialize(&in, pool.get(), pageType(), &result, &opts);
        break;
      }
    }
    if (result) {
      (void)result->toString(0, result->size());
    }
  } catch (const std::exception&) {
    return -1;
  }
  return 0;
}
