#ifndef STEPImport_h
#define STEPImport_h
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct { float x, y, z; } STEPPoint;
typedef struct { STEPPoint position, normal, color; } STEPVertex;
typedef enum {
    STEPDimensionLength, STEPDimensionDiameter, STEPDimensionRadius, STEPDimensionAngle,
    STEPDimensionThickness
} STEPDimensionKind;
typedef struct {
    STEPDimensionKind kind;
    double value, lower, upper;
    bool hasRange, hasTolerance;
    bool hasAnchor;
    STEPPoint anchor;
} STEPDimension;
typedef struct {
    const STEPVertex *vertices;
    size_t vertexCount;
    const uint32_t *indices;
    size_t indexCount;
    const STEPPoint *edges;
    size_t edgeVertexCount;
    const STEPDimension *dimensions;
    size_t dimensionCount;
    double width, depth, height;
    STEPPoint halfExtents;
    bool hasReferenceGeometry;
} STEPGeometry;

typedef struct STEPModel STEPModel;

STEPModel *step_read(const char *path, bool showReferences, char *error, size_t errorCapacity);
STEPModel *ply_read(const char *path, char *error, size_t errorCapacity);
STEPGeometry step_geometry(const STEPModel *model);
void step_free(STEPModel *model);

#ifdef __cplusplus
}
#endif
#endif
