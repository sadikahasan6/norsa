pub fn GET(ctx: zx.RouteContext) !void {
    const raw = ctx.request.query.get("n") orelse "0";
    const n = std.fmt.parseInt(i64, raw, 10) catch 0;
    const body = try std.fmt.allocPrint(ctx.arena, "{{\"n\":{d},\"value\":{d}}}", .{ n, n * n });
    ctx.response.setContentType(.@"application/octet-stream");
    ctx.response.headers.set("Content-Type", "application/octet-stream");
    ctx.response.headers.set("Cache-Control", "public, max-age=86400");
    ctx.response.headers.set("X-Content-Type-Options", "nosniff");
    ctx.response.text(body);
}

const zx = @import("zx");
const std = @import("std");
