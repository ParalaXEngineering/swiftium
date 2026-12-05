// Generates our own simple geometry; no third-party design fixtures are redistributed.
#include <BRepPrimAPI_MakeBox.hxx>
#include <BRep_Builder.hxx>
#include <TopoDS_Compound.hxx>
#include <STEPControl_Writer.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <STEPConstruct_ExternRefs.hxx>
#include <StepData_StepModel.hxx>
#include <StepBasic_ProductDefinition.hxx>
#include <TDocStd_Document.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <XCAFDoc_ColorTool.hxx>
#include <Quantity_Color.hxx>
#include <Quantity_ColorRGBA.hxx>
#include <TopExp_Explorer.hxx>
#include <BRepGProp.hxx>
#include <GProp_GProps.hxx>
#include <Interface_Static.hxx>
#include <gp_Trsf.hxx>
#include <string>
#include <stdexcept>

void write(const TopoDS_Shape &shape, const std::string &path, const char *unit) {
    STEPControl_Writer writer;
    Interface_Static::SetCVal("write.step.unit",unit);
    if (writer.Transfer(shape,STEPControl_AsIs) != IFSelect_RetDone || writer.Write(path.c_str()) != IFSelect_RetDone)
        throw std::runtime_error("Fixture STEP write failed");
}
void writeExternal(const std::string &path) {
    STEPControl_Writer writer;
    if (writer.Transfer(BRepPrimAPI_MakeBox(2,3,4).Shape(),STEPControl_AsIs) != IFSelect_RetDone)
        throw std::runtime_error("External fixture transfer failed");
    auto model = writer.Model();
    for (int i = 1; i <= model->NbEntities(); ++i) {
        auto product = Handle(StepBasic_ProductDefinition)::DownCast(model->Value(i));
        if (product.IsNull()) continue;
        STEPConstruct_ExternRefs refs(writer.WS());
        const int reference = refs.AddExternRef("must-not-be-read.step",product,"STEP AP214");
        refs.WriteExternRefs(reference);
        if (writer.Write(path.c_str()) != IFSelect_RetDone) throw std::runtime_error("External fixture write failed");
        return;
    }
    throw std::runtime_error("Fixture product missing");
}
void writeColors(const std::string &path) {
    Handle(TDocStd_Document) doc = new TDocStd_Document("BinXCAF");
    auto shapes = XCAFDoc_DocumentTool::ShapeTool(doc->Main());
    auto colors = XCAFDoc_DocumentTool::ColorTool(doc->Main());
    const auto assembly = shapes->NewShape();
    const auto shared = shapes->AddShape(BRepPrimAPI_MakeBox(2,3,4).Shape(),false);
    colors->SetColor(shared,Quantity_Color(0.2,0.6,0.3,Quantity_TOC_sRGB),XCAFDoc_ColorGen);
    shapes->AddComponent(assembly,shared,TopLoc_Location());
    gp_Trsf location; location.SetTranslation(gp_Vec(10,0,0));
    auto occurrence = shapes->AddComponent(assembly,shared,TopLoc_Location(location));
    colors->SetColor(occurrence,Quantity_Color(0.8,0.5,0.1,Quantity_TOC_sRGB),XCAFDoc_ColorSurf);
    const auto box = BRepPrimAPI_MakeBox(2,3,4).Shape();
    const auto solid = shapes->AddShape(box,false);
    colors->SetColor(solid,Quantity_Color(0.7,0.2,0.4,Quantity_TOC_sRGB),XCAFDoc_ColorSurf);
    for (TopExp_Explorer face(box,TopAbs_FACE); face.More(); face.Next()) {
        GProp_GProps props; BRepGProp::SurfaceProperties(face.Current(),props);
        if (props.CentreOfMass().Z() > 3.9)
            colors->SetColor(shapes->AddSubShape(solid,face.Current()),Quantity_ColorRGBA(Quantity_Color(0.1,0.3,0.9,Quantity_TOC_sRGB),0.65f),XCAFDoc_ColorSurf);
    }
    location.SetTranslation(gp_Vec(20,0,0));
    shapes->AddComponent(assembly,solid,TopLoc_Location(location));
    // Independent unstyled root exercises the saved Altium body-colour fallback.
    shapes->AddShape(BRepPrimAPI_MakeBox(gp_Pnt(40,0,0),2,3,4).Shape(),false);
    shapes->UpdateAssemblies();
    STEPCAFControl_Writer writer;
    Interface_Static::SetCVal("write.step.unit","MM");
    if (!writer.Transfer(doc) || writer.Write(path.c_str()) != IFSelect_RetDone)
        throw std::runtime_error("Colour fixture STEP write failed");
}
int main(int argc, char **argv) {
    if (argc != 2) return 1;
    const std::string root(argv[1]);
    writeExternal(root+"/external-reference.step");
    writeColors(root+"/coloured-assembly.step");
    write(BRepPrimAPI_MakeBox(2,3,4).Shape(),root+"/box-mm.step","MM");
    write(BRepPrimAPI_MakeBox(25.4,50.8,76.2).Shape(),root+"/box-inch.step","INCH");
    BRep_Builder builder;
    TopoDS_Compound compound; builder.MakeCompound(compound);
    const TopoDS_Shape box = BRepPrimAPI_MakeBox(2,3,4).Shape();
    builder.Add(compound,box);
    gp_Trsf transform; transform.SetTranslation(gp_Vec(10,20,30));
    builder.Add(compound,box.Moved(TopLoc_Location(transform)));
    write(compound,root+"/placed-pair.step","MM");
}
