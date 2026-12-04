// Projection and depth radix sort adapted from the SHARP Metal research benchmark.
#include "SharpLayerGeometry.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <dispatch/dispatch.h>
#include <vector>

using Matrix = std::array<float, 9>;
using Cov = std::array<float, 6>;
struct Gaussian {
    float mean[3], scale[3], quat[4], rgb[3], opacity;
};
using Splat = std::array<float, 12>;
constexpr int workers = 6;

template<class F> static void parallel(size_t count, F fn) {
    dispatch_apply(workers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t k) {
        for (size_t i = count * k / workers; i < count * (k + 1) / workers; ++i) fn(i);
    });
}

static Matrix rotation(const float *q) {
    double w=q[0], x=q[1], y=q[2], z=q[3];
    double norm=std::sqrt(((x*x+y*y)+z*z)+w*w);
    w/=norm; x/=norm; y/=norm; z/=norm;
    double xx=x*x, yy=y*y, zz=z*z, ww=w*w;
    double xy=x*y, xz=x*z, yz=y*z, xw=x*w, yw=y*w, zw=z*w;
    return {float(xx-yy-zz+ww), float(2*(xy-zw)), float(2*(xz+yw)),
            float(2*(xy+zw)), float(-xx+yy-zz+ww), float(2*(yz-xw)),
            float(2*(xz-yw)), float(2*(yz+xw)), float(-xx-yy+zz+ww)};
}
static float entry(const Matrix &r, const float *s2, int a, int b) {
    a*=3; b*=3;
    float value=(r[a]*s2[0])*r[b];
    value=std::fma(r[a+1]*s2[1], r[b+1], value);
    return std::fma(r[a+2]*s2[2], r[b+2], value);
}
static Cov upper(const Matrix &r, const float *s) {
    float s2[]={s[0]*s[0], s[1]*s[1], s[2]*s[2]};
    return {entry(r,s2,0,0), entry(r,s2,0,1), entry(r,s2,0,2),
            entry(r,s2,1,1), entry(r,s2,1,2), entry(r,s2,2,2)};
}
static bool project(const Gaussian &g, const Cov &c, int w, int h, int pad, Splat &out) {
    float x=g.mean[0], y=g.mean[1], z=g.mean[2];
    if (z<=.001 || !std::isfinite(z)) return false;
    // The two NDC-to-camera scale factors cancel the focal length here.
    double fx=w/2., fy=h/2.;
    double u=fx*x/z+fx+pad, v=fy*y/z+fy+pad;
    double ax=fx/z, az=-fx*x/(z*z), by=fy/z, bz=-fy*y/(z*z);
    double aa=c[0]*ax*ax+c[5]*az*az+2*(c[2]*ax*az)+.3;
    double cc=c[3]*by*by+c[5]*bz*bz+2*(c[4]*by*bz)+.3;
    double bb=ax*(c[1]*by+c[2]*bz)+az*(c[4]*by+c[5]*bz);
    double det=aa*cc-bb*bb;
    if (!(det>0)) return false;
    double rx=3*std::sqrt(aa), ry=3*std::sqrt(cc);
    if (u+rx<0 || u-rx>=w+2*pad || v+ry<0 || v-ry>=h+2*pad) return false;
    const double limit=std::max(96.,w*.2);
    if (float(rx)>limit || float(ry)>limit) return false;
    out={float(u),float(v),float(cc/det),float(-bb/det),float(aa/det),float(rx),float(ry),
         g.opacity,g.rgb[0],g.rgb[1],g.rgb[2],z};
    return true;
}
static uint32_t key(float z) {
    uint32_t bits;
    std::memcpy(&bits, &z, sizeof(bits));
    return ~bits;   // Positive float32 center depths sort in reverse bit order.
}
static void radix(std::vector<uint32_t> &ids, const std::vector<Splat> &values) {
    std::vector<uint32_t> scratch(ids.size());
    uint32_t count[3][2048]{};
    for (uint32_t i: ids) {
        uint32_t k=key(values[i][11]);
        ++count[0][k&2047]; ++count[1][(k>>11)&2047]; ++count[2][k>>22];
    }
    for (int digit=0; digit<3; ++digit) {
        uint32_t sum=0;
        for (auto &c: count[digit]) {
            uint32_t next=sum+c;
            c=sum; sum=next;
        }
        for (uint32_t i: ids) {
            uint32_t bin=(key(values[i][11])>>(11*digit))&2047;
            scratch[count[digit][bin]++]=i;
        }
        ids.swap(scratch);
    }
}

uint32_t sharpProject(const float *raw, uint32_t count, int width, int height, int padding,
                      float *splats, uint32_t bands[17], float *referenceDisparity) {
    std::vector<Splat> projected(count);
    std::vector<uint8_t> visible(count);
    parallel(count, [&](size_t i) {
        Gaussian gaussian;
        std::memcpy(&gaussian, raw + 14*i, sizeof(gaussian));
        if (gaussian.opacity > 1.f/255.f)
            visible[i] = project(gaussian, upper(rotation(gaussian.quat), gaussian.scale),
                                 width, height, padding, projected[i]);
    });
    std::vector<uint32_t> order;
    order.reserve(count);
    for (uint32_t i=0; i<count; ++i)
        if (visible[i]) order.push_back(i);
    if (order.empty()) return 0;
    radix(order, projected);
    auto disparity = [&](size_t i) { return 1.f / projected[order[i]][11]; };
    // Equal-width inverse-depth bands preserve ordering under small camera translations.
    float low = disparity(0), high = disparity(order.size()-1);
    *referenceDisparity = disparity(size_t(double(order.size()-1) * .85));
    bands[0] = 0;
    bands[16] = uint32_t(order.size());
    size_t cursor = 0;
    for (int slice=1; slice<16; ++slice) {
        float edge = low + (high-low)*slice/16;
        while (cursor<order.size() && disparity(cursor)<edge) ++cursor;
        bands[slice] = uint32_t(cursor);
    }
    for (size_t i=0; i<order.size(); ++i)
        std::memcpy(splats + 12*i, projected[order[i]].data(), sizeof(Splat));
    return uint32_t(order.size());
}
