import Foundation

// Matches Tile in PerceptionShaders on little-endian Apple silicon.
struct VisualTile {
    var mask: UInt64
    var weight, momentX, momentY, change, deviation: Float
    var detail: UInt32
}

struct TileComponents {
    private var visited = [UInt8]()
    private var stack = [Int]()

    mutating func extract(_ map: UnsafePointer<VisualTile>, columns: Int, rows: Int,
                          roi: CGRect, bootstrap: Bool, previous: VisualTarget?) -> (VisualTarget?, Bool, Bool) {
        let count = columns * rows
        if visited.count != count { visited = .init(repeating: 0, count: count) }
        else { visited.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }

        var best: VisualTarget?
        var spatial = [(target: VisualTarget, color: UInt32)]()
        var frequency = [UInt32: Int]()
        for seed in 0..<count where map[seed].mask != 0 && visited[seed] == 0 {
            stack.removeAll(keepingCapacity: true)
            stack.append(seed)
            visited[seed] = 1
            var component = Component()
            var head = 0
            while head < stack.count {
                let index = stack[head]
                head += 1
                let x = index % columns, y = index / columns
                component.add(map[index], x: x * 8, y: y * 8)
                for j in max(0, y-1)...min(rows-1, y+1) {
                    for i in max(0, x-1)...min(columns-1, x+1) {
                        let neighbor = j * columns + i
                        if visited[neighbor] == 0 && map[neighbor].mask != 0,
                           touches(map[index].mask, map[neighbor].mask, dx: i-x, dy: j-y),
                           !bootstrap || similar(map[index].detail, map[neighbor].detail) {
                            visited[neighbor] = 1
                            stack.append(neighbor)
                        }
                    }
                }
            }
            guard let score = component.score(roi: roi), bootstrap || score > (best?.score ?? 0) else { continue }
            let center = component.centroid
            let click = nearestPixel(to: center, map: map, columns: columns)
            let target = VisualTarget(bounds: component.bounds, centroid: center, clickPoint: click,
                                      pixelCount: component.pixels, score: score)
            if bootstrap {
                let color = component.dominantTile
                spatial.append((target, color))
                frequency[color, default: 0] += 1
            } else {
                best = target
            }
        }

        // On the first image, prefer a unique object over repeated controls
        // and decorations. No hue is given priority.
        for (item, color) in spatial {
            let score = item.score / sqrt(Double(frequency[color, default: 1]))
            if score > (best?.score ?? 0) {
                best = VisualTarget(bounds: item.bounds, centroid: item.centroid, clickPoint: item.clickPoint,
                                    pixelCount: item.pixelCount, score: score)
            }
        }

        // Absence of *change* doesn't mean an object disappeared. Require a
        // substantial return to the learned background in its previous footprint.
        guard let previous, roi.contains(previous.bounds) else { return (best, false, false) }
        let box = previous.bounds
        var removed = 0
        for y in (Int(box.minY)/8)...((Int(box.maxY)-1)/8) {
            for x in (Int(box.minX)/8)...((Int(box.maxX)-1)/8) {
                removed += Int(map[y * columns + x].detail)
            }
        }
        return (best, removed * 2 >= previous.pixelCount, removed >= 8)
    }

    private func similar(_ a: UInt32, _ b: UInt32) -> Bool {
        for shift in [0, 4, 8] {
            if abs(Int((a >> shift) & 15) - Int((b >> shift) & 15)) > 3 { return false }
        }
        return true
    }

    // Require foreground contact across tile boundaries. Merely adjacent
    // nonempty tiles can contain unrelated pixels almost 16 pixels apart.
    private func touches(_ from: UInt64, _ to: UInt64, dx: Int, dy: Int) -> Bool {
        if dy == 0 {
            let left = (dx > 0 ? from : to) & 0x8080808080808080
            let right = ((dx > 0 ? to : from) & 0x0101010101010101) << 7
            return (left | (left << 8) | (left >> 8)) & right != 0
        }
        let top = (dy > 0 ? from : to) >> 56
        let bottom = (dy > 0 ? to : from) & 0xff
        if dx == 0 { return (top | (top << 1) | (top >> 1)) & bottom != 0 }
        if dx == dy { return (top & 0x80) != 0 && (bottom & 1) != 0 }
        return (top & 1) != 0 && (bottom & 0x80) != 0
    }

    private func nearestPixel(to center: CGPoint, map: UnsafePointer<VisualTile>, columns: Int) -> CGPoint {
        let x = Int(center.x), y = Int(center.y)
        let index = (y/8) * columns + x/8
        if map[index].mask & (1 << ((y%8)*8 + x%8)) != 0, stack.contains(index) { return center }
        var point = center, distance = CGFloat.infinity
        for i in stack {
            var mask = map[i].mask
            let ox = (i % columns) * 8, oy = (i / columns) * 8
            while mask != 0 {
                let bit = mask.trailingZeroBitCount
                mask &= mask - 1
                let p = CGPoint(x: CGFloat(ox + bit % 8) + 0.5, y: CGFloat(oy + bit / 8) + 0.5)
                let dx = p.x - center.x, dy = p.y - center.y
                if dx*dx + dy*dy < distance { distance = dx*dx + dy*dy; point = p }
            }
        }
        return point
    }
}

private struct Component {
    var pixels = 0
    var dominantTile: UInt32 = 0
    private var maxWeight: Float = 0
    var weight = 0.0, mx = 0.0, my = 0.0
    var minX = Int.max, minY = Int.max, maxX = 0, maxY = 0

    mutating func add(_ tile: VisualTile, x: Int, y: Int) {
        if tile.weight > maxWeight {
            maxWeight = tile.weight
            dominantTile = tile.detail
        }
        pixels += tile.mask.nonzeroBitCount
        weight += Double(tile.weight)
        mx += Double(tile.momentX) + Double(x) * Double(tile.weight)
        my += Double(tile.momentY) + Double(y) * Double(tile.weight)
        // Collapse rows to one byte for precise horizontal bounds.
        var cols = tile.mask | (tile.mask >> 32)
        cols |= cols >> 16
        cols |= cols >> 8
        let bits = UInt8(truncatingIfNeeded: cols)
        minX = min(minX, x + bits.trailingZeroBitCount)
        maxX = max(maxX, x + 8 - bits.leadingZeroBitCount)
        minY = min(minY, y + tile.mask.trailingZeroBitCount / 8)
        maxY = max(maxY, y + 8 - tile.mask.leadingZeroBitCount / 8)
    }

    var bounds: CGRect { CGRect(x: minX, y: minY, width: maxX-minX, height: maxY-minY) }
    var centroid: CGPoint { CGPoint(x: mx / weight, y: my / weight) }

    func score(roi: CGRect) -> Double? {
        guard pixels >= 16, weight > 0 else { return nil }
        let w = Double(maxX-minX), h = Double(maxY-minY)
        let area = w*h, fill = Double(pixels)/area
        let compactness = min(w,h)/max(w,h)
        guard fill >= 0.14, compactness >= 0.10, area < roi.width*roi.height*0.55 else { return nil }
        // Smooth size preference, with no assumptions about absolute target size.
        let support = sqrt(Double(pixels)) * min(1, Double(pixels)/80)
        let scale = max(25_000, 0.025 * roi.width * roi.height)
        let penalty = 1 + area / scale
        return support * sqrt(weight / Double(pixels)) * fill * sqrt(compactness) / penalty
    }
}
