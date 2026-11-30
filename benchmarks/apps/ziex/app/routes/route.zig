pub fn GET(ctx: zx.RouteContext) !void {
    ctx.response.setContentType(.@"text/html");
    ctx.response.headers.set("Content-Type", "text/html; charset=utf-8");
    ctx.response.headers.set("Cache-Control", "no-cache");
    ctx.response.headers.set("X-Content-Type-Options", "nosniff");
    ctx.response.text(index_html);
}

const index_html = @embedFile("../../fixtures/index.html");
const zx = @import("zx");
