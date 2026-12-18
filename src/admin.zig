//! `ns init admin`: scaffolds a CRUD admin panel from the project's database.
//!
//! Every user table gets ordinary Norsa pages under `src/pages/+admin/`
//! (protected by the folder convention, styled with norsa-components):
//!
//!   +admin/page.nsn              overview with one card per table
//!   +admin/<table>/page.nsn      list: search, pagination, delete, links
//!   +admin/<table>/[id]/page.nsn  edit one row, or create with id `new`
//!
//! The generated SQL is written literally into the pages, so the statement
//! allowlist accepts it, and every value travels as a parameter. Pages are
//! plain `.nsn` files: edit or delete them freely.

const std = @import("std");
const db = @import("db.zig");

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

pub const Column = struct {
    name: []const u8,
    type_name: []const u8,
    primary_key: bool = false,
    not_null: bool = false,
    auto_increment: bool = false,

    fn kind(self: Column) enum { integer, real, bool, text } {
        const upper = self.type_name;
        if (containsIgnoreCase(upper, "BOOL")) return .bool;
        if (containsIgnoreCase(upper, "INT")) return .integer;
        if (containsIgnoreCase(upper, "REAL") or
            containsIgnoreCase(upper, "FLOA") or
            containsIgnoreCase(upper, "DOUB") or
            containsIgnoreCase(upper, "NUMERIC") or
            containsIgnoreCase(upper, "DECIMAL")) return .real;
        return .text;
    }
};

pub const Table = struct {
    name: []const u8,
    columns: []Column,

    fn primaryKey(self: Table) ?Column {
        for (self.columns) |column| {
            if (column.primary_key) return column;
        }
        return null;
    }
};

/// Tables the admin panel skips: engine internals and Norsa's own.
fn skipped(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "sqlite_") or
        std.mem.startsWith(u8, name, "norsa_") or
        std.mem.eql(u8, name, "pg_catalog") or
        std.mem.startsWith(u8, name, "_prisma");
}

/// Reads the project's tables and columns from the configured database.
pub fn readSchema(io: std.Io, allocator: std.mem.Allocator) ![]Table {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tables: std.ArrayListUnmanaged(Table) = .empty;
    errdefer tables.deinit(allocator);

    if (db.engine == .sqlite) {
        const names = try db.pgQuery(io, arena, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name", &.{});
        for (names.rows) |row| {
            const name = switch (row[0]) {
                .text => |text| text,
                else => continue,
            };
            if (skipped(name)) continue;
            const pragma = try std.fmt.allocPrint(arena, "PRAGMA table_info('{s}')", .{name});
            const info = try db.pgQuery(io, arena, pragma, &.{});
            var columns: std.ArrayListUnmanaged(Column) = .empty;
            for (info.rows) |column_row| {
                const column_name = switch (column_row[1]) {
                    .text => |text| text,
                    else => continue,
                };
                const type_name = switch (column_row[2]) {
                    .text => |text| text,
                    else => "",
                };
                const not_null = switch (column_row[3]) {
                    .integer => |value| value != 0,
                    else => false,
                };
                const primary_key = switch (column_row[5]) {
                    .integer => |value| value != 0,
                    else => false,
                };
                try columns.append(allocator, .{
                    .name = try allocator.dupe(u8, column_name),
                    .type_name = try allocator.dupe(u8, type_name),
                    .primary_key = primary_key,
                    .not_null = not_null,
                    // SQLite: INTEGER PRIMARY KEY is the rowid alias.
                    .auto_increment = primary_key and containsIgnoreCase(type_name, "INT"),
                });
            }
            try tables.append(allocator, .{ .name = try allocator.dupe(u8, name), .columns = try columns.toOwnedSlice(allocator) });
        }
    } else {
        const names = try db.pgQuery(io, arena, "SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename", &.{});
        for (names.rows) |row| {
            const name = switch (row[0]) {
                .text => |text| text,
                else => continue,
            };
            if (skipped(name)) continue;
            const params = [_]std.json.Value{.{ .string = name }};
            const info = try db.pgQuery(io, arena, "SELECT c.column_name, c.data_type, c.is_nullable, " ++
                "EXISTS (SELECT 1 FROM information_schema.table_constraints tc JOIN information_schema.key_column_usage kcu " ++
                "ON tc.constraint_name = kcu.constraint_name WHERE tc.table_name = c.table_name AND kcu.column_name = c.column_name AND tc.constraint_type = 'PRIMARY KEY'), " ++
                "c.column_default IS NOT NULL " ++
                "FROM information_schema.columns c WHERE c.table_name = $1 ORDER BY c.ordinal_position", &params);
            var columns: std.ArrayListUnmanaged(Column) = .empty;
            for (info.rows) |column_row| {
                const column_name = switch (column_row[0]) {
                    .text => |text| text,
                    else => continue,
                };
                const type_name = switch (column_row[1]) {
                    .text => |text| text,
                    else => "",
                };
                const nullable = switch (column_row[2]) {
                    .text => |text| std.mem.eql(u8, text, "YES"),
                    else => true,
                };
                const primary_key = switch (column_row[3]) {
                    .boolean => |value| value,
                    .integer => |value| value != 0,
                    else => false,
                };
                const has_default = switch (column_row[4]) {
                    .boolean => |value| value,
                    else => false,
                };
                try columns.append(allocator, .{
                    .name = try allocator.dupe(u8, column_name),
                    .type_name = try allocator.dupe(u8, type_name),
                    .primary_key = primary_key,
                    .not_null = !nullable,
                    .auto_increment = primary_key and has_default,
                });
            }
            try tables.append(allocator, .{ .name = try allocator.dupe(u8, name), .columns = try columns.toOwnedSlice(allocator) });
        }
    }
    return tables.toOwnedSlice(allocator);
}

pub fn freeSchema(allocator: std.mem.Allocator, tables: []Table) void {
    for (tables) |table| {
        allocator.free(table.name);
        for (table.columns) |column| {
            allocator.free(column.name);
            allocator.free(column.type_name);
        }
        allocator.free(table.columns);
    }
    allocator.free(tables);
}

fn label(column: Column) []const u8 {
    return column.name;
}

fn inputType(column: Column) []const u8 {
    return switch (column.kind()) {
        .integer, .real => "number",
        .bool => "checkbox",
        else => "text",
    };
}

fn writableColumns(table: Table) []Column {
    var count: usize = 0;
    for (table.columns) |column| {
        if (column.primary_key and column.auto_increment) continue;
        count += 1;
    }
    const out = std.heap.page_allocator.alloc(Column, count) catch return &.{};
    var index: usize = 0;
    for (table.columns) |column| {
        if (column.primary_key and column.auto_increment) continue;
        out[index] = column;
        index += 1;
    }
    return out;
}

/// Writes the whole panel under src/pages/+admin/.
pub fn generate(init: std.process.Init, tables: []const Table) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const cwd = std.Io.Dir.cwd();

    cwd.createDirPath(io, "src/pages/+admin") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    try writeFile(io, allocator, cwd, "src/pages/+admin/page.nsn", try overview(allocator, tables));
    try writeFile(io, allocator, cwd, "src/pages/+admin/layout.nsn", try layoutPage(allocator, tables));
    for (tables) |table| {
        const directory = try std.fmt.allocPrint(allocator, "src/pages/+admin/{s}", .{table.name});
        defer allocator.free(directory);
        try cwd.createDirPath(io, directory);

        const list_path = try std.fmt.allocPrint(allocator, "{s}/page.nsn", .{directory});
        defer allocator.free(list_path);
        try writeFile(io, allocator, cwd, list_path, try listPage(allocator, table));

        const edit_dir = try std.fmt.allocPrint(allocator, "{s}/[slug]", .{directory});
        defer allocator.free(edit_dir);
        try cwd.createDirPath(io, edit_dir);
        const edit_path = try std.fmt.allocPrint(allocator, "{s}/page.nsn", .{edit_dir});
        defer allocator.free(edit_path);
        try writeFile(io, allocator, cwd, edit_path, try editPage(allocator, table));
    }
}

fn writeFile(io: std.Io, allocator: std.mem.Allocator, cwd: std.Io.Dir, path: []const u8, contents: []u8) !void {
    defer allocator.free(contents);
    try cwd.writeFile(io, .{ .sub_path = path, .data = contents });
}

fn capitalize(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, text);
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

fn overview(allocator: std.mem.Allocator, tables: []const Table) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\<norsa:script>
        \\
    );
    for (tables) |table| {
        try out.print(allocator, "    let count_{s} = Number((query(\"SELECT COUNT(*) AS n FROM {s}\").rows[0] || {{}}).n || 0);\n", .{ table.name, table.name });
    }
    try out.appendSlice(allocator,
        \\</norsa:script>
        \\
        \\<div>
        \\  <h1 class="text-2xl font-bold tracking-tight">Overview</h1>
        \\  <p class="mt-1 text-sm text-slate-600 dark:text-slate-400">Every table in the project database. Generated by <code class="font-mono">ns init admin</code>.</p>
        \\</div>
        \\
        \\<div class="mt-6 grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
        \\
    );
    for (tables) |table| {
        const title = try capitalize(allocator, table.name);
        defer allocator.free(title);
        try out.print(allocator,
            \\  <Card>
            \\    <CardHeader>
            \\      <CardTitle>{s}</CardTitle>
            \\      <CardDescription>{d} columns</CardDescription>
            \\    </CardHeader>
            \\    <CardContent>
            \\      <p class="text-2xl font-semibold tracking-tight">{{count_{s}}}</p>
            \\      <p class="text-xs text-slate-500 dark:text-slate-400">rows</p>
            \\      <Button href="/admin/{s}" variant="outline" className="mt-4">Open</Button>
            \\    </CardContent>
            \\  </Card>
            \\
        , .{ title, table.columns.len, table.name, table.name });
    }
    try out.appendSlice(allocator, "</div>\n");
    return out.toOwnedSlice(allocator);
}

fn listPage(allocator: std.mem.Allocator, table: Table) ![]u8 {
    const pk = table.primaryKey();
    const pk_name = if (pk) |column| column.name else "rowid";
    const title = try capitalize(allocator, table.name);
    defer allocator.free(title);

    // Columns shown in the list: the first six keep the table readable.
    const shown = table.columns[0..@min(table.columns.len, 6)];

    var select_cols: std.ArrayList(u8) = .empty;
    defer select_cols.deinit(allocator);
    for (shown, 0..) |column, index| {
        if (index > 0) try select_cols.appendSlice(allocator, ", ");
        try select_cols.appendSlice(allocator, column.name);
    }

    var head_cells: std.ArrayList(u8) = .empty;
    defer head_cells.deinit(allocator);
    for (shown) |column| {
        try head_cells.print(allocator, "<span class=\"min-w-0 flex-1 truncate\">{s}</span>", .{label(column)});
    }

    var body_cells: std.ArrayList(u8) = .empty;
    defer body_cells.deinit(allocator);
    for (shown) |column| {
        try body_cells.print(allocator, "<span class=\"min-w-0 flex-1 truncate font-mono text-xs\">{{row.{s}}}</span>", .{column.name});
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator,
        \\<norsa:script>
        \\    let rows = [];
        \\    let search = "";
        \\    let offset = 0;
        \\    let pageSize = 25;
        \\
        \\    fn load() {{
        \\        rows = query("SELECT {s} FROM {s} WHERE CAST({s} AS TEXT) LIKE $1 ORDER BY {s} DESC LIMIT $2 OFFSET $3", ["%" + search + "%", pageSize, offset]).rows;
        \\    }}
        \\
        \\    fn onSearch(event) {{ search = event.target.value; }}
        \\    fn applySearch() {{ offset = 0; load(); flush(); }}
        \\    fn nextPage() {{ offset = offset + pageSize; load(); flush(); }}
        \\    fn prevPage() {{ offset = offset > pageSize ? offset - pageSize : 0; load(); flush(); }}
        \\
        \\    fn removeRow(event) {{
        \\        const id = event.target.closest("[data-id]").getAttribute("data-id");
        \\        query("DELETE FROM {s} WHERE {s} = $1", [id]);
        \\        load();
        \\        flush();
        \\    }}
        \\
        \\    load();
        \\</norsa:script>
        \\
        \\<div class="flex flex-wrap items-end justify-between gap-3">
        \\  <div>
        \\    <h1 class="text-2xl font-bold tracking-tight">{s}</h1>
        \\    <p class="mt-1 text-sm text-slate-600 dark:text-slate-400">Rows from <code class="font-mono">{s}</code>.</p>
        \\  </div>
        \\  <Button href="/admin/{s}/new">New {s}</Button>
        \\</div>
        \\
        \\<div class="mt-6 flex flex-wrap items-center gap-2">
        \\  <Input placeholder="Search…" oninput={{onSearch}} className="max-w-xs" />
        \\  <Button variant="outline" onclick={{applySearch}}>Search</Button>
        \\</div>
        \\
        \\<Card className="mt-4 overflow-hidden">
        \\  <div class="hidden items-center gap-4 border-b border-slate-200 bg-slate-50 px-4 py-2 text-xs font-medium uppercase tracking-wider text-slate-500 sm:flex dark:border-slate-800 dark:bg-slate-900 dark:text-slate-400">
        \\    {s}<span class="w-36 shrink-0 text-right">Actions</span>
        \\  </div>
        \\  <div class="divide-y divide-slate-200 dark:divide-slate-800">
        \\    {{#each rows as row}}
        \\    <div class="flex flex-wrap items-center gap-4 px-4 py-3 hover:bg-slate-50 dark:hover:bg-slate-900" data-id={{row.{s}}}>
        \\      {s}
        \\      <span class="flex w-36 shrink-0 justify-end gap-2">
        \\        <Button variant="outline" size="sm" href={{"/admin/{s}/" + row.{s}}}>Edit</Button>
        \\        <Button variant="destructive" size="sm" onclick={{removeRow}}>Delete</Button>
        \\      </span>
        \\    </div>
        \\    {{/each}}
        \\  </div>
        \\  {{#if rows.length === 0}}
        \\  <div class="px-4 py-10 text-center text-sm text-slate-500 dark:text-slate-400">No rows. <a href="/admin/{s}/new" class="font-medium underline underline-offset-4">Create the first one</a>.</div>
        \\  {{/if}}
        \\</Card>
        \\
        \\<div class="mt-4 flex items-center justify-between text-sm text-slate-500 dark:text-slate-400">
        \\  <span>Showing {{offset + 1}}–{{offset + rows.length}}</span>
        \\  <div class="flex gap-2">
        \\    <Button variant="outline" onclick={{prevPage}}>Previous</Button>
        \\    <Button variant="outline" onclick={{nextPage}}>Next</Button>
        \\  </div>
        \\</div>
        \\
    , .{
        select_cols.items, table.name, pk_name,          pk_name,
        table.name,        pk_name,    title,            table.name,
        table.name,        title,      head_cells.items, pk_name,
        body_cells.items,  table.name, pk_name,          table.name,
    });
    return out.toOwnedSlice(allocator);
}

fn editPage(allocator: std.mem.Allocator, table: Table) ![]u8 {
    const pk = table.primaryKey();
    const pk_name = if (pk) |column| column.name else "rowid";
    const title = try capitalize(allocator, table.name);
    defer allocator.free(title);
    const writable = writableColumns(table);
    defer if (writable.len > 0) std.heap.page_allocator.free(writable);

    var select_cols: std.ArrayList(u8) = .empty;
    defer select_cols.deinit(allocator);
    for (table.columns, 0..) |column, index| {
        if (index > 0) try select_cols.appendSlice(allocator, ", ");
        try select_cols.appendSlice(allocator, column.name);
    }
    const id_value: []const u8 = if (pk) |column| switch (column.kind()) {
        .integer, .real => "Number(recordId)",
        else => "recordId",
    } else "recordId";

    var placeholders: std.ArrayList(u8) = .empty;
    defer placeholders.deinit(allocator);
    var set_clause: std.ArrayList(u8) = .empty;
    defer set_clause.deinit(allocator);
    var insert_cols: std.ArrayList(u8) = .empty;
    defer insert_cols.deinit(allocator);
    var form_fields: std.ArrayList(u8) = .empty;
    defer form_fields.deinit(allocator);
    var reads: std.ArrayList(u8) = .empty;
    defer reads.deinit(allocator);

    for (writable, 0..) |column, index| {
        const param = index + 1;
        if (index > 0) {
            try placeholders.appendSlice(allocator, ", ");
            try set_clause.appendSlice(allocator, ", ");
            try insert_cols.appendSlice(allocator, ", ");
        }
        try placeholders.print(allocator, "${d}", .{param});
        try set_clause.print(allocator, "{s} = ${d}", .{ column.name, param });
        try insert_cols.appendSlice(allocator, column.name);

        const read_expr = switch (column.kind()) {
            .bool => try std.fmt.allocPrint(allocator, "{s}.checked", .{column.name}),
            .integer, .real => try std.fmt.allocPrint(allocator, "Number({s}.value)", .{column.name}),
            else => try std.fmt.allocPrint(allocator, "String({s}.value)", .{column.name}),
        };
        defer allocator.free(read_expr);
        const read_default = switch (column.kind()) {
            .bool => "false",
            .integer, .real => "0",
            else => "\"\"",
        };
        try reads.print(allocator,
            \\        const {s} = document.getElementById("f-{s}");
            \\        const {s}Value = {s} ? ({s}) : ({s});
            \\
        , .{ column.name, column.name, column.name, column.name, read_expr, read_default });

        try form_fields.print(allocator,
            \\      <div class="mt-5">
            \\        <label class="text-sm font-medium" for="f-{s}">{s}</label>
            \\        <Input id="f-{s}" type="{s}" value={{row ? row.{s} : ""}} className="mt-1.5" />
            \\      </div>
            \\
        , .{ column.name, label(column), column.name, inputType(column), column.name });
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator,
        \\<norsa:head>
        \\    <title>Edit {s} — Admin</title>
        \\</norsa:head>
        \\
        \\<norsa:script>
        \\    let recordId = (page.url || "").split("?")[0].split("/").filter(function (part) {{ return part.length > 0; }}).pop() || "new";
        \\    let row = recordId === "new" ? null : (query("SELECT {s} FROM {s} WHERE {s} = $1", [{s}]).rows[0] || null);
        \\
        \\    fn save() {{
        \\{s}
        \\        if (recordId === "new") {{
        \\            query("INSERT INTO {s} ({s}) VALUES ({s})", [{s}]);
        \\        }} else {{
        \\            query("UPDATE {s} SET {s} WHERE {s} = ${d}", [{s}, {s}]);
        \\        }}
        \\        goto("/admin/{s}");
        \\    }}
        \\
        \\    fn remove() {{
        \\        query("DELETE FROM {s} WHERE {s} = $1", [{s}]);
        \\        goto("/admin/{s}");
        \\    }}
        \\</norsa:script>
        \\
        \\<div class="max-w-2xl">
        \\  <h1 class="text-2xl font-bold tracking-tight">{{recordId === "new" ? "New {s}" : "Edit {s} #" + recordId}}</h1>
        \\  <p class="mt-1 text-sm text-slate-600 dark:text-slate-400">Changes are written with parameterized SQL.</p>
        \\
        \\  <Card class="mt-6">
        \\    <CardContent>
        \\{s}
        \\      <Separator class="my-6" />
        \\      <div class="flex flex-wrap gap-2">
        \\        <Button onclick={{save}}>Save</Button>
        \\        <Button variant="outline" href="/admin/{s}">Cancel</Button>
        \\        {{#if recordId !== "new"}}
        \\        <Button variant="destructive" onclick={{remove}}>Delete</Button>
        \\        {{/if}}
        \\      </div>
        \\    </CardContent>
        \\  </Card>
        \\</div>
        \\
    , .{
        title,
        select_cols.items,
        table.name,
        pk_name,
        id_value,
        reads.items,
        table.name,
        insert_cols.items,
        placeholders.items,
        try paramNames(allocator, writable),
        table.name,
        set_clause.items,
        pk_name,
        writable.len + 1,
        try paramNames(allocator, writable),
        id_value,
        table.name,
        table.name,
        pk_name,
        id_value,
        table.name,
        title,
        title,
        form_fields.items,
        table.name,
    });
    return out.toOwnedSlice(allocator);
}

/// The shell around every admin page: header, table navigation, content.
fn layoutPage(allocator: std.mem.Allocator, tables: []const Table) ![]u8 {
    var nav: std.ArrayList(u8) = .empty;
    defer nav.deinit(allocator);
    for (tables) |table| {
        const title = try capitalize(allocator, table.name);
        defer allocator.free(title);
        try nav.print(allocator,
            \\      <a href="/admin/{s}" class="rounded-md px-2.5 py-1.5 text-slate-600 transition-colors hover:bg-slate-100 hover:text-slate-900 dark:text-slate-400 dark:hover:bg-slate-800 dark:hover:text-white">{s}</a>
            \\
        , .{ table.name, title });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator,
        \\<div class="min-h-screen bg-slate-50 dark:bg-slate-950">
        \\  <header class="border-b border-slate-200 bg-white dark:border-slate-800 dark:bg-slate-900">
        \\    <div class="mx-auto flex max-w-6xl flex-wrap items-center gap-x-4 gap-y-2 px-6 py-3">
        \\      <a href="/admin" class="text-sm font-semibold tracking-tight text-slate-900 dark:text-white">Norsa Admin</a>
        \\      <nav class="flex flex-wrap items-center gap-1 text-sm">
        \\        <a href="/admin" class="rounded-md px-2.5 py-1.5 text-slate-600 transition-colors hover:bg-slate-100 hover:text-slate-900 dark:text-slate-400 dark:hover:bg-slate-800 dark:hover:text-white">Overview</a>
        \\{s}      </nav>
        \\    </div>
        \\  </header>
        \\  <main class="mx-auto max-w-6xl px-6 py-8">
        \\    <slot />
        \\  </main>
        \\</div>
        \\
    , .{nav.items});
    return out.toOwnedSlice(allocator);
}

/// `a, b, c` for the generated parameter array.
fn paramNames(allocator: std.mem.Allocator, columns: []const Column) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (columns, 0..) |column, index| {
        if (index > 0) try out.appendSlice(allocator, ", ");
        try out.print(allocator, "{s}Value", .{column.name});
    }
    return out.toOwnedSlice(allocator);
}
