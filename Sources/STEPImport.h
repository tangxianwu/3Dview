#ifndef STEPImport_h
#define STEPImport_h
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct { float x, y, z; } STEPPoint;
typedef struct { STEPPoint position, normal, color; } STEPVertex;
typedef struct {
    const STEPVertex *vertices;
    size_t vertexCount;
    const uint32_t *indices;
    size_t indexCount;
    const STEPPoint *edges;
    size_t edgeVertexCount;
    double width, depth, height;
    STEPPoint halfExtents;
} STEPGeometry;

typedef struct STEPModel STEPModel;

STEPModel *step_read(const char *path, char *error, size_t errorCapacity);
STEPGeometry step_geometry(const STEPModel *model);
void step_free(STEPModel *model);

#ifdef __cplusplus
}
#endif
#endif
