#include "Archive.h"
#include "WallpaperEngine/Data/Parsers/PackageParser.h"
#include "WallpaperEngine/Data/Assets/Package.h"
#include <fstream>

// Use upstream's package indexer with a bounded reader. The first integer
// following the sized PKGV string controls vector::reserve in PackageParser.
namespace WallpaperEngine::Data::Utils {
BinaryReader::BinaryReader(ReadStreamSharedPtr input) : m_input(std::move(input)) {}
std::istream& BinaryReader::base() const { return *m_input; }

uint32_t BinaryReader::nextUInt32() const {
    uint32_t value;
    base().read(reinterpret_cast<char*>(&value), sizeof value);
    return value; // Apple Silicon is little-endian
}

std::string BinaryReader::nextSizedString() const {
    auto length = nextUInt32();
    if (length > 4096 || base().tellg() > 64 * 1024 * 1024)
        throw std::runtime_error("Package index too large");
    std::string name(length, '\0');
    base().read(name.data(), length);
    if (name.find('\0') != std::string::npos)
        throw std::runtime_error("Invalid package name");
    return name;
}
}

int indexPackage(const char *path, void *context, EntryHandler handler) {
    using namespace WallpaperEngine::Data::Parsers;
    try {
        auto file = std::make_shared<std::ifstream>(path, std::ios::binary);
        file->exceptions(std::ios::failbit | std::ios::badbit);
        BinaryReader header(file);
        (void)header.nextSizedString();
        if (header.nextUInt32() > 100000) return 0;
        file->seekg(0);
        auto package = PackageParser::parse(file);
        file->seekg(0, std::ios::end);
        const uint64_t size = file->tellg();
        for (const auto& entry : package->files) {
            uint64_t start = uint64_t(package->baseOffset) + entry->offset;
            if (start + entry->length > size) return 0;
            handler(context, entry->filename.c_str(), start, entry->length);
        }
        return 1;
    } catch (...) {
        return 0;
    }
}
