#pragma once

#include "STEPImport.h"
#include <vector>

struct STEPModel {
    std::vector<STEPVertex> vertices;
    std::vector<uint32_t> indices;
    std::vector<STEPPoint> edges;
    std::vector<STEPDimension> dimensions;
    STEPGeometry geometry{};
};
