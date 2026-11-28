//! Split points and local-payload sizes for b-tree pages.
//!
//! Pure helpers over borrowed slices; no allocation and no failures.

const std = @import("std");

/// Chooses a count-based split index for `itemCount` items.
pub fn splitPoint(itemCount: usize, pageCapacity: usize) usize {
    if (itemCount == 0) return 0;
    if (pageCapacity == 0) return 0;
    const midpoint = itemCount / 2;
    return if (midpoint == 0) 1 else if (midpoint >= pageCapacity) pageCapacity - 1 else midpoint;
}

/// Chooses a byte-based split index so the left side reaches `targetLimit`.
pub fn splitPointByBytes(cellSizes: []const usize, targetLimit: usize) usize {
    if (cellSizes.len == 0) return 0;
    var accumulated: usize = 0;
    for (cellSizes, 0..) |size, index| {
        accumulated += size + 2;
        if (accumulated >= targetLimit and index > 0) {
            return index;
        }
    }
    return if (cellSizes.len > 1) cellSizes.len / 2 else 0;
}

/// Maximum payload bytes kept on a leaf page (`pageSize - 35`, else 0).
pub fn maxLocalPayload(pageSize: usize) usize {
    if (pageSize < 35) return 0;
    return pageSize - 35;
}

/// Minimum local payload for overflowed cells, else 0.
pub fn minLocalPayload(pageSize: usize) usize {
    if (pageSize < 12) return 0;
    return ((pageSize - 12) * 32 / 255) - 23;
}

/// Local byte count for `payloadSize` on `pageSize` pages.
pub fn localPayloadSize(payloadSize: usize, pageSize: usize) usize {
    const maxLocal = maxLocalPayload(pageSize);
    if (payloadSize <= maxLocal) return payloadSize;
    const minLocal = minLocalPayload(pageSize);
    const usableMinus4 = if (pageSize > 4) pageSize - 4 else 1;
    const surplus = minLocal + (payloadSize - minLocal) % usableMinus4;
    return if (surplus <= maxLocal) surplus else minLocal;
}
