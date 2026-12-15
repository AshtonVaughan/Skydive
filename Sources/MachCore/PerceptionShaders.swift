// Compiled by the device at startup. No .metallib or offline compiler is needed.
enum PerceptionShaders {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Tile {
        uint maskLo, maskHi;         // One foreground bit per pixel, row major.
        float weight, momentX, momentY;
        float change, deviation;
        uint detail;                 // Bootstrap RGB bin, then returning pixel count.
    };

    struct History {
        uchar4 previous;
        uchar4 background;
    };

    inline float delta(float3 a, float3 b) {
        return max3(abs(a.r-b.r), abs(a.g-b.g), abs(a.b-b.b));
    }

    // A robust local prior for pixels whose temporal history is empty. Off-axis
    // offsets avoid repeatedly sampling along a single line of a patterned surface.
    inline float3 surround(texture2d<float, access::read> tex, int2 p, int4 roi) {
        int r = max(6, min(roi.z-roi.x, roi.w-roi.y) / 7);
        int s = max(3, r / 3);
        int2 a = int2(r, s), b = int2(-s, r), c = int2(s-r, -r);
        int2 lo = roi.xy, hi = roi.zw-1;
        float3 m = median3(tex.read(uint2(clamp(p+a,lo,hi))).rgb,
                           tex.read(uint2(clamp(p+b,lo,hi))).rgb,
                           tex.read(uint2(clamp(p+c,lo,hi))).rgb);
        float3 n = median3(tex.read(uint2(clamp(p-a,lo,hi))).rgb,
                           tex.read(uint2(clamp(p-b,lo,hi))).rgb,
                           tex.read(uint2(clamp(p-c,lo,hi))).rgb);
        float3 t = tex.read(uint2(clamp(p+int2(-r,s),lo,hi))).rgb;
        return median3(m,n,t);
    }

    // One 32-lane SIMD group per 8x8 tile. Each lane handles two rows.
    kernel void detect_visual_change_kernel(
        texture2d<float, access::read> current [[texture(0)]],
        texture2d<float, access::write> patch [[texture(1)]],
        device Tile *tiles [[buffer(0)]],
        device History *history [[buffer(1)]],
        constant uint *params [[buffer(2)]],
        uint2 tile [[threadgroup_position_in_grid]],
        uint lane [[thread_index_in_threadgroup]]) {
        const int4 roi = int4(params[0], params[1], params[2], params[3]);
        const uint age = params[4];
        const uint width = current.get_width();
        const uint index = tile.y * ((width+7)/8) + tile.x;
        if (params[5] != 0) {
            uint2 origin = tile * 8;
            bool dirty = false;
            for (uint j = 0; j < params[5]; ++j) {
                uint i = 16 + 4*j;
                dirty |= origin.x < params[i+2] && origin.y < params[i+3] &&
                         origin.x+8 > params[i] && origin.y+8 > params[i+1];
            }
            if (!dirty) {
                if (lane == 0) tiles[index] = Tile{};
                return;
            }
        }
        float3 moment = 0, colorSum = 0;
        float2 energy = 0;
        uint2 mask = 0;
        uint removed = 0;
        for (uint row = 0; row < 2; ++row) {
            uint2 local = uint2(lane & 7, (lane >> 3) + row*4);
            uint2 p = tile * 8 + local;
            if (any(int2(p) < roi.xy) || any(int2(p) >= roi.zw)) continue;
            uint i = p.y * width + p.x;
            float4 sample = current.read(p);
            float3 now = sample.rgb;
            float3 bg, prev;
            if (age == 0) {
                bg = surround(current, int2(p), roi);
                prev = bg;
            } else {
                History h = history[i];
                prev = float3(h.previous.rgb) / 255.0f;
                bg = float3(h.background.rgb) / 255.0f;
                if (p.x >= params[12] && p.x < params[14] && p.y >= params[13] && p.y < params[15]) {
                    patch.write(float4(prev, 1.0f), p);
                }
            }
            float change = delta(now,prev);
            float deviation = delta(now,bg);
            energy += float2(change,deviation);
            // Avoid writing eight bytes per pixel back to unified memory when
            // the previous sample and the learned background have converged.
            if (age != 0 && change < 0.001f && deviation < 0.004f) continue;
            float gain = deviation - delta(prev,bg);
            removed += (change > 0.045f && gain < -0.025f);
            bool active = sample.a > 0.5f && change > 0.045f && gain > 0.025f;
            if (active) {
                // Reject isolated strokes unless supported by a compact interior.
                int2 q = int2(p), lo = roi.xy, hi = roi.zw-1;
                int agree = 0;
                for (int k = 0; k < 4; ++k) {
                    int2 step = (k & 1) ? int2(2,0) : int2(0,2);
                    int2 near = clamp(q + (k < 2 ? step : -step), lo, hi);
                    agree += delta(current.read(uint2(near)).rgb,now) < 0.075f;
                }
                active = agree >= 3;
            }
            if (active) {
                float w = sqrt(change * gain);
                if (age == 0) colorSum += now * w;
                moment += float3(1.0f,float2(local)+0.5f) * w;
                mask[row] = 1u << lane;
            }
            // Fast convergence on static detail, slow assimilation of a new object.
            float rate = age == 0 ? 0.0f : (age < 10 ? 0.32f : 0.06f);
            bool held = p.x >= params[8] && p.x < params[10] && p.y >= params[9] && p.y < params[11];
            if (active || held || gain < -0.025f) rate = 0.0f;
            float3 learned = mix(bg, now, rate);
            history[i] = History{uchar4(round(sample*255.0f)),
                                 uchar4(uchar3(round(learned*255.0f)),255)};
        }
        mask = simd_or(mask);
        moment = simd_sum(moment);
        energy = simd_sum(energy);
        if (age == 0) colorSum = simd_sum(colorSum);
        removed = simd_sum(removed);
        if (lane == 0) {
            uint detail = removed;
            if (age == 0 && moment.x > 0) {
                uint3 bin = uint3(round(colorSum * (15.0f / moment.x)));
                detail = bin.r | (bin.g << 4) | (bin.b << 8);
            }
            tiles[index] = Tile{mask.x,mask.y,moment.x,moment.y,moment.z,energy.x,energy.y,detail};
        }
    }

    // One lane per legal displacement. Include a border in the template to
    // constrain translation even when its interior is completely uniform.
    kernel void track_template_kernel(
        texture2d<float, access::read> image [[texture(0)]],
        texture2d<float, access::read> reference [[texture(1)]],
        device float *scores [[buffer(0)]],
        constant uint *params [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= params[6] || gid.y >= params[7]) return;
        uint2 origin = uint2(params[0],params[1]);
        uint2 extent = uint2(params[2],params[3]);
        uint2 candidate = uint2(params[4],params[5]) + gid;
        uint2 step = (extent+19)/20;
        float3 sad = 0;
        uint n = 0;
        for (uint y = 0; y < extent.y; y += step.y) {
            for (uint x = 0; x < extent.x; x += step.x) {
                uint2 p = uint2(x,y);
                sad += abs(reference.read(origin+p).rgb - image.read(candidate+p).rgb);
                ++n;
            }
        }
        // Include exact template edges so the coarse grid cannot alias a
        // one-pixel translation of a flat, rectangular control.
        for (uint k = 0; k < 4; ++k) {
            uint x = min(extent.x-1, uint(max(int(params[8+k/2]) + int(k%2) - 1, 0)));
            uint y = min(extent.y-1, uint(max(int(params[10+k/2]) + int(k%2) - 1, 0)));
            for (uint j = 0; j < extent.y; j += step.y) {
                uint2 p = uint2(x,j);
                sad += abs(reference.read(origin+p).rgb - image.read(candidate+p).rgb);
                ++n;
            }
            for (uint j = 0; j < extent.x; j += step.x) {
                uint2 p = uint2(j,y);
                sad += abs(reference.read(origin+p).rgb - image.read(candidate+p).rgb);
                ++n;
            }
        }
        scores[gid.y*params[6]+gid.x] = (sad.r+sad.g+sad.b)/(3.0f*float(n));
    }
    """#
}
