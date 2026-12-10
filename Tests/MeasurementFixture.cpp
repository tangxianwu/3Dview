#include <BRepPrimAPI_MakeBox.hxx>
#include <DESTEP_Parameters.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <TDataStd_Name.hxx>
#include <TDocStd_Document.hxx>
#include <TopExp_Explorer.hxx>
#include <XCAFDimTolObjects_DimensionObject.hxx>
#include <XCAFDoc_Dimension.hxx>
#include <XCAFDoc_DimTolTool.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>

int main(int argc, char** argv) {
    if (argc != 2) return 1;
    Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
    XCAFDoc_DocumentTool::SetLengthUnit(document, 0.001);

    const auto shapes = XCAFDoc_DocumentTool::ShapeTool(document->Main());
    const auto box = BRepPrimAPI_MakeBox(20.0, 30.0, 40.0).Shape();
    const auto part = shapes->AddShape(box, false);
    TopExp_Explorer faces(box, TopAbs_FACE);
    const auto face = shapes->AddSubShape(part, faces.Current());

    const auto dimensions = XCAFDoc_DocumentTool::DimTolTool(document->Main());
    const auto sizeLabel = dimensions->AddDimension();
    TDataStd_Name::Set(sizeLabel, "Thickness");
    const auto definition = XCAFDoc_Dimension::Set(sizeLabel);
    Handle(XCAFDimTolObjects_DimensionObject) dimension = new XCAFDimTolObjects_DimensionObject;
    dimension->SetType(XCAFDimTolObjects_DimensionType_Size_Thickness);
    dimension->SetValue(20);
    dimension->SetLowerTolValue(0.1);
    dimension->SetUpperTolValue(0.2);
    definition->SetObject(dimension);
    dimensions->SetDimension(face, sizeLabel);

    DESTEP_Parameters parameters;
    parameters.WriteSchema = DESTEP_Parameters::WriteMode_StepSchema_AP242DIS;
    STEPCAFControl_Writer writer;
    writer.SetDimTolMode(true);
    return writer.Transfer(document, parameters) && writer.Write(argv[1]) == IFSelect_RetDone ? 0 : 1;
}
