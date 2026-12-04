#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Interleaved SHARP output: mean, scale, quaternion (wxyz), linear RGB, opacity.
uint32_t sharpProject(const float *gaussians, uint32_t count, int width, int height, int padding,
                      float *splats, uint32_t bands[17], float *referenceDisparity);

// Buffers hold five floats per grid vertex and six indices per grid cell.
uint32_t sharpSealedMesh(const uint16_t *rgba, const uint16_t *moments, int width, int height,
                        int step, float focal, float *vertices, uint32_t *indices);

#ifdef __cplusplus
}
#endif
