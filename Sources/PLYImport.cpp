#include "ImportedGeometry.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <limits>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>

namespace {
enum class Format { ascii, little, big };
enum class Scalar { i8, u8, i16, u16, i32, u32, f32, f64 };

struct Property {
    Scalar value;
    Scalar count;
    bool list;
    std::string name;
};

struct Element {
    std::string name;
    size_t count;
    std::vector<Property> properties;
};

[[noreturn]] void invalid() {
    throw std::runtime_error("PLY 文件数据不完整或格式无效。");
}

Scalar scalarType(const std::string& name) {
    if (name == "char" || name == "int8") return Scalar::i8;
    if (name == "uchar" || name == "uint8") return Scalar::u8;
    if (name == "short" || name == "int16") return Scalar::i16;
    if (name == "ushort" || name == "uint16") return Scalar::u16;
    if (name == "int" || name == "int32") return Scalar::i32;
    if (name == "uint" || name == "uint32") return Scalar::u32;
    if (name == "float" || name == "float32") return Scalar::f32;
    if (name == "double" || name == "float64") return Scalar::f64;
    invalid();
}

bool integer(Scalar type) {
    return type != Scalar::f32 && type != Scalar::f64;
}

size_t asCount(double value, size_t maximum) {
    if (!(value >= 0 && value <= double(maximum)) || std::floor(value) != value) invalid();
    return static_cast<size_t>(value);
}

struct Reader {
    std::ifstream input;
    Format format;
    std::vector<Element> elements;
    size_t bodySize;

    explicit Reader(const char* path) : input(path, std::ios::binary | std::ios::ate) {
        if (!input) throw std::runtime_error("无法打开 PLY 文件。");
        const auto fileSize = input.tellg();
        input.seekg(0);
        std::string line, key, name, version;
        if (!std::getline(input, line) || (line != "ply" && line != "ply\r")) invalid();
        if (!std::getline(input, line)) invalid();
        std::istringstream formatLine(line);
        if (!(formatLine >> key >> name >> version) || key != "format" || version != "1.0") invalid();
        if (name == "ascii") format = Format::ascii;
        else if (name == "binary_little_endian") format = Format::little;
        else if (name == "binary_big_endian") format = Format::big;
        else invalid();

        while (std::getline(input, line)) {
            std::istringstream fields(line);
            if (!(fields >> key) || key == "comment" || key == "obj_info") continue;
            if (key == "end_header") {
                const auto offset = input.tellg();
                if (offset < 0) invalid();
                bodySize = static_cast<size_t>(fileSize - offset);
                for (const auto& element : elements) {
                    if (element.count > bodySize || (element.count && element.properties.empty())) invalid();
                }
                return;
            }
            if (key == "element") {
                double count;
                if (!(fields >> name >> count)) invalid();
                elements.push_back({name, asCount(count, std::numeric_limits<uint32_t>::max()), {}});
            } else if (key == "property" && !elements.empty()) {
                std::string type, countType;
                if (!(fields >> type)) invalid();
                const bool list = type == "list";
                if (list && !(fields >> countType >> type)) invalid();
                if (!(fields >> name)) invalid();
                const Scalar count = list ? scalarType(countType) : Scalar::u8;
                if (!integer(count)) invalid();
                elements.back().properties.push_back({scalarType(type), count, list, name});
            } else {
                invalid();
            }
        }
        invalid();
    }

    template <typename T>
    double binary() {
        std::array<unsigned char, sizeof(T)> bytes;
        if (!input.read(reinterpret_cast<char*>(bytes.data()), bytes.size())) invalid();
        // Apple Silicon stores these scalar types in little-endian order.
        if (format == Format::big) std::reverse(bytes.begin(), bytes.end());
        T value;
        std::memcpy(&value, bytes.data(), sizeof(T));
        return value;
    }

    double read(Scalar type) {
        if (format == Format::ascii) {
            double value;
            if (!(input >> value)) invalid();
            return value;
        }
        switch (type) {
            case Scalar::i8: return binary<int8_t>();
            case Scalar::u8: return binary<uint8_t>();
            case Scalar::i16: return binary<int16_t>();
            case Scalar::u16: return binary<uint16_t>();
            case Scalar::i32: return binary<int32_t>();
            case Scalar::u32: return binary<uint32_t>();
            case Scalar::f32: return binary<float>();
            case Scalar::f64: return binary<double>();
        }
        invalid();
    }
};

using Position = std::array<double, 3>;

float colorComponent(double value, Scalar type) {
    const double scale = !integer(type) ? 1 : (type == Scalar::u16 ? 65535 : 255);
    const double srgb = std::clamp(value / scale, 0.0, 1.0);
    if (!std::isfinite(srgb)) invalid();
    return float(srgb <= 0.04045 ? srgb / 12.92 : std::pow((srgb + 0.055) / 1.055, 2.4));
}

struct Vertex {
    Position position{};
    STEPPoint color{0.29f, 0.45f, 0.62f};
};

enum class Field { skip, x, y, z, red, green, blue, faceIndices };
Field fieldFor(const Property& property, const std::string& element) {
    const std::string& name = property.name;
    if (element == "vertex" && !property.list) {
        if (name == "x") return Field::x;
        if (name == "y") return Field::y;
        if (name == "z") return Field::z;
        if (name == "red") return Field::red;
        if (name == "green") return Field::green;
        if (name == "blue") return Field::blue;
    }
    if (element == "face" && property.list && integer(property.value)
        && (name == "vertex_indices" || name == "vertex_index")) return Field::faceIndices;
    return Field::skip;
}

Position point(STEPPoint p) { return {p.x, p.y, p.z}; }

void triangulate(const std::vector<uint32_t>& face, STEPModel& model) {
    if (face.size() == 3) {
        model.indices.insert(model.indices.end(), face.begin(), face.end());
        return;
    }
    Position normal{};
    for (size_t i = 0; i < face.size(); ++i) {
        const auto a = point(model.vertices[face[i]].position);
        const auto b = point(model.vertices[face[(i + 1) % face.size()]].position);
        for (int j = 0; j < 3; ++j) {
            normal[j] += a[(j + 1) % 3] * b[(j + 2) % 3] - a[(j + 2) % 3] * b[(j + 1) % 3];
        }
    }
    const int drop = int(std::max_element(normal.begin(), normal.end(), [](double a, double b) {
        return std::abs(a) < std::abs(b);
    }) - normal.begin());
    if (normal[drop] == 0) invalid();
    const int u = (drop + 1) % 3, v = (drop + 2) % 3;
    const double sign = std::copysign(1.0, normal[drop]);
    const auto turn = [&](uint32_t i, uint32_t j, uint32_t k) {
        const auto a = point(model.vertices[i].position);
        const auto b = point(model.vertices[j].position);
        const auto c = point(model.vertices[k].position);
        return sign * ((b[u] - a[u]) * (c[v] - a[v]) - (b[v] - a[v]) * (c[u] - a[u]));
    };

    // The fan is linear for convex polygons. Clip ears only for concave faces.
    bool convex = true;
    for (size_t i = 0; i < face.size(); ++i) {
        convex &= turn(face[i], face[(i + 1) % face.size()], face[(i + 2) % face.size()]) >= 0;
    }
    if (convex) {
        for (size_t i = 1; i + 1 < face.size(); ++i) {
            model.indices.insert(model.indices.end(), {face.front(), face[i], face[i + 1]});
        }
        return;
    }

    auto remaining = face;
    while (remaining.size() > 3) {
        bool clipped = false;
        for (size_t i = 0; i < remaining.size(); ++i) {
            const auto a = remaining[(i + remaining.size() - 1) % remaining.size()];
            const auto b = remaining[i];
            const auto c = remaining[(i + 1) % remaining.size()];
            if (turn(a, b, c) <= 0) continue;
            const bool occupied = std::any_of(remaining.begin(), remaining.end(), [&](uint32_t p) {
                return p != a && p != b && p != c &&
                    turn(a, b, p) >= 0 && turn(b, c, p) >= 0 && turn(c, a, p) >= 0;
            });
            if (occupied) continue;
            model.indices.insert(model.indices.end(), {a, b, c});
            remaining.erase(remaining.begin() + i);
            clipped = true;
            break;
        }
        if (!clipped) invalid();
    }
    model.indices.insert(model.indices.end(), remaining.begin(), remaining.end());
}

void computeNormals(STEPModel& model) {
    for (size_t i = 0; i < model.indices.size(); i += 3) {
        auto& a = model.vertices[model.indices[i]];
        auto& b = model.vertices[model.indices[i + 1]];
        auto& c = model.vertices[model.indices[i + 2]];
        const STEPPoint ab{b.position.x - a.position.x, b.position.y - a.position.y, b.position.z - a.position.z};
        const STEPPoint ac{c.position.x - a.position.x, c.position.y - a.position.y, c.position.z - a.position.z};
        const STEPPoint n{ab.y * ac.z - ab.z * ac.y, ab.z * ac.x - ab.x * ac.z, ab.x * ac.y - ab.y * ac.x};
        for (auto* vertex : {&a, &b, &c}) {
            vertex->normal.x += n.x;
            vertex->normal.y += n.y;
            vertex->normal.z += n.z;
        }
    }
    for (auto& vertex : model.vertices) {
        auto& n = vertex.normal;
        const float length = std::hypot(n.x, n.y, n.z);
        if (length > 0) n = {n.x / length, n.y / length, n.z / length};
    }
}

std::unique_ptr<STEPModel> readModel(const char* path) {
    Reader reader(path);
    std::vector<Vertex> vertices;
    // Faces that precede vertices in the file still refer to global vertex indices.
    std::vector<uint32_t> polygons;
    std::vector<size_t> faceEnds;
    for (const auto& element : reader.elements) {
        std::vector<Field> fields;
        for (const auto& property : element.properties) fields.push_back(fieldFor(property, element.name));
        if (element.name == "vertex") {
            for (auto coordinate : {Field::x, Field::y, Field::z}) {
                if (std::count(fields.begin(), fields.end(), coordinate) != 1) invalid();
            }
            if (element.count > std::numeric_limits<uint32_t>::max() - vertices.size()) invalid();
        }
        if (element.name == "face" && element.count &&
            std::count(fields.begin(), fields.end(), Field::faceIndices) != 1) invalid();

        for (size_t row = 0; row < element.count; ++row) {
            Vertex vertex;
            for (size_t i = 0; i < fields.size(); ++i) {
                const auto& property = element.properties[i];
                const auto field = fields[i];
                if (property.list) {
                    const size_t count = asCount(reader.read(property.count), reader.bodySize);
                    if (field == Field::faceIndices && count < 3) invalid();
                    for (size_t j = 0; j < count; ++j) {
                        const double value = reader.read(property.value);
                        if (field == Field::faceIndices) {
                            polygons.push_back(uint32_t(asCount(value, std::numeric_limits<uint32_t>::max())));
                        }
                    }
                    if (field == Field::faceIndices) faceEnds.push_back(polygons.size());
                    continue;
                }
                const double value = reader.read(property.value);
                switch (field) {
                    case Field::x: vertex.position[0] = value; break;
                    case Field::y: vertex.position[1] = value; break;
                    case Field::z: vertex.position[2] = value; break;
                    case Field::red: vertex.color.x = colorComponent(value, property.value); break;
                    case Field::green: vertex.color.y = colorComponent(value, property.value); break;
                    case Field::blue: vertex.color.z = colorComponent(value, property.value); break;
                    default: break;
                }
            }
            if (element.name == "vertex") vertices.push_back(vertex);
        }
    }
    if (vertices.empty()) throw std::runtime_error("PLY 文件中没有可显示的顶点。");
    if (std::any_of(polygons.begin(), polygons.end(), [&](uint32_t i) { return i >= vertices.size(); })) invalid();

    Position low = vertices.front().position, high = low;
    for (const auto& vertex : vertices) {
        for (int i = 0; i < 3; ++i) {
            if (!std::isfinite(vertex.position[i])) invalid();
            low[i] = std::min(low[i], vertex.position[i]);
            high[i] = std::max(high[i], vertex.position[i]);
        }
    }
    const Position extent{high[0] - low[0], high[1] - low[1], high[2] - low[2]};
    double radius = std::hypot(extent[0] / 2, extent[1] / 2, extent[2] / 2);
    if (!std::isfinite(radius)) invalid();
    if (radius == 0) radius = 1;
    auto model = std::make_unique<STEPModel>();
    model->vertices.reserve(vertices.size());
    for (const auto& vertex : vertices) {
        Position p;
        for (int i = 0; i < 3; ++i) p[i] = (vertex.position[i] - low[i]) / radius - (extent[i] / 2) / radius;
        model->vertices.push_back({{float(p[0]), float(p[1]), float(p[2])}, {}, vertex.color});
    }
    std::vector<uint32_t> face;
    size_t start = 0;
    for (size_t end : faceEnds) {
        face.assign(polygons.begin() + start, polygons.begin() + end);
        triangulate(face, *model);
        start = end;
    }
    if (!model->indices.empty()) computeNormals(*model);

    auto& geometry = model->geometry;
    geometry.vertices = model->vertices.data();
    geometry.vertexCount = model->vertices.size();
    geometry.indices = model->indices.data();
    geometry.indexCount = model->indices.size();
    geometry.width = extent[0];
    geometry.depth = extent[1];
    geometry.height = extent[2];
    geometry.halfExtents = {
        float((extent[0] / 2) / radius), float((extent[1] / 2) / radius), float((extent[2] / 2) / radius)
    };
    return model;
}
} // namespace

STEPModel* ply_read(const char* path, char* error, size_t errorCapacity) {
    try {
        return readModel(path).release();
    } catch (const std::bad_alloc&) {
        std::snprintf(error, errorCapacity, "%s", "内存不足，无法加载此 PLY 文件。");
    } catch (const std::exception& exception) {
        std::snprintf(error, errorCapacity, "%s", exception.what());
    }
    return nullptr;
}
