// Continuous per-layer geometry adapted from the Rolulo JXL spatial renderer.
#include "SharpLayerGeometry.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

static float halfValue(uint16_t bits) {
    _Float16 value;
    std::memcpy(&value, &bits, sizeof(value));
    return value;
}

uint32_t sharpSealedMesh(const uint16_t *rgba, const uint16_t *moments, int w, int h,
                         int step, float focal, float *vertices, uint32_t *indices) {
    constexpr int no_support = UINT16_MAX;

    // First find the nearest valid y in each column, preferring smaller y on ties.
    std::vector<float> inverse(size_t(w) * h);
    std::vector<uint16_t> nearest(inverse.size(), no_support);
    std::vector<int> column(w, no_support);
    bool any_valid = false;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            const size_t i = size_t(y) * w + x;
            const float weight = halfValue(moments[4*i+3]);
            const float weightedDepth = halfValue(moments[4*i]);
            if (weight > 1e-6f && weightedDepth > 0 && std::isfinite(weightedDepth)) {
                inverse[i] = weight / weightedDepth;
                column[x] = y;
                any_valid = true;
            }
            nearest[i] = column[x];
        }
    }
    if (!any_valid) return 0;
    std::fill(column.begin(), column.end(), no_support);
    for (int y = h - 1; y >= 0; --y) {
        for (int x = 0; x < w; ++x) {
            const size_t i = size_t(y) * w + x;
            const int above = nearest[i];
            if (above == y) column[x] = y;
            if (column[x] != no_support &&
                (above == no_support || column[x] - y < y - above)) {
                nearest[i] = column[x];
            }
        }
    }

    const int nx = (w + step - 1) / step + 1, ny = (h + step - 1) / step + 1;
    std::vector<int> sites(w), starts(w);
    std::vector<float> grid(size_t(nx) * ny);
    std::vector<double> upper(nx), lower(nx);

    auto sample_row = [&](int y, std::vector<double> &out) {
        // Lower envelope of squared Euclidean distances. Each new site starts
        // where it is strictly closer, so equal distances prefer smaller x.
        const uint16_t *row = nearest.data() + size_t(y) * w;
        int count = 0;
        for (int x = 0; x < w; ++x) {
            if (row[x] == no_support) continue;
            const int dy = y - row[x];
            int start = 0;
            while (count) {
                const int prev = sites[count - 1], py = y - row[prev];
                const int numerator = x * x - prev * prev + dy * dy - py * py;
                start = int(std::floor(double(numerator) / (2 * (x - prev)))) + 1;
                if (start > starts[count - 1]) break;
                --count;
            }
            if (!count) start = 0;
            sites[count] = x;
            starts[count++] = start;
        }
        int current = 0;
        auto sample = [&](int x) {
            while (current + 1 < count && starts[current + 1] <= x) ++current;
            const int site = sites[current];
            return double(inverse[size_t(row[site]) * w + site]);
        };
        for (int i = 0; i < nx; ++i) {
            const int edge = std::min(i * step, w);
            const double left = sample(std::max(edge - 1, 0));
            out[i] = (left + sample(std::min(edge, w - 1))) * 0.5;
        }
    };

    for (int j = 0; j < ny; ++j) {
        const int edge = std::min(j * step, h);
        const int top = std::max(edge - 1, 0), bottom = std::min(edge, h - 1);
        sample_row(top, upper);
        if (top == bottom) {
            lower = upper;
        } else {
            sample_row(bottom, lower);
        }
        for (int i = 0; i < nx; ++i) {
            grid[size_t(j) * nx + i] = 1.0f / float((upper[i] + lower[i]) * 0.5);
        }
    }

    // Retain exactly the reference bilinear alpha footprint. Compact only
    // vertices with no incident retained cell, leaving the surface unchanged.
    constexpr uint32_t unused = UINT32_MAX;
    std::vector<uint32_t> remap(grid.size(), unused);
    uint32_t vertexCount = 0, indexCount = 0;
    auto vertex = [&](int i, int j) {
        const size_t k = size_t(j) * nx + i;
        auto &index = remap[k];
        if (index == unused) {
            const float z = grid[k];
            const int x = std::min(i * step, w), y = std::min(j * step, h);
            index = vertexCount++;
            float *value = vertices + size_t(index) * 5;
            value[0] = (x - w * .5f) * z / focal;
            value[1] = (y - h * .5f) * z / focal;
            value[2] = z;
            value[3] = float(x) / w;
            value[4] = float(y) / h;
        }
        return index;
    };
    for (int j = 0; j + 1 < ny; ++j) {
        const int top = std::max(j * step - 1, 0), bottom = std::min((j + 1) * step + 1, h);
        for (int i = 0; i + 1 < nx; ++i) {
            const int left = std::max(i * step - 1, 0), right = std::min((i + 1) * step + 1, w);
            bool visible = false;
            for (int y = top; y < bottom && !visible; ++y) {
                for (int x = left; x < right; ++x) {
                    if (rgba[(size_t(y) * w + x) * 4 + 3] > 0) {
                        visible = true;
                        break;
                    }
                }
            }
            if (visible) {
                const auto a = vertex(i, j), b = vertex(i + 1, j);
                const auto c = vertex(i, j + 1), d = vertex(i + 1, j + 1);
                const uint32_t cell[] = {a, b, c, b, d, c};
                std::copy(cell, cell + 6, indices + indexCount);
                indexCount += 6;
            }
        }
    }
    return indexCount;
}
