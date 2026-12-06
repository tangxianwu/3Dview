#include "STEPImport.h"

#include <BRepBndLib.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRep_Tool.hxx>
#include <Bnd_Box.hxx>
#include <Poly_PolygonOnTriangulation.hxx>
#include <RWMesh_FaceIterator.hxx>
#include <STEPCAFControl_Reader.hxx>
#include <TDocStd_Document.hxx>
#include <TopExp_Explorer.hxx>
#include <TopTools_MapOfShape.hxx>
#include <TopoDS.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <XCAFPrs_DocumentExplorer.hxx>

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
    STEPGeometry geometry{};
};

static std::unique_ptr<STEPModel> readModel(const char *path) {
    STEPCAFControl_Reader reader;
    if (reader.ReadFile(path) != IFSelect_RetDone) {
        throw std::runtime_error("无法读取 STEP 文件。文件可能已损坏或格式不受支持。");
    }

    Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
    XCAFDoc_DocumentTool::SetLengthUnit(document, 0.001);
    if (!reader.Transfer(document)) {
        throw std::runtime_error("STEP 文件中没有可转换的几何体。");
    }

    auto shapeTool = XCAFDoc_DocumentTool::ShapeTool(document->Main());
    TDF_LabelSequence roots;
    shapeTool->GetFreeShapes(roots);
    Bnd_Box bounds;
    for (int i = 1; i <= roots.Length(); ++i) {
        const auto shape = XCAFDoc_ShapeTool::GetShape(roots.Value(i));
        if (!shape.IsNull()) BRepBndLib::AddOptimal(shape, bounds, false, false);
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

    TopTools_MapOfShape meshedParts;
    TopTools_MapOfShape renderedEdges;
    for (XCAFPrs_DocumentExplorer part(document, XCAFPrs_DocumentExplorerFlags_OnlyLeafNodes);
         part.More(); part.Next()) {
        const auto &node = part.Current();
        const auto shape = XCAFDoc_ShapeTool::GetShape(node.RefLabel);
        if (shape.IsNull() || !node.Style.IsVisible()) continue;
        if (meshedParts.Add(shape)) {
            BRepMesh_IncrementalMesh mesh(shape, radius * 0.0007, false, 0.25, true);
        }
        for (RWMesh_FaceIterator face(node.RefLabel, node.Location, true, node.Style);
             face.More(); face.Next()) {
            if (!face.FaceStyle().IsVisible() || face.NbTriangles() == 0) continue;
            if (model->vertices.size() + face.NbNodes() > std::numeric_limits<uint32_t>::max()) {
                throw std::runtime_error("模型顶点过多，无法显示。");
            }
            STEPPoint color{0.29f, 0.45f, 0.62f};
            if (face.HasFaceColor()) {
                const auto &rgb = face.FaceColor().GetRGB();
                color = {float(rgb.Red()), float(rgb.Green()), float(rgb.Blue())};
            }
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
        throw std::runtime_error("文件中没有可显示的曲面或实体。");
    }
    model->geometry.vertices = model->vertices.data();
    model->geometry.vertexCount = model->vertices.size();
    model->geometry.indices = model->indices.data();
    model->geometry.indexCount = model->indices.size();
    model->geometry.edges = model->edges.data();
    model->geometry.edgeVertexCount = model->edges.size();
    return model;
}

STEPModel *step_read(const char *path, char *error, size_t errorCapacity) {
    try {
        return readModel(path).release();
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
