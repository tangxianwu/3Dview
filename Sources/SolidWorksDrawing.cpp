#include "openswx/container.h"
#include "openswx/document.h"
#include "openswx/drawing_geometry.h"
#include "openswx/svg_writer.h"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <span>
#include <sstream>
#include <string_view>
#include <pugixml.hpp>

namespace fs = std::filesystem;
using namespace std::string_view_literals;

// Usage: swdrawing INPUT OUTPUT_DIRECTORY. Files are numbered in sheet order.
int main(int argc, char** argv) {
    if (argc != 3) return 1;
    const auto document = openswx::SwxDocument::Open(argv[1]);
    if (!document.ok()) {
        std::cerr << document.error() << '\n';
        return 1;
    }
    const auto container = openswx::InspectContainer(argv[1]);
    if (!container.ok()) {
        std::cerr << container.error() << '\n';
        return 1;
    }
    const auto stream = [&](std::string_view name, bool prefix = false) -> std::span<const uint8_t> {
        const auto& streams = container.value().streams;
        const auto entry = std::find_if(streams.begin(), streams.end(), [&](const auto& item) {
            return prefix ? item.name.starts_with(name) : item.name == name;
        });
        return entry != streams.end() ? std::span(entry->decoded_data) : std::span<const uint8_t>{};
    };
    const auto keywords = stream("swXmlContents/KeyWords");
    pugi::xml_document keywordXML;
    std::vector<std::string> sheetNames;
    std::string normalizedKeywords;
    const auto xmlStart = std::find(keywords.begin(), keywords.end(), uint8_t{'<'});
    if (xmlStart != keywords.end() && keywordXML.load_buffer(&*xmlStart, keywords.end() - xmlStart)) {
        for (auto sheet : keywordXML.document_element().children("Sheet")) {
            auto type = sheet.attribute("Type");
            if (std::string_view(type.value()) == "图纸") type.set_value("Sheet");
            const std::string_view kind = type.value();
            if (kind == "Sheet" || kind == "Blatt" || kind == "List") {
                sheetNames.emplace_back(sheet.attribute("Name").value());
            }
        }
        std::ostringstream output;
        keywordXML.save(output, "", pugi::format_raw, pugi::encoding_utf8);
        normalizedKeywords = output.str();
    }
    const auto definition = stream("Contents/Definition");
    auto views = stream("Contents/VBLists");
    // Some saved drawings include a 20-byte zero extension before the class array.
    constexpr std::string_view bucketClass = "\xff\xff\x01\x00\x0e\x00uiViewBucket_c"sv;
    if (views.size() >= 24 + bucketClass.size()
        && std::all_of(views.begin() + 4, views.begin() + 24, [](uint8_t byte) { return byte == 0; })
        && std::equal(bucketClass.begin(), bucketClass.end(), views.begin() + 24,
                      [](char a, uint8_t b) { return static_cast<uint8_t>(a) == b; })) {
        views = views.subspan(20);
    }
    const auto write = [&](size_t number, const char* suffix, const char* data, size_t size) {
        std::ofstream output(fs::path(argv[2]) / (std::to_string(number) + suffix), std::ios::binary);
        return bool(output.write(data, static_cast<std::streamsize>(size)));
    };
    bool written = false;
    const auto& previews = document.value().sheets();
    for (size_t index = 0; index < std::max(sheetNames.size(), previews.size()); ++index) {
        if (index < sheetNames.size() && !definition.empty() && !views.empty()) {
            const auto cached = openswx::DrawingGeometryReader::ReadCachedSheet(
                {reinterpret_cast<const uint8_t*>(normalizedKeywords.data()), normalizedKeywords.size()},
                definition, views, stream("swXmlContents/Tables"), sheetNames[index],
                stream("Contents/DisplayLists"), stream("Contents/SketchBitmap", true), stream("Contents/Printing"));
            if (cached.ok()) {
                const auto svg = openswx::SvgWriter::WriteSheet(cached.value());
                if (svg.ok() && !svg.value().empty()) {
                    if (!write(index + 1, ".svg", svg.value().data(), svg.value().size())) return 1;
                    written = true;
                    continue;
                }
            }
        }
        if (index < previews.size() && !previews[index].preview_png.empty()) {
            const auto& bytes = previews[index].preview_png;
            if (!write(index + 1, ".png", reinterpret_cast<const char*>(bytes.data()), bytes.size())) return 1;
            written = true;
        }
    }
    if (!written && !document.value().preview_png().empty()) {
        const auto& bytes = document.value().preview_png();
        written = write(1, ".png", reinterpret_cast<const char*>(bytes.data()), bytes.size());
    }
    return written ? 0 : 1;
}
