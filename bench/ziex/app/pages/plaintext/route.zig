const zx = @import("zx");

pub fn GET(route: zx.Route) !void {
    route.response.text("Hello, World!");
}
