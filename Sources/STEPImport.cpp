#include "STEPImport.h"

#include <BRepBndLib.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRepTools.hxx>
#include <BRep_Builder.hxx>
#include <BRep_Tool.hxx>
#include <Bnd_Box.hxx>
#include <IGESCAFControl_Reader.hxx>
#include <Poly.hxx>
#include <Poly_PolygonOnTriangulation.hxx>
#include <Resource_Unicode.hxx>
#include <RWGltf_CafReader.hxx>
#include <RWMesh_FaceIterator.hxx>
#include <RWObj_CafReader.hxx>
#include <RWStl.hxx>
#include <STEPCAFControl_Reader.hxx>
#include <TDataStd_Name.hxx>
#include <TDocStd_Document.hxx>
#include <TopExp_Explorer.hxx>
#include <TopTools_MapOfShape.hxx>
#include <TopoDS.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_DimTolTool.hxx>
#include <XCAFDoc_Dimension.hxx>
#include <XCAFDimTolObjects_DimensionObject.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <XCAFDoc_VisMaterial.hxx>
#include <XCAFPrs_DocumentExplorer.hxx>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <limits>
#include <memory>
#include <stdexcept>
#include <vector>

struct STEPModel {
    std::vector<STEPVertex> vertices;
    std::vector<uint32_t> indices;
    std::vector<STEPPoint> edges;
    std::vector<STEPDimension> dimensions;
    STEPGeometry geometry{};
};

enum class ModelKind { step, polygonal, cad };

static ModelKind readDocument(const char *path, const Handle(TDocStd_Document)& document) {
    const std::string filename(path);
    const auto suffix = filename.find_last_of('.');
    std::string type = suffix == std::string::npos ? "" : filename.substr(suffix + 1);
    std::transform(type.begin(), type.end(), type.begin(), [](unsigned char c) { return std::tolower(c); });
    bool read = false;
    if (type == "step" || type == "stp") {
        STEPCAFControl_Reader reader;
        reader.SetGDTMode(true);
        read = reader.ReadFile(path) == IFSelect_RetDone && reader.Transfer(document);
    } else if (type == "iges" || type == "igs") {
        IGESCAFControl_Reader reader;
        read = reader.ReadFile(path) == IFSelect_RetDone && reader.Transfer(document);
    } else if (type == "gltf" || type == "glb" || type == "obj") {
        RWGltf_CafReader gltf;
        RWObj_CafReader obj;
        RWMesh_CafReader& reader = type == "obj" ? static_cast<RWMesh_CafReader&>(obj) : gltf;
        reader.SetDocument(document);
        reader.SetSystemCoordinateSystem(RWMesh_CoordinateSystem_Zup);
        // OBJ is unitless: keep its coordinate scale and only change the up axis.
        if (type == "obj") reader.SetFileLengthUnit(0.001);
        read = reader.Perform(path, Message_ProgressRange());
    } else if (type == "stl" || type == "brep") {
        BRep_Builder builder;
        TopoDS_Shape shape;
        if (type == "stl") {
            const auto mesh = RWStl::ReadFile(path, Message_ProgressRange());
            if (!mesh.IsNull()) {
                TopoDS_Face face;
                builder.MakeFace(face, mesh);
                shape = face;
            }
        } else {
            BRepTools::Read(shape, path, builder);
        }
        read = !shape.IsNull();
        if (read) XCAFDoc_DocumentTool::ShapeTool(document->Main())->AddShape(shape, false);
    } else {
        throw std::runtime_error("不支持此文件格式。");
    }
    if (!read) throw std::runtime_error("无法读取模型，文件可能已损坏或包含当前不支持的几何。");
    if (type == "step" || type == "stp") return ModelKind::step;
    if (type == "gltf" || type == "glb" || type == "obj" || type == "stl") return ModelKind::polygonal;
    return ModelKind::cad;
}

static bool isReferenceName(const TCollection_ExtendedString& label) {
    std::string name = TCollection_AsciiString(label).ToCString();
    std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return std::tolower(c); });
    for (const char* keyword : {"运动范围图", "动作范围图", "工作空间包络", "working envelope", "work envelope", "reach envelope"}) {
        if (name.find(keyword) != std::string::npos) return true;
    }
    return false;
}

static bool isReferencePart(const TDF_Label& label) {
    Handle(TDataStd_Name) attribute;
    if (!label.FindAttribute(TDataStd_Name::GetID(), attribute)) return false;
    const auto& name = attribute->Get();
    if (isReferenceName(name)) return true;

    // Older STEP exporters may store raw GBK bytes that are widened to Latin-1 by the STEP reader.
    std::string bytes;
    bytes.reserve(name.Length());
    for (int i = 1; i <= name.Length(); ++i) {
        const auto character = name.Value(i);
        if (character > 0xff) return false;
        bytes.push_back(static_cast<char>(character));
    }
    TCollection_ExtendedString decoded;
    Resource_Unicode::ConvertGBToUnicode(bytes.c_str(), decoded);
    return isReferenceName(decoded);
}

struct AssemblyPart {
    XCAFPrs_DocumentNode node;
    TopoDS_Shape shape;
    bool reference;
};

static STEPDimensionKind dimensionKind(XCAFDimTolObjects_DimensionType type) {
    switch (type) {
        case XCAFDimTolObjects_DimensionType_Location_Angular:
        case XCAFDimTolObjects_DimensionType_Size_Angular:
            return STEPDimensionAngle;
        case XCAFDimTolObjects_DimensionType_Size_Diameter:
        case XCAFDimTolObjects_DimensionType_Size_SphericalDiameter:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalMinorDiameter:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalMajorDiameter:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalHighMajorDiameter:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalLowMajorDiameter:
            return STEPDimensionDiameter;
        case XCAFDimTolObjects_DimensionType_Size_Radius:
        case XCAFDimTolObjects_DimensionType_Size_SphericalRadius:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalMinorRadius:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalMajorRadius:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalHighMajorRadius:
        case XCAFDimTolObjects_DimensionType_Size_ToroidalLowMajorRadius:
            return STEPDimensionRadius;
        case XCAFDimTolObjects_DimensionType_Size_Thickness:
            return STEPDimensionThickness;
        default:
            return STEPDimensionLength;
    }
}

static std::unique_ptr<STEPModel> readModel(const char *path, bool showReferences) {
    Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
    XCAFDoc_DocumentTool::SetLengthUnit(document, 0.001);
    const auto kind = readDocument(path, document);

    std::vector<AssemblyPart> parts;
    bool hasReference = false;
    bool hasBody = false;
    for (XCAFPrs_DocumentExplorer explorer(document, XCAFPrs_DocumentExplorerFlags_OnlyLeafNodes);
         explorer.More(); explorer.Next()) {
        const auto &node = explorer.Current();
        const auto shape = XCAFDoc_ShapeTool::GetShape(node.RefLabel);
        if (shape.IsNull() || !node.Style.IsVisible() || !TopExp_Explorer(shape, TopAbs_FACE).More()) continue;
        const bool reference = kind == ModelKind::step
            && (isReferencePart(node.RefLabel) || isReferencePart(node.Label));
        parts.push_back({node, shape, reference});
        hasReference |= reference;
        hasBody |= !reference;
    }
    const bool hasReferenceGeometry = hasReference && hasBody;
    if (hasReferenceGeometry && !showReferences) {
        parts.erase(std::remove_if(parts.begin(), parts.end(),
                                   [](const AssemblyPart& part) { return part.reference; }), parts.end());
    }

    Bnd_Box bounds;
    for (const auto& part : parts) {
        BRepBndLib::AddOptimal(part.shape.Located(part.node.Location), bounds, kind == ModelKind::polygonal, false);
    }
    if (bounds.IsVoid() || bounds.IsOpen()) {
        throw std::runtime_error("无法确定模型范围。");
    }
    const auto low = bounds.CornerMin();
    const auto high = bounds.CornerMax();
    const auto diagonal = high.XYZ() - low.XYZ();
    const auto center = low.XYZ() + diagonal * 0.5;
    const double radius = diagonal.Modulus() * 0.5;
    if (!std::isfinite(radius) || radius <= 0) {
        throw std::runtime_error("模型尺寸无效。");
    }

    auto model = std::make_unique<STEPModel>();
    model->geometry.hasReferenceGeometry = hasReferenceGeometry;
    model->geometry.width = diagonal.X();
    model->geometry.depth = diagonal.Y();
    model->geometry.height = diagonal.Z();
    model->geometry.halfExtents = {
        float(diagonal.X() / (2 * radius)),
        float(diagonal.Y() / (2 * radius)),
        float(diagonal.Z() / (2 * radius))
    };
    const auto normalize = [&](const gp_Pnt &point) -> STEPPoint {
        const auto p = (point.XYZ() - center) / radius;
        return {float(p.X()), float(p.Y()), float(p.Z())};
    };

    if (kind == ModelKind::step) {
        TDF_LabelSequence labels;
        XCAFDoc_DocumentTool::DimTolTool(document->Main())->GetDimensionLabels(labels);
        for (const auto& label : labels) {
            Handle(XCAFDoc_Dimension) dimension;
            if (!label.FindAttribute(XCAFDoc_Dimension::GetID(), dimension)) continue;
            const auto object = dimension->GetObject();
            if (object.IsNull() || object->GetValues().IsNull()) continue;
            const auto type = object->GetType();
            if (type == XCAFDimTolObjects_DimensionType_CommonLabel ||
                type == XCAFDimTolObjects_DimensionType_DimensionPresentation) continue;
            STEPDimension item{};
            item.kind = dimensionKind(type);
            item.value = object->GetValue();
            item.hasRange = object->IsDimWithRange();
            item.hasTolerance = object->IsDimWithPlusMinusTolerance();
            if (item.hasRange) {
                item.lower = object->GetLowerBound();
                item.upper = object->GetUpperBound();
            } else if (item.hasTolerance) {
                item.lower = object->GetLowerTolValue();
                item.upper = object->GetUpperTolValue();
            }
            item.hasAnchor = object->HasTextPoint();
            if (item.hasAnchor) item.anchor = normalize(object->GetPointTextAttach());
            if (std::isfinite(item.value) && std::isfinite(item.lower) && std::isfinite(item.upper)) {
                model->dimensions.push_back(item);
            }
        }
    }

    TopTools_MapOfShape meshedParts;
    TopTools_MapOfShape renderedEdges;
    for (const auto& part : parts) {
        const auto& node = part.node;
        const auto& shape = part.shape;
        if (kind != ModelKind::polygonal && meshedParts.Add(shape)) {
            BRepMesh_IncrementalMesh mesh(shape, radius * 0.0007, false, 0.25, true);
        }
        for (RWMesh_FaceIterator face(node.RefLabel, node.Location, true, node.Style);
             face.More(); face.Next()) {
            if (!face.FaceStyle().IsVisible() || face.NbTriangles() == 0) continue;
            if (model->vertices.size() + face.NbNodes() > std::numeric_limits<uint32_t>::max()) {
                throw std::runtime_error("模型顶点过多，无法显示。");
            }
            STEPPoint color{0.29f, 0.45f, 0.62f};
            const auto& material = face.FaceStyle().Material();
            if (face.HasFaceColor() || !material.IsNull()) {
                const auto rgb = (face.HasFaceColor() ? face.FaceColor() : material->BaseColor()).GetRGB();
                color = {float(rgb.Red()), float(rgb.Green()), float(rgb.Blue())};
            }
            if (!face.HasNormals()) Poly::ComputeNormals(face.Triangulation());
            const auto first = static_cast<uint32_t>(model->vertices.size());
            for (int i = 1; i <= face.NbNodes(); ++i) {
                const auto n = face.NormalTransformed(i);
                model->vertices.push_back({
                    normalize(face.NodeTransformed(i)), {float(n.X()), float(n.Y()), float(n.Z())}, color
                });
            }
            for (int i = 1; i <= face.NbTriangles(); ++i) {
                const auto triangle = face.TriangleOriented(i);
                for (int corner = 1; corner <= 3; ++corner) {
                    model->indices.push_back(first + triangle.Value(corner) - 1);
                }
            }
            TopLoc_Location triangulationLocation;
            BRep_Tool::Triangulation(face.Face(), triangulationLocation);
            for (TopExp_Explorer edge(face.Face(), TopAbs_EDGE); edge.More(); edge.Next()) {
                const auto e = TopoDS::Edge(edge.Current());
                if (BRep_Tool::Degenerated(e) || BRep_Tool::IsClosed(e, face.Face())) continue;
                const auto &polygon = BRep_Tool::PolygonOnTriangulation(
                    e, face.Triangulation(), triangulationLocation);
                if (polygon.IsNull() || !renderedEdges.Add(e.Moved(node.Location))) continue;
                for (int i = 2; i <= polygon->NbNodes(); ++i) {
                    model->edges.push_back(model->vertices[first + polygon->Node(i - 1) - 1].position);
                    model->edges.push_back(model->vertices[first + polygon->Node(i) - 1].position);
                }
            }
        }
    }
    if (model->indices.empty()) {
        throw std::runtime_error("文件中没有可显示的曲面、实体或网格。");
    }
    model->geometry.dimensions = model->dimensions.data();
    model->geometry.dimensionCount = model->dimensions.size();
    model->geometry.vertices = model->vertices.data();
    model->geometry.vertexCount = model->vertices.size();
    model->geometry.indices = model->indices.data();
    model->geometry.indexCount = model->indices.size();
    model->geometry.edges = model->edges.data();
    model->geometry.edgeVertexCount = model->edges.size();
    return model;
}

STEPModel *step_read(const char *path, bool showReferences, char *error, size_t errorCapacity) {
    try {
        return readModel(path, showReferences).release();
    } catch (const Standard_Failure &) {
        std::snprintf(error, errorCapacity, "%s", "无法解析或生成模型曲面。");
    } catch (const std::bad_alloc &) {
        std::snprintf(error, errorCapacity, "%s", "内存不足，无法加载此模型。");
    } catch (const std::exception &exception) {
        std::snprintf(error, errorCapacity, "%s", exception.what());
    }
    return nullptr;
}

STEPGeometry step_geometry(const STEPModel *model) { return model->geometry; }
void step_free(STEPModel *model) { delete model; }
