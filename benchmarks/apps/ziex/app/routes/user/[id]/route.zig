pub fn GET(ctx: zx.RouteContext) !void {
    const id = ctx.request.params.get("id") orelse "";
    const body = try std.mem.replaceOwned(u8, ctx.arena, user_html, "123", id);
    ctx.response.setContentType(.@"text/html");
    ctx.response.headers.set("Content-Type", "text/html; charset=utf-8");
    ctx.response.headers.set("Cache-Control", "no-store");
    ctx.response.headers.set("X-Content-Type-Options", "nosniff");
    ctx.response.text(body);
}

const user_html = @embedFile("../../../../fixtures/user-123.html");
const zx = @import("zx");
const std = @import("std");
