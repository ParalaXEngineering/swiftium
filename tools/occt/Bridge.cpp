#include "SwiftiumOCCT.h"
#include <STEPCAFControl_Reader.hxx>
#include <STEPConstruct_ExternRefs.hxx>
#include <TDocStd_Document.hxx>
#include <TDF_ChildIterator.hxx>
#include <algorithm>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <XCAFPrs.hxx>
#include <XCAFPrs_IndexedDataMapOfShapeStyle.hxx>
#include <TopoDS_Iterator.hxx>
#include <BRep_Builder.hxx>
#include <TopoDS_Compound.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRep_Tool.hxx>
#include <BRepGProp.hxx>
#include <GProp_GProps.hxx>
#include <BRepCheck_Analyzer.hxx>
#include <BRepBuilderAPI_NurbsConvert.hxx>
#include <BRepLib_ToolTriangulatedShape.hxx>
#include <TopoDS.hxx>
#include <Poly_Triangulation.hxx>
#include <Message_ProgressIndicator.hxx>
#include <Message.hxx>
#include <Message_Messenger.hxx>
#include <Message_PrinterOStream.hxx>
#include <Message_ProgressScope.hxx>
#include <Standard_Failure.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <XCAFDoc_ColorTool.hxx>
#include <TDataStd_Name.hxx>
#include <TCollection_ExtendedString.hxx>
#include <Interface_Static.hxx>
#include <BRepBuilderAPI_MakePolygon.hxx>
#include <BRepBuilderAPI_MakeEdge.hxx>
#include <BRepBuilderAPI_MakeWire.hxx>
#include <BRepBuilderAPI_MakeFace.hxx>
#include <BRepPrimAPI_MakePrism.hxx>
#include <BRepAlgoAPI_Cut.hxx>
#include <BRepBndLib.hxx>
#include <Bnd_Box.hxx>
#include <GC_MakeArcOfCircle.hxx>
#include <gp_Circ.hxx>
#include <gp_Trsf.hxx>
#include <TopTools_ListOfShape.hxx>
#include <cstdlib>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <vector>

struct SwiftiumOCCTCancellation { std::atomic<bool> cancelled{false}; };
struct SwiftiumOCCTMesh {
    std::vector<double> positions, normals;
    std::vector<uint32_t> indices;
    std::vector<SwiftiumOCCTMaterialRange> materials;
    size_t unsupportedStyles = 0;
    size_t missingFaces = 0, degenerateFaces = 0, invalidFaces = 0, repairedFaces = 0;
    double missingFaceArea = 0;
};
namespace {
// STEP transfer has process-wide OCCT registries. Keep kernel calls serialized.
std::mutex kernelMutex;
class Progress final : public Message_ProgressIndicator {
public:
    explicit Progress(SwiftiumOCCTCancellation *token) : token_(token) {}
    bool UserBreak() override { return token_ && token_->cancelled.load(); }
    void Show(const Message_ProgressScope &, const Standard_Boolean) override {}
private:
    SwiftiumOCCTCancellation *token_;
};
void checkCancellation(SwiftiumOCCTCancellation *token) {
    if (token && token->cancelled.load()) throw std::runtime_error("STEP loading cancelled");
}
void report(char *output, size_t capacity, const char *message) {
    if (output && capacity) { std::strncpy(output, message ? message : "OCCT failure", capacity - 1); output[capacity - 1] = 0; }
}

// Keep diagnostics off stdout so the CLI's JSON stays machine-readable.
void configureMessages() {
    static const bool configured = [] {
        Handle(Message_PrinterOStream) printer = new Message_PrinterOStream("cerr",false,Message_Warning);
        printer->SetToColorize(false);
        Message::DefaultMessenger()->ChangePrinters().Clear();
        Message::DefaultMessenger()->AddPrinter(printer);
        return true;
    }();
    (void)configured;
}
TopoDS_Shape extrude(const TopoDS_Wire &wire, double low, double high) {
    BRepBuilderAPI_MakeFace face(wire,true);
    if (!face.IsDone()) throw std::runtime_error("Invalid planar outline ring");
    return BRepPrimAPI_MakePrism(face.Face(),gp_Vec(0,0,high-low)).Shape();
}
TopoDS_Shape ringSolid(const double *xy, size_t count, double low, double high) {
    BRepBuilderAPI_MakePolygon polygon;
    for (size_t i = 0; i < count; ++i) {
        if (!std::isfinite(xy[2*i]) || !std::isfinite(xy[2*i+1])) throw std::runtime_error("Nonfinite outline point");
        polygon.Add(gp_Pnt(xy[2*i],xy[2*i+1],low));
    }
    polygon.Close();
    if (!polygon.IsDone()) throw std::runtime_error("Degenerate outline ring");
    return extrude(polygon.Wire(),low,high);
}
// Cut tools overshoot the solid's faces so the boolean never meets coplanar faces.
TopoDS_Shape cut(const TopoDS_Shape &solid, const TopTools_ListOfShape &tools) {
    if (tools.IsEmpty()) return solid;
    BRepAlgoAPI_Cut operation;
    TopTools_ListOfShape arguments; arguments.Append(solid);
    operation.SetArguments(arguments);
    operation.SetTools(tools);
    operation.Build();
    if (!operation.IsDone() || operation.HasErrors()) throw std::runtime_error("Board hole cut failed");
    return operation.Shape();
}
TopoDS_Shape prism(const SwiftiumOCCTPrism &p) {
    if (!p.points || !p.ring_sizes || p.ring_count == 0 || !std::isfinite(p.low) || !std::isfinite(p.high) || !(p.high > p.low))
        throw std::runtime_error("Invalid prism");
    const double *xy = p.points;
    TopoDS_Shape outline;
    TopTools_ListOfShape holes;
    for (size_t r = 0; r < p.ring_count; ++r) {
        if (p.ring_sizes[r] < 3) throw std::runtime_error("Outline ring has fewer than 3 points");
        if (r == 0) outline = ringSolid(xy,p.ring_sizes[r],p.low,p.high);
        else holes.Append(ringSolid(xy,p.ring_sizes[r],p.low-1,p.high+1));
        xy += 2*p.ring_sizes[r];
    }
    return cut(outline,holes);
}
// x1, y1, x2, y2, diameter: a cylinder, or a stadium slot between the two centres.
TopoDS_Shape holeTool(const double *h, double low, double high) {
    for (int i = 0; i < 5; ++i) if (!std::isfinite(h[i])) throw std::runtime_error("Nonfinite hole");
    const double r = h[4]/2;
    if (!(r > 0)) throw std::runtime_error("Invalid hole diameter");
    const gp_Pnt a(h[0],h[1],low), b(h[2],h[3],low);
    if (a.Distance(b) < 1e-6)
        return extrude(BRepBuilderAPI_MakeWire(BRepBuilderAPI_MakeEdge(gp_Circ(gp_Ax2(a,gp::DZ()),r))).Wire(),low,high);
    gp_Vec along(a,b); along.Normalize();
    const gp_Vec side(-along.Y()*r,along.X()*r,0);
    const gp_Pnt a1 = a.Translated(side), a2 = a.Translated(-side), b1 = b.Translated(side), b2 = b.Translated(-side);
    BRepBuilderAPI_MakeWire wire(BRepBuilderAPI_MakeEdge(a2,b2),
        BRepBuilderAPI_MakeEdge(GC_MakeArcOfCircle(b2,b.Translated(along*r),b1).Value()),
        BRepBuilderAPI_MakeEdge(b1,a1), BRepBuilderAPI_MakeEdge(GC_MakeArcOfCircle(a1,a.Translated(-along*r),a2).Value()));
    if (!wire.IsDone()) throw std::runtime_error("Invalid slot");
    return extrude(wire.Wire(),low,high);
}
void name(const TDF_Label &label, const char *text) {
    if (text && *text) TDataStd_Name::Set(label,TCollection_ExtendedString(text,Standard_True));
}
struct StyledFace { TopoDS_Face face; SwiftiumOCCTMaterialRange material; };
void collectFaces(const TopoDS_Shape &shape, const XCAFPrs_IndexedDataMapOfShapeStyle &styles,
                  SwiftiumOCCTMaterialRange inherited, std::vector<StyledFace> &faces,
                  size_t &unsupported, SwiftiumOCCTCancellation *token, unsigned depth = 0) {
    checkCancellation(token);
    if (depth > 256) throw std::runtime_error("STEP assembly nesting exceeds limit");
    if (styles.Contains(shape)) {
        const XCAFPrs_Style &style = styles.FindFromKey(shape);
        if (!style.IsVisible() || !style.Material().IsNull()) ++unsupported;
        if (style.IsSetColorSurf()) {
            double r, g, b;
            style.GetColorSurf().Values(r,g,b,Quantity_TOC_sRGB);
            inherited.red = float(r); inherited.green = float(g); inherited.blue = float(b);
            inherited.alpha = style.GetColorSurfRGBA().Alpha();
        }
    }
    if (shape.ShapeType() == TopAbs_FACE) { faces.push_back({TopoDS::Face(shape),inherited}); return; }
    // Accumulated topology locations match the located shapes in the XCAF style map.
    for (TopoDS_Iterator child(shape); child.More(); child.Next())
        collectFaces(child.Value(),styles,inherited,faces,unsupported,token,depth+1);
}
}
extern "C" {
SwiftiumOCCTCancellation *swiftium_occt_cancellation_create() {
    try { return new SwiftiumOCCTCancellation; } catch (...) { return nullptr; }
}
int swiftium_occt_is_cancelled(const SwiftiumOCCTCancellation *token) { return token && token->cancelled.load(); }
void swiftium_occt_cancel(SwiftiumOCCTCancellation *token) { if (token) token->cancelled.store(true); }
void swiftium_occt_cancellation_free(SwiftiumOCCTCancellation *token) { delete token; }
SwiftiumOCCTMesh *swiftium_occt_read_step(const uint8_t *bytes, size_t length,
    double deflection, size_t maximumTriangles, SwiftiumOCCTCancellation *token,
    char *error, size_t errorCapacity) {
    try {
        if (!bytes || length == 0 || length > 16 * 1024 * 1024 || !std::isfinite(deflection)
            || deflection < 0.001 || deflection > 1 || maximumTriangles == 0 || maximumTriangles > 2000000)
            throw std::runtime_error("Invalid STEP payload or tessellation limits");
        checkCancellation(token);
        std::lock_guard<std::mutex> lock(kernelMutex);
        checkCancellation(token);
        configureMessages();
        Handle(Progress) progress = new Progress(token);
        STEPCAFControl_Reader reader;
        reader.SetColorMode(true);
        reader.SetNameMode(false);
        reader.SetLayerMode(false);
        reader.SetPropsMode(false);
        std::istringstream stream(std::string(reinterpret_cast<const char *>(bytes), length));
        if (reader.ReadStream("embedded.step", stream) != IFSelect_RetDone)
            throw std::runtime_error("OCCT could not parse STEP payload");
        checkCancellation(token);
        STEPConstruct_ExternRefs external(reader.Reader().WS());
        external.LoadExternRefs();
        if (external.NbExternRefs() != 0) throw std::runtime_error("External STEP references are unsupported for embedded models");
        reader.ChangeReader().SetSystemLengthUnit(1.0);
        Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
        const int roots = reader.NbRootsForTransfer();
        if (roots == 0) throw std::runtime_error("STEP has no transferable geometry");
        for (int root = 1; root <= roots; ++root) {
            if (!reader.TransferOneRoot(root,document,progress->Start()))
                throw std::runtime_error("STEP root transfer was incomplete");
            checkCancellation(token);
        }
        const Handle(XCAFDoc_ShapeTool) shapeTool = XCAFDoc_DocumentTool::ShapeTool(document->Main());
        TDF_LabelSequence labels;
        shapeTool->GetFreeShapes(labels);
        BRep_Builder builder;
        TopoDS_Compound shape;
        builder.MakeCompound(shape);
        XCAFPrs_IndexedDataMapOfShapeStyle styles;
        for (int i = 1; i <= labels.Length(); ++i) {
            builder.Add(shape,shapeTool->GetShape(labels.Value(i)));
            XCAFPrs::CollectStyleSettings(labels.Value(i),TopLoc_Location(),styles);
        }
        BRepMesh_IncrementalMesh mesher;
        mesher.SetShape(shape);
        mesher.ChangeParameters().Deflection = deflection;
        mesher.ChangeParameters().Angle = 0.35;
        mesher.ChangeParameters().InParallel = false;
        mesher.Perform(progress->Start());
        checkCancellation(token);
        auto result = std::unique_ptr<SwiftiumOCCTMesh>(new SwiftiumOCCTMesh);
        std::vector<StyledFace> faces;
        collectFaces(shape,styles,{0,0,-1,-1,-1,1},faces,result->unsupportedStyles,token);
        for (const StyledFace &styled : faces) {
            checkCancellation(token);
            TopoDS_Face face = styled.face;
            TopLoc_Location location;
            Handle(Poly_Triangulation) mesh = BRep_Tool::Triangulation(face, location);
            if (mesh.IsNull() || mesh->NbTriangles() == 0) {
                GProp_GProps properties;
                BRepGProp::SurfaceProperties(face,properties);
                const double area = std::abs(properties.Mass());
                if (area == 0) { ++result->degenerateFaces; continue; }
                const bool valid = BRepCheck_Analyzer(face).IsValid();
                if (valid) {
                    // Some valid conical faces fail OCCT's analytic mesher; exact NURBS conversion preserves the surface.
                    const TopoDS_Shape converted = BRepBuilderAPI_NurbsConvert(face,true).Shape();
                    if (converted.ShapeType() == TopAbs_FACE) {
                        face = TopoDS::Face(converted);
                        BRepMesh_IncrementalMesh retry;
                        retry.SetShape(face);
                        retry.ChangeParameters().Deflection = deflection;
                        retry.ChangeParameters().Angle = 0.35;
                        retry.ChangeParameters().InParallel = false;
                        retry.Perform(progress->Start());
                        checkCancellation(token);
                        mesh = BRep_Tool::Triangulation(face,location);
                    }
                }
                if (mesh.IsNull() || mesh->NbTriangles() == 0) {
                    ++result->missingFaces;
                    if (!valid) ++result->invalidFaces;
                    if (std::isfinite(area)) result->missingFaceArea += area;
                    continue;
                }
                ++result->repairedFaces;
            }
            if (static_cast<size_t>(mesh->NbTriangles()) > maximumTriangles - result->indices.size() / 3)
                throw std::runtime_error("STEP exceeds triangle limit");
            if (static_cast<size_t>(mesh->NbNodes()) > maximumTriangles * 3 - result->positions.size() / 3)
                throw std::runtime_error("STEP exceeds vertex limit");
            BRepLib_ToolTriangulatedShape::ComputeNormals(face, mesh);
            const gp_Trsf transform = location.Transformation();
            const bool reversed = face.Orientation() == TopAbs_REVERSED;
            const uint32_t offset = static_cast<uint32_t>(result->positions.size() / 3);
            for (int i = 1; i <= mesh->NbNodes(); ++i) {
                const gp_Pnt point = mesh->Node(i).Transformed(transform);
                gp_Dir normal = mesh->Normal(i).Transformed(transform);
                if (reversed) normal.Reverse();
                if (!std::isfinite(point.X()) || !std::isfinite(point.Y()) || !std::isfinite(point.Z()))
                    throw std::runtime_error("STEP has nonfinite geometry");
                result->positions.insert(result->positions.end(), {point.X(), point.Y(), point.Z()});
                result->normals.insert(result->normals.end(), {normal.X(), normal.Y(), normal.Z()});
            }
            auto material = styled.material;
            material.firstIndex = uint32_t(result->indices.size());
            material.indexCount = uint32_t(mesh->NbTriangles()) * 3;
            if (!result->materials.empty() && result->materials.back().red == material.red
                && result->materials.back().green == material.green && result->materials.back().blue == material.blue
                && result->materials.back().alpha == material.alpha)
                result->materials.back().indexCount += material.indexCount;
            else result->materials.push_back(material);
            for (int i = 1; i <= mesh->NbTriangles(); ++i) {
                int a, b, c; mesh->Triangle(i).Get(a,b,c);
                if (reversed != transform.IsNegative()) std::swap(b,c);
                result->indices.insert(result->indices.end(), {offset + uint32_t(a-1),offset + uint32_t(b-1),offset + uint32_t(c-1)});
            }
        }
        if (result->indices.empty()) throw std::runtime_error("STEP contains no tessellated faces");
        return result.release();
    } catch (const Standard_Failure &failure) { report(error,errorCapacity,failure.GetMessageString()); }
      catch (const std::exception &failure) { report(error,errorCapacity,failure.what()); }
      catch (...) { report(error,errorCapacity,"Unknown OCCT failure"); }
    return nullptr;
}
const double *swiftium_occt_positions(const SwiftiumOCCTMesh *mesh) { return mesh->positions.data(); }
const double *swiftium_occt_normals(const SwiftiumOCCTMesh *mesh) { return mesh->normals.data(); }
const uint32_t *swiftium_occt_indices(const SwiftiumOCCTMesh *mesh) { return mesh->indices.data(); }
size_t swiftium_occt_vertex_count(const SwiftiumOCCTMesh *mesh) { return mesh->positions.size()/3; }
size_t swiftium_occt_index_count(const SwiftiumOCCTMesh *mesh) { return mesh->indices.size(); }
size_t swiftium_occt_missing_face_count(const SwiftiumOCCTMesh *mesh) { return mesh->missingFaces; }
size_t swiftium_occt_degenerate_face_count(const SwiftiumOCCTMesh *mesh) { return mesh->degenerateFaces; }
size_t swiftium_occt_invalid_face_count(const SwiftiumOCCTMesh *mesh) { return mesh->invalidFaces; }
size_t swiftium_occt_repaired_face_count(const SwiftiumOCCTMesh *mesh) { return mesh->repairedFaces; }
double swiftium_occt_missing_face_area(const SwiftiumOCCTMesh *mesh) { return mesh->missingFaceArea; }
const SwiftiumOCCTMaterialRange *swiftium_occt_materials(const SwiftiumOCCTMesh *mesh) { return mesh->materials.data(); }
size_t swiftium_occt_material_count(const SwiftiumOCCTMesh *mesh) { return mesh->materials.size(); }
size_t swiftium_occt_unsupported_style_count(const SwiftiumOCCTMesh *mesh) { return mesh->unsupportedStyles; }
void swiftium_occt_mesh_free(SwiftiumOCCTMesh *mesh) { delete mesh; }
uint8_t *swiftium_occt_write_board_step(const char *boardName, SwiftiumOCCTPrism board, float boardRed, float boardGreen,
    float boardBlue, const double *holes, size_t holeCount, const SwiftiumOCCTModel *models, size_t modelCount,
    const SwiftiumOCCTPart *parts, size_t partCount, uint8_t *status, size_t *length, SwiftiumOCCTCancellation *token,
    char *error, size_t errorCapacity) {
    try {
        if (!length || (holeCount && !holes) || (modelCount && !models) || (partCount && (!parts || !status)))
            throw std::runtime_error("Invalid board STEP arguments");
        std::lock_guard<std::mutex> lock(kernelMutex);
        configureMessages();
        Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
        XCAFDoc_DocumentTool::SetLengthUnit(document,0.001);
        const Handle(XCAFDoc_ShapeTool) shapes = XCAFDoc_DocumentTool::ShapeTool(document->Main());
        const Handle(XCAFDoc_ColorTool) colors = XCAFDoc_DocumentTool::ColorTool(document->Main());
        const TDF_Label assembly = shapes->NewShape();
        name(assembly,boardName);
        TopTools_ListOfShape tools;
        for (size_t i = 0; i < holeCount; ++i) tools.Append(holeTool(holes+5*i,board.low-1,board.high+1));
        checkCancellation(token);
        const TDF_Label substrate = shapes->AddShape(cut(prism(board),tools),false);
        name(substrate,"Board");
        colors->SetColor(substrate,Quantity_Color(boardRed,boardGreen,boardBlue,Quantity_TOC_sRGB),XCAFDoc_ColorSurf);
        name(shapes->AddComponent(assembly,substrate,TopLoc_Location()),"Board");
        // Each model is read once into this document (its colours and names kept); a model that fails leaves nothing behind.
        std::vector<std::vector<TDF_Label>> roots(modelCount);
        std::vector<bool> tried(modelCount,false);
        auto modelRoots = [&](long index) -> const std::vector<TDF_Label> & {
            static const std::vector<TDF_Label> none;
            if (index < 0 || size_t(index) >= modelCount) return none;
            if (tried[index]) return roots[index];
            tried[index] = true;
            TDF_LabelSequence before;
            shapes->GetFreeShapes(before);
            auto isNew = [&](const TDF_Label &label) { for (int i = 1; i <= before.Length(); ++i) if (before.Value(i) == label) return false; return true; };
            // Every label a transfer creates sits under the shape tool's label with a higher tag; a failure forgets them all
            // (free or not), so no stray part labels reach the assembly.
            Standard_Integer lastTag = 0;
            for (TDF_ChildIterator it(shapes->Label()); it.More(); it.Next()) lastTag = std::max(lastTag,it.Value().Tag());
            std::vector<TDF_Label> added;
            try {
                const SwiftiumOCCTModel &model = models[index];
                if (!model.bytes || model.length == 0 || model.length > 16*1024*1024) throw std::runtime_error("Invalid STEP payload");
                STEPCAFControl_Reader reader;
                reader.SetColorMode(true); reader.SetNameMode(true); reader.SetLayerMode(false); reader.SetPropsMode(false);
                std::istringstream stream(std::string(reinterpret_cast<const char *>(model.bytes),model.length));
                if (reader.ReadStream("embedded.step",stream) != IFSelect_RetDone) throw std::runtime_error("unparsable");
                STEPConstruct_ExternRefs external(reader.Reader().WS());
                external.LoadExternRefs();
                if (external.NbExternRefs() != 0) throw std::runtime_error("external references");
                reader.ChangeReader().SetSystemLengthUnit(1.0);
                if (!reader.Transfer(document)) throw std::runtime_error("transfer failed");
                TDF_LabelSequence after;
                shapes->GetFreeShapes(after);
                for (int i = 1; i <= after.Length(); ++i) if (after.Value(i) != assembly && isNew(after.Value(i))) added.push_back(after.Value(i));
                if (added.empty()) throw std::runtime_error("no geometry");
                roots[index] = added;
            } catch (...) {
                std::vector<TDF_Label> stray;
                for (TDF_ChildIterator it(shapes->Label()); it.More(); it.Next()) if (it.Value().Tag() > lastTag) stray.push_back(it.Value());
                for (TDF_Label &label : stray) label.ForgetAllAttributes(true);
            }
            return roots[index];
        };
        for (size_t i = 0; i < partCount; ++i) {
            checkCancellation(token);
            const SwiftiumOCCTPart &part = parts[i];
            status[i] = 0;
            const std::vector<TDF_Label> &placed = modelRoots(part.model);
            if (!placed.empty()) {
                const double *t = part.transform;
                gp_Trsf transform;
                transform.SetValues(t[0],t[1],t[2],t[3],t[4],t[5],t[6],t[7],t[8],t[9],t[10],t[11]);
                for (const TDF_Label &root : placed) name(shapes->AddComponent(assembly,root,TopLoc_Location(transform)),part.name);
                status[i] = 1;
            } else if (part.envelope.ring_count > 0) {
                // An envelope OCCT rejects skips this part only (status 0); the Swift side lists it.
                TopoDS_Shape solid;
                try { solid = prism(part.envelope); } catch (...) { continue; }
                const TDF_Label body = shapes->AddShape(solid,false);
                name(body,part.name);
                colors->SetColor(body,Quantity_Color(part.red,part.green,part.blue,Quantity_TOC_sRGB),XCAFDoc_ColorSurf);
                name(shapes->AddComponent(assembly,body,TopLoc_Location()),part.name);
                status[i] = 2;
            }
        }
        shapes->UpdateAssemblies();
        checkCancellation(token);
        STEPCAFControl_Writer writer;
        writer.SetColorMode(true); writer.SetNameMode(true); writer.SetLayerMode(false); writer.SetPropsMode(false);
        Interface_Static::SetCVal("write.step.unit","MM");
        if (!writer.Transfer(document,STEPControl_AsIs)) throw std::runtime_error("OCCT could not transfer the board to STEP");
        std::ostringstream output;
        if (writer.WriteStream(output) != IFSelect_RetDone) throw std::runtime_error("OCCT could not write the STEP file");
        const std::string text = output.str();
        uint8_t *bytes = static_cast<uint8_t *>(std::malloc(text.size()));
        if (!bytes) throw std::bad_alloc();
        std::memcpy(bytes,text.data(),text.size());
        *length = text.size();
        return bytes;
    } catch (const Standard_Failure &failure) { report(error,errorCapacity,failure.GetMessageString()); }
      catch (const std::exception &failure) { report(error,errorCapacity,failure.what()); }
      catch (...) { report(error,errorCapacity,"Unknown OCCT failure"); }
    return nullptr;
}
void swiftium_occt_free(void *pointer) { std::free(pointer); }
long swiftium_occt_step_part_boxes(const uint8_t *bytes, size_t length, double *boxes, size_t capacity,
    char *error, size_t errorCapacity) {
    try {
        if (!bytes || length == 0 || length > 256*1024*1024 || (capacity && !boxes)) throw std::runtime_error("Invalid STEP payload");
        std::lock_guard<std::mutex> lock(kernelMutex);
        configureMessages();
        STEPCAFControl_Reader reader;
        reader.SetColorMode(false); reader.SetNameMode(false); reader.SetLayerMode(false); reader.SetPropsMode(false);
        std::istringstream stream(std::string(reinterpret_cast<const char *>(bytes),length));
        if (reader.ReadStream("board.step",stream) != IFSelect_RetDone) throw std::runtime_error("OCCT could not parse STEP payload");
        reader.ChangeReader().SetSystemLengthUnit(1.0);
        Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
        if (!reader.Transfer(document)) throw std::runtime_error("STEP transfer failed");
        const Handle(XCAFDoc_ShapeTool) shapes = XCAFDoc_DocumentTool::ShapeTool(document->Main());
        TDF_LabelSequence free, parts;
        shapes->GetFreeShapes(free);
        for (int i = 1; i <= free.Length(); ++i) {
            TDF_LabelSequence components;
            if (XCAFDoc_ShapeTool::IsAssembly(free.Value(i)) && XCAFDoc_ShapeTool::GetComponents(free.Value(i),components)) parts.Append(components);
            else parts.Append(free.Value(i));
        }
        for (int i = 1; i <= parts.Length(); ++i) {
            if (size_t(i) > capacity) break;
            Bnd_Box box;
            BRepBndLib::AddOptimal(XCAFDoc_ShapeTool::GetShape(parts.Value(i)),box,false,false);
            if (box.IsVoid()) throw std::runtime_error("STEP part without geometry");
            box.Get(boxes[6*(i-1)],boxes[6*(i-1)+1],boxes[6*(i-1)+2],boxes[6*(i-1)+3],boxes[6*(i-1)+4],boxes[6*(i-1)+5]);
        }
        return parts.Length();
    } catch (const Standard_Failure &failure) { report(error,errorCapacity,failure.GetMessageString()); }
      catch (const std::exception &failure) { report(error,errorCapacity,failure.what()); }
      catch (...) { report(error,errorCapacity,"Unknown OCCT failure"); }
    return -1;
}
}
