#include <BRepMesh_IncrementalMesh.hxx>
#include <BRepBndLib.hxx>
#include <Bnd_Box.hxx>
#include <STEPControl_Reader.hxx>
#include <StlAPI_Writer.hxx>
#include <algorithm>
#include <cmath>

int main(int argc, char** argv) {
    if (argc != 3) return 1;
    try {
        STEPControl_Reader reader;
        if (reader.ReadFile(argv[1]) != IFSelect_RetDone || !reader.TransferRoots()) return 1;
        const auto shape = reader.OneShape();
        if (shape.IsNull()) return 1;
        Bnd_Box bounds;
        BRepBndLib::Add(shape, bounds, false);
        if (bounds.IsVoid() || bounds.IsOpen()) return 1;
        const double tolerance = std::clamp(std::sqrt(bounds.SquareExtent()) / 2500.0, 0.005, 0.25);
        BRepMesh_IncrementalMesh mesh(shape, tolerance, false, 0.2);
        if (!mesh.IsDone()) return 1;
        StlAPI_Writer writer;
        writer.ASCIIMode() = false;
        return writer.Write(shape, argv[2]) ? 0 : 1;
    } catch (const Standard_Failure&) {
        return 1;
    }
}
