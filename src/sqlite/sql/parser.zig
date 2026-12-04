//! SQL parser: tokens -> owned statements.

const std = @import("std");
const Token = @import("token.zig").Token;
const Tag = @import("token.zig").Tag;
const lexer = @import("lexer.zig");
const limits = @import("limits.zig");
const ast = @import("ast.zig");
const Value = @import("../vm/value.zig").Value;

const common = @import("parser/common.zig");

pub const Error = common.Error;
pub const max_parse_depth = common.max_parse_depth;
const WindowSpec = common.WindowSpec;
const NamedWindowDef = common.NamedWindowDef;
const DeferralClause = common.DeferralClause;
const BoundResult = common.BoundResult;

/// Single-statement recursive-descent parser over a token slice.
pub const Parser = struct {
    /// Allocator for tokens, AST nodes, and retained string copies.
    allocator: std.mem.Allocator,
    /// Original SQL text; AST slices borrow it (must outlive parse+use).
    source: []const u8,
    /// Token stream ending in `.eof`, owned by the parser.
    tokens: []Token,
    /// Cursor into `tokens`.
    index: usize = 0,
    /// Next anonymous `?` parameter number (1-based).
    nextParameter: usize = 1,
    /// Owned string copies + blobs retained until `deinit`.
    allocations: std.ArrayList([]const u8),
    /// Current expression nesting depth (guarded by `max_parse_depth`).
    depth: usize = 0,

    /// Tokenize `sql` and return a parser; caller must call `deinit`.
    /// Fails closed on lexer errors with no parser to clean up.
    pub fn init(allocator: std.mem.Allocator, sql: []const u8) !Parser {
        return .{ .allocator = allocator, .source = sql, .tokens = try lexer.tokenize(allocator, sql), .allocations = .empty };
    }

    /// Release the token slice and every retained `copy()` allocation.
    /// Must be called after the AST has been freed with `ast.deinit`.
    pub fn deinit(self: *Parser) void {
        self.allocator.free(self.tokens);
        for (self.allocations.items) |allocation| self.allocator.free(allocation);
        self.allocations.deinit(self.allocator);
    }

    fn current(self: *Parser) Token {
        return self.tokens[self.index];
    }
    fn advance(self: *Parser) Token {
        const token = self.current();
        self.index += 1;
        return token;
    }
    fn acceptTag(self: *Parser, tag: Tag) bool {
        if (self.current().tag == tag) {
            self.index += 1;
            return true;
        }
        return false;
    }
    fn acceptWord(self: *Parser, expected: []const u8) bool {
        if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, expected)) {
            self.index += 1;
            return true;
        }
        return false;
    }
    fn requireTag(self: *Parser, tag: Tag) !void {
        if (!self.acceptTag(tag)) return Error.UnexpectedToken;
    }
    fn requireWord(self: *Parser, expected: []const u8) !void {
        if (!self.acceptWord(expected)) return Error.UnexpectedToken;
    }
    fn word(self: *Parser) ![]const u8 {
        if (self.current().tag != .word) return Error.UnexpectedToken;
        return self.advance().text;
    }

    fn identifierOrNumber(self: *Parser) ![]const u8 {
        if (self.current().tag != .word and self.current().tag != .number) return Error.UnexpectedToken;
        return self.advance().text;
    }

    fn qualifiedName(self: *Parser) !struct { table: []const u8, column: []const u8 } {
        const first = try self.word();
        if (!self.acceptTag(.dot)) return .{ .table = "", .column = first };
        const second = try self.word();
        if (!self.acceptTag(.dot)) return .{ .table = first, .column = second };
        const third = try self.word();
        const combined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ first, second });
        defer self.allocator.free(combined);
        return .{ .table = try self.copy(combined), .column = third };
    }

    fn tableName(self: *Parser) ![]const u8 {
        const first = try self.word();
        if (!self.acceptTag(.dot)) return first;
        const second = try self.word();
        const combined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ first, second });
        defer self.allocator.free(combined);
        return self.copy(combined);
    }
    /// Retain a string copy owned until `deinit`. Public so the shared
    /// parser support in `parser/common.zig` (AST copies, window-spec
    /// merges) retains through the same allocation list.
    pub fn copy(self: *Parser, bytes: []const u8) ![]const u8 {
        const result = try self.allocator.dupe(u8, bytes);
        try self.allocations.append(self.allocator, result);
        return result;
    }

    /// Copy a `'...'` string literal, collapsing SQLite `''` escapes to `'`.
    /// The lexer preserves the raw interior (e.g. `A''B`); the AST must hold
    /// the unescaped value (`A'B`) so stored data round-trips correctly.
    fn copyStringLiteral(self: *Parser, raw: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, raw, "''") == null) return self.copy(raw);
        var out = try self.allocator.alloc(u8, raw.len);
        errdefer self.allocator.free(out);
        var w: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            out[w] = raw[i];
            w += 1;
            if (raw[i] == '\'' and i + 1 < raw.len and raw[i + 1] == '\'') i += 1;
        }
        const shrunk = try self.allocator.realloc(out, w);
        try self.allocations.append(self.allocator, shrunk);
        return shrunk;
    }

    fn signedPragmaValue(self: *Parser, sign: []const u8, text: []const u8) ![]const u8 {
        const combined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ sign, text });
        defer self.allocator.free(combined);
        return self.copy(combined);
    }

    /// Parse exactly one statement plus optional `;`; reject trailing tokens.
    /// Returns an AST the caller owns (`ast.deinit`); on error nothing leaks.
    pub fn parse(self: *Parser) !ast.Statement {
        var statement: ast.Statement = undefined;
        if (self.acceptWord("pragma")) {
            var pragmaName = try self.word();
            var pragmaSchema: ?[]const u8 = null;
            if (self.acceptTag(.dot)) {
                pragmaSchema = pragmaName;
                pragmaName = try self.word();
            }
            var pragmaValue: ?[]const u8 = null;
            var pragmaArgument: ?[]const u8 = null;
            if (self.acceptTag(.lparen)) {
                const token = self.current();
                if (token.tag != .word and token.tag != .number and token.tag != .string) return Error.UnexpectedToken;
                _ = self.advance();
                if (self.acceptTag(.dot)) {
                    const second = try self.word();
                    const combined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ token.text, second });
                    defer self.allocator.free(combined);
                    pragmaArgument = try self.copy(combined);
                } else {
                    pragmaArgument = if (token.tag == .string) try self.copyStringLiteral(token.text) else token.text;
                }
                try self.requireTag(.rparen);
            } else if (self.acceptTag(.equal)) {
                const token = self.current();
                if (token.tag == .minus or token.tag == .plus) {
                    const sign = self.advance();
                    const inner = self.current();
                    if (inner.tag != .word and inner.tag != .number and inner.tag != .string) return Error.UnexpectedToken;
                    _ = self.advance();
                    pragmaValue = try self.signedPragmaValue(sign.text, inner.text);
                } else {
                    if (token.tag != .word and token.tag != .number and token.tag != .string) return Error.UnexpectedToken;
                    _ = self.advance();
                    pragmaValue = if (token.tag == .string) try self.copyStringLiteral(token.text) else token.text;
                }
            }
            statement = .{ .pragma = .{ .name = pragmaName, .value = pragmaValue, .argument = pragmaArgument, .schema = pragmaSchema } };
        } else if (self.acceptWord("with")) statement = try self.parseWith() else if (self.acceptWord("explain")) {
            if (self.acceptWord("query")) {
                try self.requireWord("plan");
                const start = self.current().position;
                try self.requireWord("select");
                var query = try self.parseSelectOrCompound();
                defer ast.deinit(self.allocator, &query);
                const end = self.current().position;
                statement = .{ .explainQueryPlan = try self.copy(self.source[start..end]) };
            } else {
                const start = self.current().position;
                var inner = try self.parse();
                defer ast.deinit(self.allocator, &inner);
                const end = self.current().position;
                statement = .{ .explain = try self.copy(self.source[start..end]) };
            }
        } else if (self.acceptWord("attach")) {
            _ = self.acceptWord("database");
            const expr = try self.parseExpr();
            try self.requireWord("as");
            const schemaName = try self.word();
            statement = .{ .attach = .{ .expr = expr, .schemaName = schemaName } };
        } else if (self.acceptWord("detach")) {
            _ = self.acceptWord("database");
            const schemaName = try self.word();
            statement = .{ .detach = .{ .schemaName = schemaName } };
        } else if (self.acceptWord("vacuum")) {
            var schemaName: ?[]const u8 = null;
            var intoExpr: ?ast.Expr = null;
            if (self.current().tag == .word and !std.ascii.eqlIgnoreCase(self.current().text, "into") and self.current().tag != .semicolon and self.current().tag != .eof) {
                schemaName = try self.word();
            }
            if (self.acceptWord("into")) {
                intoExpr = try self.parseExpr();
            }
            statement = .{ .vacuum = .{ .schemaName = schemaName, .into = intoExpr } };
        } else if (self.acceptWord("analyze")) {
            var target: ?[]const u8 = null;
            if (self.current().tag == .word) target = try self.tableName();
            statement = .{ .analyze = .{ .target = target } };
        } else if (self.acceptWord("reindex")) {
            var target: ?[]const u8 = null;
            if (self.current().tag == .word) target = try self.tableName();
            statement = .{ .reindex = .{ .target = target } };
        } else if (self.acceptWord("create")) statement = try self.parseCreate() else if (self.acceptWord("drop")) statement = try self.parseDrop() else if (self.acceptWord("alter")) statement = try self.parseAlter() else if (self.acceptWord("insert")) statement = try self.parseInsert() else if (self.acceptWord("select")) statement = try self.parseSelectOrCompound() else if (self.acceptWord("update")) statement = try self.parseUpdate() else if (self.acceptWord("delete")) statement = try self.parseDelete() else if (self.acceptWord("begin")) {
            _ = self.acceptWord("deferred");
            _ = self.acceptWord("immediate");
            _ = self.acceptWord("exclusive");
            statement = .begin;
        } else if (self.acceptWord("start")) {
            try self.requireWord("transaction");
            statement = .begin;
        } else if (self.acceptWord("commit")) statement = .commit else if (self.acceptWord("end")) statement = .commit else if (self.acceptWord("rollback")) {
            if (self.acceptWord("to")) statement = .{ .rollbackTo = try self.word() } else statement = .rollback;
        } else if (self.acceptWord("savepoint")) statement = .{ .savepoint = try self.word() } else if (self.acceptWord("release")) {
            _ = self.acceptWord("savepoint");
            statement = .{ .release = try self.word() };
        } else return Error.InvalidSql;
        _ = self.acceptTag(.semicolon);
        if (self.current().tag != .eof) {
            ast.deinit(self.allocator, &statement);
            return Error.UnexpectedToken;
        }
        return statement;
    }

    fn parseWith(self: *Parser) !ast.Statement {
        const recursive = self.acceptWord("recursive");
        var ctes = std.ArrayList(ast.CteDef).empty;
        errdefer {
            for (ctes.items) |cte| if (cte.columns.len != 0) self.allocator.free(cte.columns);
            ctes.deinit(self.allocator);
        }
        while (true) {
            const name = try self.word();
            var columnList = std.ArrayList([]const u8).empty;
            errdefer columnList.deinit(self.allocator);
            if (self.acceptTag(.lparen)) {
                while (true) {
                    try columnList.append(self.allocator, try self.word());
                    if (!self.acceptTag(.comma)) break;
                }
                try self.requireTag(.rparen);
            }
            try self.requireWord("as");
            try self.requireTag(.lparen);
            const queryStart = self.current().position;
            try self.requireWord("select");
            var queryStatement = try self.parseSelect();
            defer ast.deinit(self.allocator, &queryStatement);
            const queryEnd = self.current().position;
            var recursiveSql: ?[]const u8 = null;
            var recursiveAll = false;
            var compoundEnd = queryEnd;
            if (self.acceptWord("union")) {
                const isAll = self.acceptWord("all");
                const recursiveStart = self.current().position;
                try self.requireWord("select");
                var recursiveStatement = try self.parseSelect();
                defer ast.deinit(self.allocator, &recursiveStatement);
                const recursiveEnd = self.current().position;
                if (recursive) {
                    recursiveSql = try self.copy(self.source[recursiveStart..recursiveEnd]);
                    recursiveAll = isAll;
                } else {
                    compoundEnd = recursiveEnd;
                    while (self.acceptWord("union")) {
                        _ = self.acceptWord("all");
                        try self.requireWord("select");
                        var extraStatement = try self.parseSelect();
                        defer ast.deinit(self.allocator, &extraStatement);
                        compoundEnd = self.current().position;
                    }
                }
            }
            try self.requireTag(.rparen);
            try ctes.append(self.allocator, .{ .name = name, .columns = try columnList.toOwnedSlice(self.allocator), .querySql = try self.copy(self.source[queryStart..compoundEnd]), .recursiveSql = recursiveSql, .recursiveAll = recursiveAll });
            if (!self.acceptTag(.comma)) break;
        }
        const bodyStart = self.current().position;
        if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
            _ = self.advance();
            var bodyStatement = try self.parseSelect();
            defer ast.deinit(self.allocator, &bodyStatement);
        } else if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "insert")) {
            _ = self.advance();
            var bodyStatement = try self.parseInsert();
            defer ast.deinit(self.allocator, &bodyStatement);
        } else if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "update")) {
            _ = self.advance();
            var bodyStatement = try self.parseUpdate();
            defer ast.deinit(self.allocator, &bodyStatement);
        } else if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "delete")) {
            _ = self.advance();
            var bodyStatement = try self.parseDelete();
            defer ast.deinit(self.allocator, &bodyStatement);
        } else return Error.UnexpectedToken;
        const bodyEnd = self.current().position;
        return .{ .withSelect = .{ .ctes = try ctes.toOwnedSlice(self.allocator), .bodySql = try self.copy(self.source[bodyStart..bodyEnd]), .recursive = recursive } };
    }

    fn parseColumnTypeName(self: *Parser) ![]const u8 {
        if (self.current().tag != .word or common.isTypeNameStop(self.current().text)) return "";
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.allocator);
        while (self.current().tag == .word and !common.isTypeNameStop(self.current().text)) {
            try parts.append(self.allocator, try self.word());
        }
        if (parts.items.len == 1 and self.current().tag != .lparen) return parts.items[0];
        var params: ?[]const u8 = null;
        defer if (params) |p| self.allocator.free(p);
        if (self.current().tag == .lparen) {
            try self.requireTag(.lparen);
            if (self.current().tag != .number) return Error.UnexpectedToken;
            const whole = try self.identifierOrNumber();
            params = try std.fmt.allocPrint(self.allocator, "({s}", .{whole});
            if (self.acceptTag(.comma)) {
                if (self.current().tag != .number) return Error.UnexpectedToken;
                const frac = try self.identifierOrNumber();
                const extended = try std.fmt.allocPrint(self.allocator, "{s},{s}", .{ params.?, frac });
                self.allocator.free(params.?);
                params = extended;
            }
            try self.requireTag(.rparen);
            const closed = try std.fmt.allocPrint(self.allocator, "{s})", .{params.?});
            self.allocator.free(params.?);
            params = closed;
        }
        const names = try std.mem.join(self.allocator, " ", parts.items);
        defer self.allocator.free(names);
        if (params) |p| {
            const combined = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ names, p });
            defer self.allocator.free(combined);
            return self.copy(combined);
        }
        return self.copy(names);
    }

    fn parseDeferralClause(self: *Parser) !DeferralClause {
        const first = self.current();
        if (first.tag != .word or first.quoted) return .{};
        if (std.ascii.eqlIgnoreCase(first.text, "deferrable")) {
            self.index += 1;
            if (self.acceptWord("initially")) {
                if (self.acceptWord("deferred")) return .{ .deferrable = true, .initiallyDeferred = true };
                try self.requireWord("immediate");
                return .{ .deferrable = true, .initiallyDeferred = false };
            }
            return .{ .deferrable = true, .initiallyDeferred = true };
        }
        if (std.ascii.eqlIgnoreCase(first.text, "not")) {
            if (self.index + 1 >= self.tokens.len) return .{};
            const second = self.tokens[self.index + 1];
            if (second.tag != .word or second.quoted or !std.ascii.eqlIgnoreCase(second.text, "deferrable")) return .{};
            self.index += 2;
            if (self.acceptWord("initially")) {
                if (self.acceptWord("deferred")) return Error.InvalidSql;
                try self.requireWord("immediate");
            }
            return .{};
        }
        return .{};
    }

    fn parseColumnDef(self: *Parser) !ast.ColumnDef {
        const columnName = try self.word();
        const typeName = try self.parseColumnTypeName();
        var primaryKey = false;
        var notNull = false;
        var unique = false;
        var autoincrement = false;
        var foreignKey: ?ast.ForeignKeyDef = null;
        var defaultValue: ?Value = null;
        var defaultExpr: ?ast.Expr = null;
        var checkExpr: ?ast.Expr = null;
        var generatedExpr: ?ast.Expr = null;
        var generatedStored = false;
        var collate: ?[]const u8 = null;
        var conflict: ast.ConflictPolicy = .none;
        while (self.current().tag == .word) {
            if (self.acceptWord("primary")) {
                try self.requireWord("key");
                primaryKey = true;
                try self.parseOnConflictSuffix(&conflict);
            } else if (self.acceptWord("not")) {
                try self.requireWord("null");
                notNull = true;
                try self.parseOnConflictSuffix(&conflict);
            } else if (self.acceptWord("unique")) {
                unique = true;
                try self.parseOnConflictSuffix(&conflict);
            } else if (self.acceptWord("autoincrement")) {
                autoincrement = true;
            } else if (self.acceptWord("collate")) {
                collate = try self.word();
            } else if (self.acceptWord("check")) {
                try self.requireTag(.lparen);
                checkExpr = try self.parseExpr();
                try self.requireTag(.rparen);
                try self.parseOnConflictSuffix(&conflict);
            } else if (self.acceptWord("default")) {
                // DEFAULT accepts a literal or parenthesized expression.
                // CURRENT_TIMESTAMP/DATE/TIME lower to datetime/date/time('now').
                if (self.current().tag == .word and (std.ascii.eqlIgnoreCase(self.current().text, "current_timestamp") or std.ascii.eqlIgnoreCase(self.current().text, "current_date") or std.ascii.eqlIgnoreCase(self.current().text, "current_time"))) {
                    const keyword = try self.word();
                    const fname: []const u8 = if (std.ascii.eqlIgnoreCase(keyword, "current_timestamp")) "datetime" else if (std.ascii.eqlIgnoreCase(keyword, "current_date")) "date" else "time";
                    const arg = try self.allocator.create(ast.Expr);
                    errdefer self.allocator.destroy(arg);
                    arg.* = .{ .literal = .{ .text = "now" } };
                    defaultExpr = .{ .function = .{ .name = fname, .argument = arg } };
                } else if (self.current().tag == .lparen) {
                    _ = self.advance();
                    defaultExpr = try self.parseExpr();
                    try self.requireTag(.rparen);
                } else {
                    const expression = try self.parseExpr();
                    defaultValue = switch (expression) {
                        .literal => |value| value,
                        else => return Error.InvalidSql,
                    };
                }
            } else if (self.acceptWord("generated")) {
                try self.requireWord("always");
                try self.requireWord("as");
                try self.requireTag(.lparen);
                generatedExpr = try self.parseExpr();
                try self.requireTag(.rparen);
                if (self.acceptWord("stored")) {
                    generatedStored = true;
                } else if (self.acceptWord("virtual")) {
                    generatedStored = false;
                }
            } else if (self.acceptWord("as")) {
                try self.requireTag(.lparen);
                generatedExpr = try self.parseExpr();
                try self.requireTag(.rparen);
                if (self.acceptWord("stored")) {
                    generatedStored = true;
                } else if (self.acceptWord("virtual")) {
                    generatedStored = false;
                }
            } else if (self.acceptWord("references")) {
                const foreignTable = try self.word();
                var foreignColumn: []const u8 = "";
                if (self.acceptTag(.lparen)) {
                    foreignColumn = try self.word();
                    try self.requireTag(.rparen);
                }
                var onDelete: ast.ReferentialAction = .noAction;
                var onUpdate: ast.ReferentialAction = .noAction;
                while (self.acceptWord("on")) {
                    const action = if (self.acceptWord("delete")) blk: {
                        break :blk &onDelete;
                    } else if (self.acceptWord("update")) blk: {
                        break :blk &onUpdate;
                    } else return Error.UnexpectedToken;
                    action.* = if (self.acceptWord("cascade")) .cascade else if (self.acceptWord("set")) blk: {
                        if (self.acceptWord("null")) break :blk .setNull else if (self.acceptWord("default")) break :blk .setDefault else return Error.UnexpectedToken;
                    } else if (self.acceptWord("restrict")) .restrict else if (self.acceptWord("no")) blk: {
                        try self.requireWord("action");
                        break :blk .noAction;
                    } else return Error.UnexpectedToken;
                }
                const deferral = try self.parseDeferralClause();
                foreignKey = .{ .table = foreignTable, .column = foreignColumn, .onDelete = onDelete, .onUpdate = onUpdate, .deferrable = deferral.deferrable, .initiallyDeferred = deferral.initiallyDeferred };
            } else break;
        }
        return .{ .name = columnName, .typeName = typeName, .primaryKey = primaryKey, .notNull = notNull, .unique = unique, .autoincrement = autoincrement, .foreignKey = foreignKey, .defaultValue = defaultValue, .defaultExpr = defaultExpr, .checkExpr = checkExpr, .generatedExpr = generatedExpr, .generatedStored = generatedStored, .collate = collate, .conflict = conflict };
    }

    /// Optional `ON CONFLICT ABORT|FAIL|IGNORE|REPLACE|ROLLBACK` after a
    /// column constraint. Leaves `conflict` unchanged when absent.
    fn parseOnConflictSuffix(self: *Parser, conflict: *ast.ConflictPolicy) !void {
        if (!self.acceptWord("on")) return;
        try self.requireWord("conflict");
        if (self.acceptWord("rollback")) conflict.* = .rollback else if (self.acceptWord("fail")) conflict.* = .fail else if (self.acceptWord("abort")) conflict.* = .abort else if (self.acceptWord("ignore")) conflict.* = .ignore else if (self.acceptWord("replace")) conflict.* = .replace else return Error.UnexpectedToken;
    }

    fn parseCreate(self: *Parser) !ast.Statement {
        const temporary = self.acceptWord("temp") or self.acceptWord("temporary");
        if (self.acceptWord("trigger")) return self.parseTrigger(temporary);
        if (self.acceptWord("virtual")) {
            if (temporary) return Error.UnexpectedToken;
            try self.requireWord("table");
            const ifNotExists = if (self.acceptWord("if")) blk: {
                try self.requireWord("not");
                try self.requireWord("exists");
                break :blk true;
            } else false;
            const name = try self.tableName();
            try self.requireWord("using");
            const module = try self.word();
            try self.requireTag(.lparen);
            var arguments = std.ArrayList([]const u8).empty;
            errdefer arguments.deinit(self.allocator);
            if (!self.acceptTag(.rparen)) {
                while (true) {
                    const token = self.current();
                    if (token.tag != .number and token.tag != .word and token.tag != .string and token.tag != .parameter) return Error.UnexpectedToken;
                    _ = self.advance();
                    try arguments.append(self.allocator, token.text);
                    if (!self.acceptTag(.comma)) break;
                }
                try self.requireTag(.rparen);
            }
            return .{ .createVirtualTable = .{ .name = name, .module = module, .arguments = try arguments.toOwnedSlice(self.allocator), .ifNotExists = ifNotExists } };
        }
        if (self.acceptWord("view")) {
            const ifNotExists = if (self.acceptWord("if")) blk: {
                try self.requireWord("not");
                try self.requireWord("exists");
                break :blk true;
            } else false;
            const name = try self.tableName();
            try self.requireWord("as");
            const start = self.current().position;
            try self.requireWord("select");
            var selectStatement = try self.parseSelect();
            defer ast.deinit(self.allocator, &selectStatement);
            if (selectStatement != .select) {
                return Error.InvalidSql;
            }
            const end = self.current().position;
            return .{ .createView = .{ .name = name, .sql = try self.copy(self.source[start..end]), .ifNotExists = ifNotExists, .temporary = temporary } };
        }
        if (self.acceptWord("unique")) {
            try self.requireWord("index");
            if (temporary) return Error.UnexpectedToken;
            return self.parseIndex(true);
        }
        if (self.acceptWord("index")) {
            if (temporary) return Error.UnexpectedToken;
            return self.parseIndex(false);
        }
        try self.requireWord("table");
        const ifNotExists = if (self.acceptWord("if")) blk: {
            try self.requireWord("not");
            try self.requireWord("exists");
            break :blk true;
        } else false;
        const name = try self.tableName();
        // CREATE TABLE ... AS SELECT: no column list; schema comes from the
        // select's result shape. Store the select SQL for execution-time
        // evaluation (same pattern as CREATE VIEW / INSERT ... SELECT).
        if (self.acceptWord("as")) {
            const start = self.current().position;
            try self.requireWord("select");
            var selectStatement = try self.parseSelect();
            defer ast.deinit(self.allocator, &selectStatement);
            if (selectStatement != .select) return Error.InvalidSql;
            const end = self.current().position;
            return .{ .createTable = .{
                .name = name,
                .columns = try self.allocator.alloc(ast.ColumnDef, 0),
                .constraints = try self.allocator.alloc(ast.TableConstraint, 0),
                .ifNotExists = ifNotExists,
                .temporary = temporary,
                .asSelectSql = try self.copy(self.source[start..end]),
            } };
        }
        try self.requireTag(.lparen);
        var columns = std.ArrayList(ast.ColumnDef).empty;
        errdefer columns.deinit(self.allocator);
        var constraints = std.ArrayList(ast.TableConstraint).empty;
        errdefer {
            for (constraints.items) |constraint| switch (constraint) {
                .primaryKey => |payload| self.allocator.free(payload.columns),
                .unique => |payload| self.allocator.free(payload.columns),
                .foreignKey => |foreignKey| {
                    self.allocator.free(foreignKey.columns);
                    self.allocator.free(foreignKey.referencedColumns);
                },
                .check => |payload| common.freeParserExpr(self.allocator, payload.expr),
            };
            constraints.deinit(self.allocator);
        }
        while (true) {
            if (self.current().tag == .word and (std.ascii.eqlIgnoreCase(self.current().text, "primary") or std.ascii.eqlIgnoreCase(self.current().text, "unique") or std.ascii.eqlIgnoreCase(self.current().text, "foreign") or std.ascii.eqlIgnoreCase(self.current().text, "check") or std.ascii.eqlIgnoreCase(self.current().text, "constraint"))) {
                if (self.acceptWord("constraint")) _ = try self.word();
                if (self.acceptWord("check")) {
                    try self.requireTag(.lparen);
                    const checkExpr = try self.parseExpr();
                    try self.requireTag(.rparen);
                    var checkConflict: ast.ConflictPolicy = .none;
                    try self.parseOnConflictSuffix(&checkConflict);
                    try constraints.append(self.allocator, .{ .check = .{ .expr = checkExpr, .conflict = checkConflict } });
                } else if (self.acceptWord("foreign")) {
                    try self.requireWord("key");
                    try self.requireTag(.lparen);
                    var childColumns = std.ArrayList([]const u8).empty;
                    errdefer childColumns.deinit(self.allocator);
                    while (true) {
                        try childColumns.append(self.allocator, try self.word());
                        if (!self.acceptTag(.comma)) break;
                    }
                    try self.requireTag(.rparen);
                    try self.requireWord("references");
                    const foreignTable = try self.word();
                    var parentColumns = std.ArrayList([]const u8).empty;
                    defer parentColumns.deinit(self.allocator);
                    if (self.acceptTag(.lparen)) {
                        while (true) {
                            try parentColumns.append(self.allocator, try self.word());
                            if (!self.acceptTag(.comma)) break;
                        }
                        try self.requireTag(.rparen);
                    }
                    // Bare `REFERENCES t` (no column list) targets the parent's
                    // primary key; length check only applies when columns given.
                    if (parentColumns.items.len != 0 and childColumns.items.len != parentColumns.items.len) return Error.InvalidSql;
                    var onDelete: ast.ReferentialAction = .noAction;
                    var onUpdate: ast.ReferentialAction = .noAction;
                    while (self.acceptWord("on")) {
                        const action = if (self.acceptWord("delete")) blk: {
                            break :blk &onDelete;
                        } else if (self.acceptWord("update")) blk: {
                            break :blk &onUpdate;
                        } else return Error.UnexpectedToken;
                        action.* = if (self.acceptWord("cascade")) .cascade else if (self.acceptWord("set")) blk: {
                            if (self.acceptWord("null")) break :blk .setNull else if (self.acceptWord("default")) break :blk .setDefault else return Error.UnexpectedToken;
                        } else if (self.acceptWord("restrict")) .restrict else if (self.acceptWord("no")) blk: {
                            try self.requireWord("action");
                            break :blk .noAction;
                        } else return Error.UnexpectedToken;
                    }
                    const deferral = try self.parseDeferralClause();
                    try constraints.append(self.allocator, .{ .foreignKey = .{ .columns = try childColumns.toOwnedSlice(self.allocator), .table = foreignTable, .referencedColumns = try parentColumns.toOwnedSlice(self.allocator), .onDelete = onDelete, .onUpdate = onUpdate, .deferrable = deferral.deferrable, .initiallyDeferred = deferral.initiallyDeferred } });
                } else {
                    const kind: enum { primaryKey, unique } = if (self.acceptWord("primary")) blk: {
                        try self.requireWord("key");
                        break :blk .primaryKey;
                    } else if (self.acceptWord("unique")) .unique else return Error.UnexpectedToken;
                    try self.requireTag(.lparen);
                    var names = std.ArrayList([]const u8).empty;
                    errdefer names.deinit(self.allocator);
                    while (true) {
                        try names.append(self.allocator, try self.word());
                        if (!self.acceptTag(.comma)) break;
                    }
                    try self.requireTag(.rparen);
                    if (names.items.len == 0) return Error.InvalidSql;
                    const ownedNames = try names.toOwnedSlice(self.allocator);
                    var kindConflict: ast.ConflictPolicy = .none;
                    try self.parseOnConflictSuffix(&kindConflict);
                    try constraints.append(self.allocator, switch (kind) {
                        .primaryKey => .{ .primaryKey = .{ .columns = ownedNames, .conflict = kindConflict } },
                        .unique => .{ .unique = .{ .columns = ownedNames, .conflict = kindConflict } },
                    });
                }
                if (!self.acceptTag(.comma)) break;
                continue;
            }
            const colDef = try self.parseColumnDef();
            try columns.append(self.allocator, colDef);
            if (!self.acceptTag(.comma)) break;
        }
        // More than 2000 columns fails fast instead of piling up.
        if (columns.items.len > limits.max_columns) return error.SqlTooBig;
        try self.requireTag(.rparen);
        var strict = false;
        var withoutRowid = false;
        while (true) {
            if (self.acceptWord("without")) {
                try self.requireWord("rowid");
                withoutRowid = true;
            } else if (self.acceptWord("strict")) {
                strict = true;
            } else break;
            _ = self.acceptTag(.comma);
        }
        return .{ .createTable = .{ .name = name, .columns = try columns.toOwnedSlice(self.allocator), .constraints = try constraints.toOwnedSlice(self.allocator), .ifNotExists = ifNotExists, .strict = strict, .withoutRowid = withoutRowid, .temporary = temporary } };
    }

    fn parseIndex(self: *Parser, unique: bool) !ast.Statement {
        const ifNotExists = if (self.acceptWord("if")) blk: {
            try self.requireWord("not");
            try self.requireWord("exists");
            break :blk true;
        } else false;
        const name = try self.tableName();
        try self.requireWord("on");
        const table = try self.tableName();
        try self.requireTag(.lparen);
        var columns = std.ArrayList([]const u8).empty;
        errdefer columns.deinit(self.allocator);
        var keyExprs = std.ArrayList(?ast.Expr).empty;
        errdefer {
            for (keyExprs.items) |maybeKey| if (maybeKey) |key| common.freeParserExpr(self.allocator, key);
            keyExprs.deinit(self.allocator);
        }
        while (true) {
            if (self.current().tag == .word and self.index + 1 < self.tokens.len and (self.tokens[self.index + 1].tag == .comma or self.tokens[self.index + 1].tag == .rparen)) {
                try columns.append(self.allocator, try self.word());
                try keyExprs.append(self.allocator, null);
            } else {
                const start = self.current().position;
                try keyExprs.append(self.allocator, try self.parseExpr());
                errdefer if (keyExprs.pop()) |maybeKey| if (maybeKey) |key| common.freeParserExpr(self.allocator, key);
                try columns.append(self.allocator, try self.copy(self.source[start..self.current().position]));
            }
            if (!self.acceptTag(.comma)) break;
        }
        try self.requireTag(.rparen);
        var whereExpr: ?ast.Expr = null;
        var whereSql: ?[]const u8 = null;
        if (self.acceptWord("where")) {
            const start = self.current().position;
            whereExpr = try self.parseExpr();
            whereSql = try self.copy(self.source[start..self.current().position]);
        }
        return .{ .createIndex = .{ .name = name, .table = table, .columns = try columns.toOwnedSlice(self.allocator), .keyExprs = try keyExprs.toOwnedSlice(self.allocator), .unique = unique, .ifNotExists = ifNotExists, .whereExpr = whereExpr, .whereSql = whereSql } };
    }

    fn parseTrigger(self: *Parser, temporary: bool) !ast.Statement {
        const ifNotExists = if (self.acceptWord("if")) blk: {
            try self.requireWord("not");
            try self.requireWord("exists");
            break :blk true;
        } else false;
        const name = try self.tableName();
        const timing: ast.TriggerTiming = if (self.acceptWord("before")) .before else if (self.acceptWord("instead")) blk: {
            try self.requireWord("of");
            break :blk .insteadOf;
        } else blk: {
            try self.requireWord("after");
            break :blk .after;
        };
        const event: ast.TriggerEvent = if (self.acceptWord("insert")) .insert else if (self.acceptWord("update")) .update else if (self.acceptWord("delete")) .delete else return Error.UnexpectedToken;
        var updateOf = std.ArrayList([]const u8).empty;
        errdefer updateOf.deinit(self.allocator);
        if (event == .update and self.acceptWord("of")) {
            while (true) {
                try updateOf.append(self.allocator, try self.word());
                if (!self.acceptTag(.comma)) break;
            }
        }
        try self.requireWord("on");
        const table = try self.tableName();
        var eachRow: bool = true;
        if (self.acceptWord("for")) {
            try self.requireWord("each");
            if (self.acceptWord("row")) {
                eachRow = true;
            } else if (self.acceptWord("statement")) {
                eachRow = false;
            } else return Error.UnexpectedToken;
        }
        var whenSql: ?[]const u8 = null;
        if (self.acceptWord("when")) {
            const whenStart = self.current().position;
            const whenExpr = try self.parseExpr();
            defer ast.freeExprRec(self.allocator, whenExpr);
            const whenEnd = self.current().position;
            if (whenEnd <= whenStart) return Error.UnexpectedToken;
            whenSql = try self.copy(std.mem.trim(u8, self.source[whenStart..whenEnd], " \t\r\n"));
            if (whenSql.?.len == 0) return Error.UnexpectedToken;
        }
        try self.requireWord("begin");
        const bodyStart = self.current().position;
        while (self.current().tag != .eof and !(self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "end"))) _ = self.advance();
        if (self.current().tag == .eof or self.current().position == bodyStart) return Error.UnexpectedToken;
        const bodyEnd = self.current().position;
        _ = self.advance();
        return .{ .createTrigger = .{ .name = name, .table = table, .timing = timing, .event = event, .updateOf = try updateOf.toOwnedSlice(self.allocator), .whenSql = whenSql, .body = try self.copy(self.source[bodyStart..bodyEnd]), .ifNotExists = ifNotExists, .temporary = temporary, .eachRow = eachRow } };
    }

    fn parseDrop(self: *Parser) !ast.Statement {
        const kind: enum { table, index, view, trigger } = if (self.acceptWord("table")) .table else if (self.acceptWord("index")) .index else if (self.acceptWord("view")) .view else if (self.acceptWord("trigger")) .trigger else return Error.UnexpectedToken;
        const ifExists = if (self.acceptWord("if")) blk: {
            try self.requireWord("exists");
            break :blk true;
        } else false;
        const name = try self.tableName();
        return switch (kind) {
            .table => .{ .dropTable = .{ .name = name, .ifExists = ifExists } },
            .index => .{ .dropIndex = .{ .name = name, .ifExists = ifExists } },
            .view => .{ .dropView = .{ .name = name, .ifExists = ifExists } },
            .trigger => .{ .dropTrigger = .{ .name = name, .ifExists = ifExists } },
        };
    }

    fn parseAlter(self: *Parser) !ast.Statement {
        try self.requireWord("table");
        const table = try self.tableName();
        if (self.acceptWord("add")) {
            _ = self.acceptWord("column");
            const def = try self.parseColumnDef();
            return .{ .alterTable = .{ .addColumn = .{ .table = table, .definition = def } } };
        }
        if (self.acceptWord("rename")) {
            if (self.acceptWord("to")) return .{ .alterTable = .{ .renameTable = .{ .table = table, .newName = try self.word() } } };
            try self.requireWord("column");
            const oldName = try self.word();
            try self.requireWord("to");
            return .{ .alterTable = .{ .renameColumn = .{ .table = table, .oldName = oldName, .newName = try self.word() } } };
        }
        if (self.acceptWord("drop")) {
            _ = self.acceptWord("column");
            return .{ .alterTable = .{ .dropColumn = .{ .table = table, .column = try self.word() } } };
        }
        return Error.UnexpectedToken;
    }

    fn parseWindowBound(self: *Parser) !BoundResult {
        if (self.acceptWord("unbounded")) {
            if (self.acceptWord("preceding")) return .{ .bound = .unboundedPreceding };
            if (self.acceptWord("following")) return .{ .bound = .unboundedFollowing };
            return Error.UnexpectedToken;
        }
        if (self.acceptWord("current")) {
            try self.requireWord("row");
            return .{ .bound = .currentRow };
        }
        // Offsets are full expressions (literals, parameters, column refs);
        // the executor requires a non-negative integer per row, like the
        // reference ("frame starting offset must be a non-negative integer").
        const node = try self.allocator.create(ast.Expr);
        errdefer self.allocator.destroy(node);
        node.* = try self.parseExpr();
        errdefer common.freeParserExpr(self.allocator, node.*);
        if (self.acceptWord("preceding")) return .{ .bound = .preceding, .offset = node };
        if (self.acceptWord("following")) return .{ .bound = .following, .offset = node };
        return Error.UnexpectedToken;
    }

    fn parseWindowFrame(self: *Parser) !?ast.WindowFrame {
        const kind: ast.WindowFrameKind = if (self.acceptWord("rows"))
            .rows
        else if (self.acceptWord("range"))
            .range
        else if (self.acceptWord("groups"))
            .groups
        else
            return null;

        var frame: ast.WindowFrame = .{ .kind = kind };
        if (self.acceptWord("between")) {
            const start = try self.parseWindowBound();
            try self.requireWord("and");
            const end = try self.parseWindowBound();
            frame.start = start.bound;
            frame.startOffset = start.offset;
            frame.end = end.bound;
            frame.endOffset = end.offset;
        } else {
            const start = try self.parseWindowBound();
            frame.start = start.bound;
            frame.startOffset = start.offset;
        }
        if (self.acceptWord("exclude")) {
            if (self.acceptWord("current")) {
                try self.requireWord("row");
                frame.exclude = .currentRow;
            } else if (self.acceptWord("group")) {
                frame.exclude = .group;
            } else if (self.acceptWord("ties")) {
                frame.exclude = .ties;
            } else if (self.acceptWord("no")) {
                try self.requireWord("others");
                frame.exclude = .none;
            } else return Error.UnexpectedToken;
        }
        return frame;
    }

    /// Parse `FILTER (WHERE expr)` after an aggregate call; null when absent.
    /// The caller owns the heap node on success (freed with the call).
    fn parseFilterClause(self: *Parser) !?*const ast.Expr {
        if (!self.acceptWord("filter")) return null;
        try self.requireTag(.lparen);
        try self.requireWord("where");
        const node = try self.allocator.create(ast.Expr);
        errdefer self.allocator.destroy(node);
        node.* = try self.parseExpr();
        errdefer common.freeParserExpr(self.allocator, node.*);
        try self.requireTag(.rparen);
        return node;
    }

    fn parseWindowSpec(self: *Parser) !WindowSpec {
        try self.requireTag(.lparen);
        var base: ?[]const u8 = null;
        // A leading word that is not PARTITION/ORDER/ROWS/RANGE/GROUPS names
        // the base window; `w` alone is also accepted but an empty `()`
        // stays a bare spec.
        if (self.current().tag == .word and !self.current().quoted) {
            const text = self.current().text;
            if (!std.ascii.eqlIgnoreCase(text, "partition") and !std.ascii.eqlIgnoreCase(text, "order") and !std.ascii.eqlIgnoreCase(text, "rows") and !std.ascii.eqlIgnoreCase(text, "range") and !std.ascii.eqlIgnoreCase(text, "groups")) {
                base = self.advance().text;
            }
        }
        var partitionBy = std.ArrayList(ast.Expr).empty;
        errdefer {
            for (partitionBy.items) |item| common.freeParserExpr(self.allocator, item);
            partitionBy.deinit(self.allocator);
        }
        if (self.acceptWord("partition")) {
            try self.requireWord("by");
            while (true) {
                try partitionBy.append(self.allocator, try self.parseExpr());
                if (!self.acceptTag(.comma)) break;
            }
        }
        var orderBy = std.ArrayList(ast.OrderItem).empty;
        errdefer {
            for (orderBy.items) |item| common.freeParserExpr(self.allocator, item.expr);
            orderBy.deinit(self.allocator);
        }
        if (self.acceptWord("order")) {
            try self.requireWord("by");
            while (true) {
                const expr = try self.parseExpr();
                const descending = self.acceptWord("desc");
                if (!descending) _ = self.acceptWord("asc");
                var nullsFirst = false;
                if (self.acceptWord("nulls")) {
                    if (self.acceptWord("first")) {
                        nullsFirst = true;
                    } else if (self.acceptWord("last")) {
                        nullsFirst = false;
                    } else return Error.UnexpectedToken;
                }
                try orderBy.append(self.allocator, .{ .expr = expr, .descending = descending, .nullsFirst = nullsFirst });
                if (!self.acceptTag(.comma)) break;
            }
        }
        const frame = try self.parseWindowFrame();
        try self.requireTag(.rparen);
        return .{
            .base = base,
            .partitionBy = try partitionBy.toOwnedSlice(self.allocator),
            .orderBy = try orderBy.toOwnedSlice(self.allocator),
            .frame = frame,
        };
    }

    fn parseLiteral(self: *Parser) Error!ast.Expr {
        if (self.acceptTag(.star)) return .wildcard;
        if (self.acceptTag(.lparen)) {
            if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
                const start = self.current().position;
                _ = self.advance();
                var sub = self.parseSelectOrCompound() catch |err| return common.asParserError(err);
                defer ast.deinit(self.allocator, &sub);
                const end = self.current().position;
                try self.requireTag(.rparen);
                return .{ .scalarSubquery = try self.copy(self.source[start..end]) };
            }
            const inner = try self.parseExpr();
            try self.requireTag(.rparen);
            return inner;
        }
        if (self.acceptWord("exists")) {
            try self.requireTag(.lparen);
            const start = self.current().position;
            try self.requireWord("select");
            var sub = self.parseSelectOrCompound() catch |err| return common.asParserError(err);
            defer ast.deinit(self.allocator, &sub);
            const end = self.current().position;
            try self.requireTag(.rparen);
            return .{ .existsSubquery = try self.copy(self.source[start..end]) };
        }
        if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "case")) {
            _ = self.advance();
            return self.parseCase();
        }
        const token = self.current();
        if (token.tag == .parameter) {
            _ = self.advance();
            const index = if (token.text.len > 1) std.fmt.parseInt(usize, token.text[1..], 10) catch self.nextParameter else self.nextParameter;
            if (token.text.len == 1) self.nextParameter += 1;
            // Parameter indices run 1..32766; outside that prepare fails.
            if (index == 0 or index > limits.max_variables) return error.SqlTooBig;
            return .{ .parameter = index };
        }
        if (token.tag == .number) {
            _ = self.advance();
            if (token.text.len > 2 and token.text[0] == '0' and (token.text[1] == 'x' or token.text[1] == 'X')) {
                return .{ .literal = .{ .integer = std.fmt.parseInt(i64, token.text[2..], 16) catch return Error.InvalidSql } };
            }
            if (std.mem.indexOfScalar(u8, token.text, '.') != null or std.mem.indexOfScalar(u8, token.text, 'e') != null or std.mem.indexOfScalar(u8, token.text, 'E') != null) {
                return .{ .literal = .{ .real = std.fmt.parseFloat(f64, token.text) catch return Error.InvalidSql } };
            }
            if (std.fmt.parseInt(i64, token.text, 10)) |number| {
                return .{ .literal = .{ .integer = number } };
            } else |_| {}
            return .{ .literal = .{ .real = std.fmt.parseFloat(f64, token.text) catch return Error.InvalidSql } };
        }
        if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "x") and self.index + 1 < self.tokens.len and self.tokens[self.index + 1].tag == .string) {
            _ = self.advance();
            const strToken = self.advance();
            const hexText = strToken.text;
            if (hexText.len % 2 != 0) return Error.InvalidSql;
            const bytes = try self.allocator.alloc(u8, hexText.len / 2);
            errdefer self.allocator.free(bytes);
            _ = std.fmt.hexToBytes(bytes, hexText) catch return Error.InvalidSql;
            try self.allocations.append(self.allocator, bytes);
            return .{ .literal = .{ .blob = bytes } };
        }
        if (token.tag == .string) {
            _ = self.advance();
            return .{ .literal = .{ .text = try self.copyStringLiteral(token.text) } };
        }
        if (self.acceptWord("null")) return .{ .literal = .null };
        if (self.acceptWord("true")) return .{ .literal = .{ .integer = 1 } };
        if (self.acceptWord("false")) return .{ .literal = .{ .integer = 0 } };
        if (token.tag == .word) {
            var name = self.advance().text;
            if (self.acceptTag(.dot)) {
                const column = try self.word();
                if (self.acceptTag(.dot)) {
                    const third = try self.word();
                    const qualified = try std.fmt.allocPrint(self.allocator, "{s}.{s}.{s}", .{ name, column, third });
                    defer self.allocator.free(qualified);
                    name = try self.copy(qualified);
                } else {
                    const qualified = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, column });
                    defer self.allocator.free(qualified);
                    name = try self.copy(qualified);
                }
            }
            if (std.ascii.eqlIgnoreCase(name, "substring") and self.current().tag == .lparen) name = "substr";
            if (self.acceptTag(.lparen)) {
                var argument: ?*ast.Expr = null;
                var argument2: ?*const ast.Expr = null;
                var argument3: ?*const ast.Expr = null;
                var extraArgs = std.ArrayList(ast.Expr).empty;
                defer extraArgs.deinit(self.allocator);
                var distinct = false;
                var argCount: usize = 0;
                if (!self.acceptTag(.rparen)) {
                    distinct = self.acceptWord("distinct");
                    if (distinct and !common.isAggregateName(name)) return Error.UnexpectedToken;
                    const first = try self.allocator.create(ast.Expr);
                    errdefer self.allocator.destroy(first);
                    first.* = try self.parseExpr();
                    argument = first;
                    argCount = 1;
                    if (distinct and first.* == .wildcard) return Error.UnexpectedToken;
                    if (std.ascii.eqlIgnoreCase(name, "cast")) {
                        try self.requireWord("as");
                        const target = try self.allocator.create(ast.Expr);
                        errdefer self.allocator.destroy(target);
                        const castTarget = try self.parseColumnTypeName();
                        if (castTarget.len == 0) return Error.UnexpectedToken;
                        target.* = .{ .identifier = castTarget };
                        argument2 = target;
                        try self.requireTag(.rparen);
                    } else {
                        if (self.acceptTag(.comma)) {
                            const second = try self.allocator.create(ast.Expr);
                            errdefer self.allocator.destroy(second);
                            second.* = try self.parseExpr();
                            argument2 = second;
                            argCount = 2;
                            if (self.acceptTag(.comma)) {
                                const third = try self.allocator.create(ast.Expr);
                                errdefer self.allocator.destroy(third);
                                third.* = try self.parseExpr();
                                argument3 = third;
                                argCount = 3;
                                while (self.acceptTag(.comma)) {
                                    try extraArgs.append(self.allocator, try self.parseExpr());
                                    argCount += 1;
                                    // At most 1000 call arguments; fail before
                                    // the tail can grow without bound.
                                    if (argCount > limits.max_function_args) return error.SqlTooBig;
                                }
                            }
                        }
                        try self.requireTag(.rparen);
                    }
                }
                // `FILTER (WHERE ...)` applies to aggregates only and sits
                // between the call and OVER; anything else is InvalidSql,
                // matching the reference ("FILTER clause may only be used
                // with aggregate window functions").
                var filter: ?*const ast.Expr = null;
                errdefer if (filter) |f| {
                    common.freeParserExpr(self.allocator, f.*);
                    self.allocator.destroy(f);
                };
                if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "filter")) {
                    if (!common.isAggregateName(name)) return Error.InvalidSql;
                    filter = try self.parseFilterClause();
                }
                if (self.acceptWord("over")) {
                    if (!common.isAggregateName(name) and !common.isWindowOnlyName(name)) return Error.InvalidSql;
                    // `OVER name` reuses a WINDOW-clause definition; `OVER (...)`
                    // may start from one (`OVER (w ORDER BY ...)`) or stand alone.
                    // Names resolve in parseSelect; the window keeps `base` until then.
                    var base: ?[]const u8 = null;
                    var spec: WindowSpec = .{};
                    var ownsSpec = false;
                    if (self.current().tag == .lparen) {
                        spec = try self.parseWindowSpec();
                        ownsSpec = true;
                    } else {
                        base = try self.word();
                    }
                    errdefer if (ownsSpec) common.freeWindowSpec(self, spec);
                    var winExtra = std.ArrayList(ast.Expr).empty;
                    defer winExtra.deinit(self.allocator);
                    if (argument3) |a3| {
                        try winExtra.append(self.allocator, a3.*);
                        self.allocator.destroy(a3);
                    }
                    for (extraArgs.items) |ea| try winExtra.append(self.allocator, ea);
                    return .{ .window = .{
                        .funcName = name,
                        .argument = argument,
                        .argument2 = argument2,
                        .extraArgs = try winExtra.toOwnedSlice(self.allocator),
                        .partitionBy = spec.partitionBy,
                        .orderBy = spec.orderBy,
                        .frame = spec.frame,
                        .filter = filter,
                        .distinct = distinct,
                        .base = base orelse spec.base,
                    } };
                }
                if (argument == null) {
                    const nullArg = try self.allocator.create(ast.Expr);
                    errdefer self.allocator.destroy(nullArg);
                    nullArg.* = .wildcard;
                    argument = nullArg;
                }
                return .{ .function = .{
                    .name = name,
                    .argument = argument.?,
                    .argument2 = argument2,
                    .argument3 = argument3,
                    .extraArgs = try extraArgs.toOwnedSlice(self.allocator),
                    .distinct = distinct,
                    .filter = filter,
                } };
            }
            return .{ .identifier = name };
        }
        return Error.UnexpectedToken;
    }

    fn binaryNode(self: *Parser, op: ast.BinaryOp, left: ast.Expr, right: ast.Expr) !ast.Expr {
        const leftNode = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, left);
            self.allocator.destroy(leftNode);
        }
        leftNode.* = left;
        const rightNode = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, right);
            self.allocator.destroy(rightNode);
        }
        rightNode.* = right;
        return .{ .binary = .{ .op = op, .left = leftNode, .right = rightNode } };
    }

    fn unaryNode(self: *Parser, op: ast.UnaryOp, expr: ast.Expr) !ast.Expr {
        const node = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, expr);
            self.allocator.destroy(node);
        }
        node.* = expr;
        return .{ .unary = .{ .op = op, .expr = node } };
    }

    fn parseExpr(self: *Parser) Error!ast.Expr {
        if (self.depth >= max_parse_depth) return Error.InvalidSql;
        self.depth += 1;
        defer self.depth -= 1;
        return self.parseOr();
    }

    fn parseOr(self: *Parser) Error!ast.Expr {
        var left = try self.parseAnd();
        while (self.acceptWord("or")) {
            left = try self.binaryNode(.logicalOr, left, try self.parseAnd());
        }
        return left;
    }

    fn parseAnd(self: *Parser) Error!ast.Expr {
        var left = try self.parseLike();
        while (self.acceptWord("and")) {
            left = try self.binaryNode(.logicalAnd, left, try self.parseLike());
        }
        return left;
    }

    fn patternNode(self: *Parser, value: ast.Expr, pattern: ast.Expr, escape: ?ast.Expr, negated: bool, glob: bool) !ast.Expr {
        return self.patternNodeFull(value, pattern, escape, negated, glob, false, false);
    }

    fn patternNodeFull(self: *Parser, value: ast.Expr, pattern: ast.Expr, escape: ?ast.Expr, negated: bool, glob: bool, isRegexp: bool, isMatch: bool) !ast.Expr {
        const valueNode = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, value);
            self.allocator.destroy(valueNode);
        }
        valueNode.* = value;
        const patternExpr = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, pattern);
            self.allocator.destroy(patternExpr);
        }
        patternExpr.* = pattern;
        var escapeNode: ?*const ast.Expr = null;
        errdefer if (escapeNode) |node| {
            if (escape) |expr| common.freeParserExpr(self.allocator, expr);
            self.allocator.destroy(node);
        };
        if (escape) |expr| {
            const node = try self.allocator.create(ast.Expr);
            node.* = expr;
            escapeNode = node;
        }
        return .{ .patternMatch = .{ .value = valueNode, .pattern = patternExpr, .escape = escapeNode, .negated = negated, .glob = glob, .isRegexp = isRegexp, .isMatch = isMatch } };
    }

    fn collateNode(self: *Parser, inner: ast.Expr, name: []const u8) !ast.Expr {
        const node = try self.allocator.create(ast.Expr);
        errdefer {
            common.freeParserExpr(self.allocator, inner);
            self.allocator.destroy(node);
        }
        node.* = inner;
        return .{ .collate = .{ .expr = node, .name = name } };
    }

    fn parseLike(self: *Parser) Error!ast.Expr {
        var left = try self.parseCmp();
        left = try self.parseCollateSuffix(left);
        while (true) {
            const negated = self.acceptWord("not");
            if (self.acceptWord("like")) {
                var pattern = try self.parseCmp();
                pattern = try self.parseCollateSuffix(pattern);
                left = try self.patternNode(left, pattern, try self.parseEscape(), negated, false);
            } else if (self.acceptWord("glob")) {
                var pattern = try self.parseCmp();
                pattern = try self.parseCollateSuffix(pattern);
                left = try self.patternNodeFull(left, pattern, null, negated, true, false, false);
            } else if (self.acceptWord("regexp")) {
                var pattern = try self.parseCmp();
                pattern = try self.parseCollateSuffix(pattern);
                left = try self.patternNodeFull(left, pattern, null, negated, false, true, false);
            } else if (self.acceptWord("match")) {
                var pattern = try self.parseCmp();
                pattern = try self.parseCollateSuffix(pattern);
                left = try self.patternNodeFull(left, pattern, null, negated, false, false, true);
            } else if (self.acceptWord("in")) {
                try self.requireTag(.lparen);
                if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
                    const start = self.current().position;
                    _ = self.advance();
                    var sub = self.parseSelectOrCompound() catch |err| return common.asParserError(err);
                    defer ast.deinit(self.allocator, &sub);
                    const end = self.current().position;
                    try self.requireTag(.rparen);
                    const leftNode = try self.allocator.create(ast.Expr);
                    errdefer self.allocator.destroy(leftNode);
                    leftNode.* = left;
                    left = .{ .inSubquery = .{ .expr = leftNode, .subquery = try self.copy(self.source[start..end]), .negated = negated } };
                } else {
                    var list = std.ArrayList(ast.Expr).empty;
                    errdefer {
                        for (list.items) |item| common.freeParserExpr(self.allocator, item);
                        list.deinit(self.allocator);
                    }
                    while (true) {
                        try list.append(self.allocator, try self.parseExpr());
                        if (!self.acceptTag(.comma)) break;
                    }
                    try self.requireTag(.rparen);
                    const leftNode = try self.allocator.create(ast.Expr);
                    errdefer self.allocator.destroy(leftNode);
                    leftNode.* = left;
                    left = .{ .inList = .{ .expr = leftNode, .list = try list.toOwnedSlice(self.allocator), .negated = negated } };
                }
            } else if (self.acceptWord("is")) {
                var isNot = negated or self.acceptWord("not");
                if (self.acceptWord("distinct")) {
                    try self.requireWord("from");
                    isNot = !isNot;
                } else if (self.acceptWord("true")) {
                    left = try self.binaryNode(if (isNot) .isNotTrue else .isTrue, left, .{ .literal = .null });
                    continue;
                } else if (self.acceptWord("false")) {
                    left = try self.binaryNode(if (isNot) .isNotFalse else .isFalse, left, .{ .literal = .null });
                    continue;
                }
                var right = try self.parseCmp();
                right = try self.parseCollateSuffix(right);
                left = try self.binaryNode(if (isNot) .isNotOp else .isOp, left, right);
            } else if (self.acceptWord("between")) {
                var lower = try self.parseCmp();
                lower = try self.parseCollateSuffix(lower);
                try self.requireWord("and");
                var upper = try self.parseCmp();
                upper = try self.parseCollateSuffix(upper);
                // Structure-only copy: the expansion lives in the borrowed
                // parse tree, so strings stay shared (an owned clone would
                // leak them, since `freeExprRec` never frees strings).
                const leftCopy = try ast.cloneBorrowedExpr(self.allocator, left);
                errdefer ast.freeExprRec(self.allocator, leftCopy);
                if (!negated) {
                    const geNode = try self.binaryNode(.greaterEqual, left, lower);
                    const leNode = try self.binaryNode(.lessEqual, leftCopy, upper);
                    left = try self.binaryNode(.logicalAnd, geNode, leNode);
                } else {
                    const ltNode = try self.binaryNode(.less, left, lower);
                    const gtNode = try self.binaryNode(.greater, leftCopy, upper);
                    left = try self.binaryNode(.logicalOr, ltNode, gtNode);
                }
            } else {
                if (negated) return Error.UnexpectedToken;
                return left;
            }
            left = try self.parseCollateSuffix(left);
        }
    }

    fn parseCollateSuffix(self: *Parser, inner: ast.Expr) !ast.Expr {
        if (!self.acceptWord("collate")) return inner;
        const name = try self.word();
        return self.collateNode(inner, name);
    }

    fn parseCmp(self: *Parser) Error!ast.Expr {
        var left = try self.parseBitOr();
        while (true) {
            const op: ?ast.BinaryOp = if (self.acceptTag(.equal))
                .equal
            else if (self.acceptTag(.notEqual))
                .notEqual
            else if (self.acceptTag(.less))
                .less
            else if (self.acceptTag(.lessEqual))
                .lessEqual
            else if (self.acceptTag(.greater))
                .greater
            else if (self.acceptTag(.greaterEqual))
                .greaterEqual
            else
                null;
            if (op == null) return left;
            // A trailing COLLATE binds to the right operand (matching the
            // `IS` branch below), so evaluators see it on the operand
            // instead of wrapped around the whole comparison.
            var right = try self.parseBitOr();
            right = try self.parseCollateSuffix(right);
            left = try self.binaryNode(op.?, left, right);
        }
    }

    fn parseBitOr(self: *Parser) Error!ast.Expr {
        var left = try self.parseBitAnd();
        while (self.acceptTag(.pipe)) {
            left = try self.binaryNode(.bitOr, left, try self.parseBitAnd());
        }
        return left;
    }

    fn parseBitAnd(self: *Parser) Error!ast.Expr {
        var left = try self.parseShift();
        while (self.acceptTag(.amp)) {
            left = try self.binaryNode(.bitAnd, left, try self.parseShift());
        }
        return left;
    }

    fn parseShift(self: *Parser) Error!ast.Expr {
        var left = try self.parseAdd();
        while (true) {
            if (self.acceptTag(.lshift)) {
                left = try self.binaryNode(.shiftLeft, left, try self.parseAdd());
            } else if (self.acceptTag(.rshift)) {
                left = try self.binaryNode(.shiftRight, left, try self.parseAdd());
            } else break;
        }
        return left;
    }

    fn parseAdd(self: *Parser) Error!ast.Expr {
        var left = try self.parseMul();
        while (true) {
            if (self.acceptTag(.plus)) {
                left = try self.binaryNode(.add, left, try self.parseMul());
            } else if (self.acceptTag(.minus)) {
                left = try self.binaryNode(.subtract, left, try self.parseMul());
            } else break;
        }
        return left;
    }

    fn parseMul(self: *Parser) Error!ast.Expr {
        var left = try self.parseConcat();
        while (true) {
            if (self.acceptTag(.star)) {
                left = try self.binaryNode(.multiply, left, try self.parseConcat());
            } else if (self.acceptTag(.slash)) {
                left = try self.binaryNode(.divide, left, try self.parseConcat());
            } else if (self.acceptTag(.percent)) {
                left = try self.binaryNode(.modulo, left, try self.parseConcat());
            } else break;
        }
        return left;
    }

    fn parseConcat(self: *Parser) Error!ast.Expr {
        var left = try self.parseUnary();
        while (true) {
            if (self.acceptTag(.concat)) {
                left = try self.binaryNode(.concat, left, try self.parseUnary());
            } else if (self.acceptTag(.jsonArrow)) {
                left = try self.binaryNode(.jsonArrow, left, try self.parseUnary());
            } else if (self.acceptTag(.jsonArrowText)) {
                left = try self.binaryNode(.jsonArrowText, left, try self.parseUnary());
            } else break;
        }
        return left;
    }

    fn parseUnary(self: *Parser) Error!ast.Expr {
        if (self.acceptWord("not")) return self.unaryNode(.logicalNot, try self.parseUnary());
        if (self.acceptTag(.minus)) {
            const saved = self.index;
            var depth: usize = 0;
            while (self.current().tag == .lparen) : (depth += 1) _ = self.advance();
            if (self.current().tag == .number and common.isMinIntMagnitude(self.current().text)) {
                _ = self.advance();
                var closed: usize = 0;
                while (closed < depth and self.current().tag == .rparen) : (closed += 1) _ = self.advance();
                if (closed == depth) return .{ .literal = .{ .integer = std.math.minInt(i64) } };
            }
            self.index = saved;
            return self.unaryNode(.negate, try self.parseUnary());
        }
        if (self.acceptTag(.plus)) return self.unaryNode(.positive, try self.parseUnary());
        if (self.acceptTag(.tilde)) return self.unaryNode(.bitNot, try self.parseUnary());
        return self.parseLiteral();
    }

    fn parseCase(self: *Parser) !ast.Expr {
        var base: ?*const ast.Expr = null;
        errdefer if (base) |node| {
            common.freeParserExpr(self.allocator, node.*);
            self.allocator.destroy(node);
        };
        if (!(self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "when"))) {
            const baseNode = try self.allocator.create(ast.Expr);
            errdefer self.allocator.destroy(baseNode);
            baseNode.* = try self.parseExpr();
            base = baseNode;
        }
        var whens = std.ArrayList(ast.CaseWhen).empty;
        errdefer {
            for (whens.items) |item| {
                common.freeParserExpr(self.allocator, item.condition);
                common.freeParserExpr(self.allocator, item.result);
            }
            whens.deinit(self.allocator);
        }
        while (self.acceptWord("when")) {
            const condition = try self.parseExpr();
            errdefer common.freeParserExpr(self.allocator, condition);
            try self.requireWord("then");
            const result = try self.parseExpr();
            errdefer common.freeParserExpr(self.allocator, result);
            try whens.append(self.allocator, .{ .condition = condition, .result = result });
        }
        if (whens.items.len == 0) return Error.UnexpectedToken;
        var otherwise: ?*const ast.Expr = null;
        errdefer if (otherwise) |node| {
            common.freeParserExpr(self.allocator, node.*);
            self.allocator.destroy(node);
        };
        if (self.acceptWord("else")) {
            const elseNode = try self.allocator.create(ast.Expr);
            errdefer self.allocator.destroy(elseNode);
            elseNode.* = try self.parseExpr();
            otherwise = elseNode;
        }
        try self.requireWord("end");
        return .{ .caseExpr = .{ .base = base, .whens = try whens.toOwnedSlice(self.allocator), .otherwise = otherwise } };
    }

    fn parseReturning(self: *Parser) ![]const ast.Projection {
        if (!self.acceptWord("returning")) return &.{};
        var projections = std.ArrayList(ast.Projection).empty;
        errdefer {
            for (projections.items) |item| common.freeParserExpr(self.allocator, item.expr);
            projections.deinit(self.allocator);
        }
        while (true) {
            const expr = try self.parseExpr();
            var alias: ?[]const u8 = null;
            if (self.acceptWord("as")) {
                alias = try self.word();
            } else if (self.current().tag == .word and !std.ascii.eqlIgnoreCase(self.current().text, ";") and self.current().tag != .semicolon) {
                alias = try self.word();
            }
            try projections.append(self.allocator, .{ .expr = expr, .alias = alias });
            if (!self.acceptTag(.comma)) break;
        }
        // RETURNING output is capped at 2000 columns like SELECT.
        if (projections.items.len > limits.max_columns) return error.SqlTooBig;
        return try projections.toOwnedSlice(self.allocator);
    }

    fn parseInsert(self: *Parser) !ast.Statement {
        var conflict: ast.ConflictPolicy = .none;
        var upsertColumns: []const []const u8 = &.{};
        var upsertValues: []const ast.Expr = &.{};
        var upsertWhere: ?ast.Conditions = null;
        if (self.acceptWord("or")) {
            if (self.acceptWord("ignore")) conflict = .ignore else if (self.acceptWord("replace")) conflict = .replace else if (self.acceptWord("abort")) conflict = .abort else if (self.acceptWord("fail")) conflict = .fail else if (self.acceptWord("rollback")) conflict = .rollback else return Error.UnexpectedToken;
        }
        try self.requireWord("into");
        const table = try self.tableName();
        var columns = std.ArrayList([]const u8).empty;
        if (self.acceptTag(.lparen)) {
            while (true) {
                try columns.append(self.allocator, try self.word());
                if (!self.acceptTag(.comma)) break;
            }
            try self.requireTag(.rparen);
        }
        if (self.acceptWord("default")) {
            try self.requireWord("values");
            const emptyRow = try self.allocator.alloc(ast.Expr, 0);
            var defaultRows = try self.allocator.alloc([]const ast.Expr, 1);
            defaultRows[0] = emptyRow;
            const returning = try self.parseReturning();
            return .{ .insert = .{ .table = table, .columns = try columns.toOwnedSlice(self.allocator), .rows = defaultRows, .conflict = conflict, .returning = returning } };
        }
        if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
            const selectStart = self.current().position;
            _ = self.advance();
            var query = try self.parseSelect();
            defer ast.deinit(self.allocator, &query);
            const selectEnd = self.current().position;
            const emptyRows = try self.allocator.alloc([]const ast.Expr, 0);
            var conflictTargetColumns = std.ArrayList([]const u8).empty;
            var conflictTargetWhere: ?ast.Conditions = null;
            if (self.acceptWord("on")) {
                try self.requireWord("conflict");
                if (self.acceptTag(.lparen)) {
                    while (true) {
                        try conflictTargetColumns.append(self.allocator, try self.word());
                        if (!self.acceptTag(.comma)) break;
                    }
                    try self.requireTag(.rparen);
                }
                if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "where")) conflictTargetWhere = try self.parseCondition();
                try self.requireWord("do");
                if (self.acceptWord("nothing")) {
                    conflict = .ignore;
                } else {
                    try self.requireWord("update");
                    try self.requireWord("set");
                    var names = std.ArrayList([]const u8).empty;
                    var expressions = std.ArrayList(ast.Expr).empty;
                    while (true) {
                        try names.append(self.allocator, try self.word());
                        try self.requireTag(.equal);
                        try expressions.append(self.allocator, try self.parseExpr());
                        if (!self.acceptTag(.comma)) break;
                    }
                    upsertColumns = try names.toOwnedSlice(self.allocator);
                    upsertValues = try expressions.toOwnedSlice(self.allocator);
                    conflict = .update;
                    if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "where")) upsertWhere = try self.parseCondition();
                }
            }
            const returning = try self.parseReturning();
            return .{ .insert = .{ .table = table, .columns = try columns.toOwnedSlice(self.allocator), .rows = emptyRows, .selectSql = try self.copy(self.source[selectStart..selectEnd]), .conflict = conflict, .conflictTargetColumns = try conflictTargetColumns.toOwnedSlice(self.allocator), .conflictTargetWhere = conflictTargetWhere, .upsertColumns = upsertColumns, .upsertValues = upsertValues, .upsertWhere = upsertWhere, .returning = returning } };
        }
        try self.requireWord("values");
        var rows = std.ArrayList([]const ast.Expr).empty;
        while (true) {
            try self.requireTag(.lparen);
            var row = std.ArrayList(ast.Expr).empty;
            while (true) {
                try row.append(self.allocator, try self.parseExpr());
                if (!self.acceptTag(.comma)) break;
            }
            try self.requireTag(.rparen);
            try rows.append(self.allocator, try row.toOwnedSlice(self.allocator));
            if (!self.acceptTag(.comma)) break;
        }
        var conflictTargetColumns = std.ArrayList([]const u8).empty;
        var conflictTargetWhere: ?ast.Conditions = null;
        if (self.acceptWord("on")) {
            try self.requireWord("conflict");
            if (self.acceptTag(.lparen)) {
                while (true) {
                    try conflictTargetColumns.append(self.allocator, try self.word());
                    if (!self.acceptTag(.comma)) break;
                }
                try self.requireTag(.rparen);
            }
            if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "where")) conflictTargetWhere = try self.parseCondition();
            try self.requireWord("do");
            if (self.acceptWord("nothing")) {
                conflict = .ignore;
            } else {
                try self.requireWord("update");
                try self.requireWord("set");
                var names = std.ArrayList([]const u8).empty;
                var expressions = std.ArrayList(ast.Expr).empty;
                while (true) {
                    try names.append(self.allocator, try self.word());
                    try self.requireTag(.equal);
                    try expressions.append(self.allocator, try self.parseExpr());
                    if (!self.acceptTag(.comma)) break;
                }
                upsertColumns = try names.toOwnedSlice(self.allocator);
                upsertValues = try expressions.toOwnedSlice(self.allocator);
                conflict = .update;
                if (self.current().tag == .word and std.ascii.eqlIgnoreCase(self.current().text, "where")) upsertWhere = try self.parseCondition();
            }
        }
        const returning = try self.parseReturning();
        return .{ .insert = .{ .table = table, .columns = try columns.toOwnedSlice(self.allocator), .rows = try rows.toOwnedSlice(self.allocator), .conflict = conflict, .conflictTargetColumns = try conflictTargetColumns.toOwnedSlice(self.allocator), .conflictTargetWhere = conflictTargetWhere, .upsertColumns = upsertColumns, .upsertValues = upsertValues, .upsertWhere = upsertWhere, .returning = returning } };
    }

    fn parseCondition(self: *Parser) anyerror!?ast.Conditions {
        if (!self.acceptWord("where")) return null;
        return try self.parseConditionRest();
    }

    fn parseConditionRest(self: *Parser) anyerror!?ast.Conditions {
        var conditions = std.ArrayList(ast.Condition).empty;
        var joinOr = false;
        while (true) {
            var leadingNot = false;
            if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "not") and self.index + 1 < self.tokens.len) {
                const next = self.tokens[self.index + 1];
                if (next.tag == .word and (std.ascii.eqlIgnoreCase(next.text, "exists") or std.ascii.eqlIgnoreCase(next.text, "like") or std.ascii.eqlIgnoreCase(next.text, "glob") or std.ascii.eqlIgnoreCase(next.text, "regexp") or std.ascii.eqlIgnoreCase(next.text, "match") or std.ascii.eqlIgnoreCase(next.text, "between") or std.ascii.eqlIgnoreCase(next.text, "in"))) {} else if (!(next.tag == .word and std.ascii.eqlIgnoreCase(next.text, "exists"))) {
                    _ = self.advance();
                    leadingNot = true;
                    if (self.acceptTag(.lparen)) {
                        const inner = try self.parseExpr();
                        try self.requireTag(.rparen);
                        try conditions.append(self.allocator, .{ .column = "", .op = .equal, .value = inner, .leftExpr = .{ .literal = .{ .integer = 0 } }, .joinOr = joinOr, .negated = false });
                        if (self.acceptWord("or")) {
                            joinOr = true;
                        } else if (self.acceptWord("and")) {
                            joinOr = false;
                        } else break;
                        continue;
                    }
                }
            }
            if (self.acceptWord("not")) {
                if (self.acceptWord("exists")) {
                    try self.requireTag(.lparen);
                    const start = self.current().position;
                    try self.requireWord("select");
                    var subquery = try self.parseSelect();
                    defer ast.deinit(self.allocator, &subquery);
                    const end = self.current().position;
                    try self.requireTag(.rparen);
                    try conditions.append(self.allocator, .{ .column = "", .op = .notExists, .value = .{ .literal = .null }, .subquery = try self.copy(self.source[start..end]), .joinOr = joinOr, .negated = leadingNot });
                } else {
                    return Error.UnexpectedToken;
                }
            } else if (self.acceptWord("exists")) {
                try self.requireTag(.lparen);
                const start = self.current().position;
                try self.requireWord("select");
                var subquery = try self.parseSelect();
                defer ast.deinit(self.allocator, &subquery);
                const end = self.current().position;
                try self.requireTag(.rparen);
                try conditions.append(self.allocator, .{ .column = "", .op = .exists, .value = .{ .literal = .null }, .subquery = try self.copy(self.source[start..end]), .joinOr = joinOr, .negated = leadingNot });
            } else {
                var leftExpr: ?ast.Expr = null;
                var column: []const u8 = undefined;
                if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "case")) {
                    _ = self.advance();
                    leftExpr = try self.parseCase();
                    column = "";
                } else if (self.acceptTag(.lparen)) {
                    leftExpr = try self.parseExpr();
                    try self.requireTag(.rparen);
                    column = "";
                } else if (self.current().tag == .word and self.index + 1 < self.tokens.len and self.tokens[self.index + 1].tag == .lparen) {
                    leftExpr = try self.parseLiteral();
                    column = "";
                } else if (self.current().tag == .number or self.current().tag == .string) {
                    leftExpr = try self.parseLiteral();
                    column = "";
                } else if (self.current().tag == .word and !self.current().quoted and (std.ascii.eqlIgnoreCase(self.current().text, "null") or std.ascii.eqlIgnoreCase(self.current().text, "true") or std.ascii.eqlIgnoreCase(self.current().text, "false"))) {
                    // Bare NULL/TRUE/FALSE are literals, never column names.
                    const keyword = self.advance().text;
                    leftExpr = if (std.ascii.eqlIgnoreCase(keyword, "null")) .{ .literal = .null } else if (std.ascii.eqlIgnoreCase(keyword, "true")) .{ .literal = .{ .integer = 1 } } else .{ .literal = .{ .integer = 0 } };
                    column = "";
                } else {
                    const qualified = try self.qualifiedName();
                    column = if (qualified.table.len == 0) qualified.column else blk: {
                        const combined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ qualified.table, qualified.column });
                        defer self.allocator.free(combined);
                        break :blk try self.copy(combined);
                    };
                }
                var collate: ?[]const u8 = null;
                if (self.acceptWord("collate")) collate = try self.word();
                if (self.acceptWord("is")) {
                    const isNot = self.acceptWord("not");
                    if (self.acceptWord("null")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = if (isNot) .isNotNull else .isNull, .value = .{ .literal = .null }, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("distinct")) {
                        try self.requireWord("from");
                        try conditions.append(self.allocator, .{ .column = column, .op = if (isNot) .isNotDistinct else .isDistinct, .value = try self.parseCmp(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("true")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = if (isNot) .isNotTrue else .isTrue, .value = .{ .literal = .null }, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("false")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = if (isNot) .isNotFalse else .isFalse, .value = .{ .literal = .null }, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else {
                        try conditions.append(self.allocator, .{ .column = column, .op = if (isNot) .isNotValue else .isValue, .value = try self.parseCmp(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    }
                } else if (self.acceptWord("between")) {
                    var lower = try self.parseCmp();
                    lower = try self.parseCollateSuffix(lower);
                    try self.requireWord("and");
                    var upper = try self.parseCmp();
                    upper = try self.parseCollateSuffix(upper);
                    try conditions.append(self.allocator, .{ .column = column, .op = .between, .value = lower, .value2 = upper, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                } else if (self.acceptWord("not")) {
                    if (self.acceptWord("like")) {
                        const pattern = try self.parseCmp();
                        try conditions.append(self.allocator, .{ .column = column, .op = .notLike, .value = pattern, .escape = try self.parseEscape(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("glob")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = .notGlob, .value = try self.parseCmp(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("regexp")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = .notRegexp, .value = try self.parseCmp(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("match")) {
                        try conditions.append(self.allocator, .{ .column = column, .op = .notMatch, .value = try self.parseCmp(), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else if (self.acceptWord("between")) {
                        var lower = try self.parseCmp();
                        lower = try self.parseCollateSuffix(lower);
                        try self.requireWord("and");
                        var upper = try self.parseCmp();
                        upper = try self.parseCollateSuffix(upper);
                        try conditions.append(self.allocator, .{ .column = column, .op = .notBetween, .value = lower, .value2 = upper, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else {
                        try self.requireWord("in");
                        try self.requireTag(.lparen);
                        if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
                            const start = self.current().position;
                            try self.requireWord("select");
                            var subquery = self.parseSelectOrCompound() catch |err| return common.asParserError(err);
                            defer ast.deinit(self.allocator, &subquery);
                            const end = self.current().position;
                            try self.requireTag(.rparen);
                            try conditions.append(self.allocator, .{ .column = column, .op = .notIn, .value = .{ .literal = .null }, .subquery = try self.copy(self.source[start..end]), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                        } else {
                            var values = std.ArrayList(ast.Expr).empty;
                            errdefer {
                                for (values.items) |item| common.freeParserExpr(self.allocator, item);
                                values.deinit(self.allocator);
                            }
                            while (true) {
                                try values.append(self.allocator, try self.parseCmp());
                                if (!self.acceptTag(.comma)) break;
                            }
                            try self.requireTag(.rparen);
                            try conditions.append(self.allocator, .{ .column = column, .op = .notIn, .value = .{ .literal = .null }, .listValues = try values.toOwnedSlice(self.allocator), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                        }
                    }
                } else if (self.acceptWord("in")) {
                    try self.requireTag(.lparen);
                    if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "select")) {
                        const start = self.current().position;
                        try self.requireWord("select");
                        var subquery = self.parseSelectOrCompound() catch |err| return common.asParserError(err);
                        defer ast.deinit(self.allocator, &subquery);
                        const end = self.current().position;
                        try self.requireTag(.rparen);
                        try conditions.append(self.allocator, .{ .column = column, .op = .in, .value = .{ .literal = .null }, .subquery = try self.copy(self.source[start..end]), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    } else {
                        var values = std.ArrayList(ast.Expr).empty;
                        errdefer {
                            for (values.items) |item| common.freeParserExpr(self.allocator, item);
                            values.deinit(self.allocator);
                        }
                        while (true) {
                            try values.append(self.allocator, try self.parseCmp());
                            if (!self.acceptTag(.comma)) break;
                        }
                        try self.requireTag(.rparen);
                        try conditions.append(self.allocator, .{ .column = column, .op = .in, .value = .{ .literal = .null }, .listValues = try values.toOwnedSlice(self.allocator), .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                    }
                } else if (self.acceptTag(.equal)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .equal, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptTag(.notEqual)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .notEqual, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptTag(.less)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .less, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptTag(.lessEqual)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .lessEqual, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptTag(.greater)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .greater, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptTag(.greaterEqual)) {
                    const pattern = try self.parseCmp();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    try conditions.append(self.allocator, .{ .column = column, .op = .greaterEqual, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = tailCollate orelse collate });
                } else if (self.acceptWord("like")) {
                    const pattern = try self.parseCmp();
                    const escape: ?ast.Expr = try self.parseEscape();
                    var tailCollate: ?[]const u8 = null;
                    if (self.acceptWord("collate")) tailCollate = try self.word();
                    const useCollate = tailCollate orelse collate;
                    try conditions.append(self.allocator, .{ .column = column, .op = .like, .value = pattern, .escape = escape, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = useCollate });
                } else if (self.acceptWord("glob")) {
                    const pattern = try self.parseCmp();
                    try conditions.append(self.allocator, .{ .column = column, .op = .glob, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                } else if (self.acceptWord("regexp")) {
                    const pattern = try self.parseCmp();
                    try conditions.append(self.allocator, .{ .column = column, .op = .regexp, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                } else if (self.acceptWord("match")) {
                    const pattern = try self.parseCmp();
                    try conditions.append(self.allocator, .{ .column = column, .op = .match, .value = pattern, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                } else {
                    try conditions.append(self.allocator, .{ .column = column, .op = .isTrue, .value = .{ .literal = .null }, .joinOr = joinOr, .leftExpr = leftExpr, .negated = leadingNot, .collate = collate });
                }
            }
            if (self.acceptWord("or")) {
                joinOr = true;
            } else if (self.acceptWord("and")) {
                joinOr = false;
            } else break;
        }
        return try conditions.toOwnedSlice(self.allocator);
    }

    fn parseEscape(self: *Parser) !?ast.Expr {
        if (!self.acceptWord("escape")) return null;
        return try self.parseCmp();
    }

    fn parseSelect(self: *Parser) !ast.Statement {
        var projections = std.ArrayList(ast.Projection).empty;
        errdefer {
            for (projections.items) |item| common.freeParserExpr(self.allocator, item.expr);
            projections.deinit(self.allocator);
        }
        const distinct = self.acceptWord("distinct");
        if (!distinct) _ = self.acceptWord("all");
        while (true) {
            if (self.current().tag == .word and !self.current().quoted and std.ascii.eqlIgnoreCase(self.current().text, "from")) return Error.UnexpectedToken;
            const expr = try self.parseExpr();
            var alias: ?[]const u8 = null;
            if (self.acceptWord("as")) {
                alias = try self.word();
            } else if (self.current().tag == .word and (self.current().quoted or !common.isReservedQueryKeyword(self.current().text)) and self.current().tag != .semicolon and (self.current().quoted or !std.ascii.eqlIgnoreCase(self.current().text, "from"))) {
                alias = try self.word();
            }
            try projections.append(self.allocator, .{ .expr = expr, .alias = alias });
            if (!self.acceptTag(.comma)) break;
        }
        // SELECT output is capped at 2000 columns (`SELECT *` expands
        // later against live tables, validated at CREATE TABLE time).
        if (projections.items.len > limits.max_columns) return error.SqlTooBig;
        var table: ?[]const u8 = null;
        var tableAlias: ?[]const u8 = null;
        var fromSubquery: ?[]const u8 = null;
        if (self.acceptWord("from")) {
            if (self.acceptTag(.lparen)) {
                const subStart = self.current().position;
                try self.requireWord("select");
                var subStmt = try self.parseSelectOrCompound();
                ast.deinit(self.allocator, &subStmt);
                try self.requireTag(.rparen);
                const subEnd = self.tokens[self.index - 1].position;
                fromSubquery = try self.copy(std.mem.trim(u8, self.source[subStart..subEnd], " \t\r\n"));
                if (self.acceptWord("as")) {
                    tableAlias = try self.word();
                } else if (self.current().tag == .word and (self.current().quoted or !common.isReservedQueryKeyword(self.current().text)) and self.current().tag != .semicolon) {
                    tableAlias = try self.word();
                }
                table = tableAlias orelse "__subquery__";
            } else {
                table = try self.tableName();
                if (self.acceptWord("as")) {
                    tableAlias = try self.word();
                } else if (self.current().tag == .word and (self.current().quoted or !common.isReservedQueryKeyword(self.current().text)) and self.current().tag != .semicolon) {
                    tableAlias = try self.word();
                }
            }
        }
        var joins = std.ArrayList(ast.Join).empty;
        defer joins.deinit(self.allocator);
        if (table != null) {
            while (true) {
                const natural = self.acceptWord("natural");
                var kind: ?ast.JoinKind = null;
                if (self.acceptWord("inner")) {
                    kind = .inner;
                } else if (self.acceptWord("left")) {
                    _ = self.acceptWord("outer");
                    kind = .left;
                } else if (self.acceptWord("right")) {
                    _ = self.acceptWord("outer");
                    kind = .right;
                } else if (self.acceptWord("full")) {
                    _ = self.acceptWord("outer");
                    kind = .full;
                } else if (self.acceptWord("cross")) {
                    kind = .cross;
                }
                if (kind == null and !natural and !self.acceptWord("join")) break;
                _ = self.acceptWord("join");
                const joinedTable = try self.tableName();
                var joinedAlias: ?[]const u8 = null;
                if (self.acceptWord("as")) {
                    joinedAlias = try self.word();
                } else if (self.current().tag == .word and (self.current().quoted or !common.isReservedQueryKeyword(self.current().text)) and self.current().tag != .semicolon) {
                    joinedAlias = try self.word();
                }
                const effectiveKind: ast.JoinKind = kind orelse .inner;
                if (effectiveKind != .cross and !natural) {
                    if (self.acceptWord("using")) {
                        try self.requireTag(.lparen);
                        var usingCols = std.ArrayList([]const u8).empty;
                        defer usingCols.deinit(self.allocator);
                        while (true) {
                            try usingCols.append(self.allocator, try self.word());
                            if (!self.acceptTag(.comma)) break;
                        }
                        try self.requireTag(.rparen);
                        if (usingCols.items.len == 1) {
                            const usingCol = usingCols.items[0];
                            try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = table.?, .leftColumn = usingCol, .rightTable = joinedTable, .rightColumn = usingCol, .mergeOutput = true });
                        } else {
                            const owned = try usingCols.toOwnedSlice(self.allocator);
                            try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = table.?, .leftColumn = "", .rightTable = joinedTable, .rightColumn = "", .mergeOutput = true, .usingColumns = owned });
                        }
                    } else {
                        try self.requireWord("on");
                        const onConditions = (try self.parseConditionRest()) orelse return Error.InvalidSql;
                        errdefer ast.freeConditions(self.allocator, onConditions);
                        // Lower a single `a.x = b.y` equality onto the pair fast path.
                        if (onConditions.len == 1 and onConditions[0].op == .equal and onConditions[0].leftExpr == null and onConditions[0].column.len != 0 and onConditions[0].value == .identifier and onConditions[0].tableScan == null and onConditions[0].listValues.len == 0 and onConditions[0].escape == null and onConditions[0].value2 == null and !onConditions[0].negated and onConditions[0].collate == null and !onConditions[0].joinOr) {
                            const leftCol = onConditions[0].column;
                            const rightId = onConditions[0].value.identifier;
                            if (std.mem.indexOfScalar(u8, leftCol, '.') != null and std.mem.indexOfScalar(u8, rightId, '.') != null) {
                                const li = std.mem.lastIndexOfScalar(u8, leftCol, '.').?;
                                const ri = std.mem.lastIndexOfScalar(u8, rightId, '.').?;
                                const leftTable = leftCol[0..li];
                                const leftColumn = leftCol[li + 1 ..];
                                const rightTable = rightId[0..ri];
                                const rightColumn = rightId[ri + 1 ..];
                                ast.freeConditions(self.allocator, onConditions);
                                try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = leftTable, .leftColumn = leftColumn, .rightTable = rightTable, .rightColumn = rightColumn });
                            } else {
                                try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = "", .leftColumn = "", .rightTable = "", .rightColumn = "", .onExpr = onConditions });
                            }
                        } else {
                            try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = "", .leftColumn = "", .rightTable = "", .rightColumn = "", .onExpr = onConditions });
                        }
                    }
                } else {
                    try joins.append(self.allocator, .{ .kind = effectiveKind, .table = joinedTable, .tableAlias = joinedAlias, .leftTable = "", .leftColumn = "", .rightTable = "", .rightColumn = "", .mergeOutput = natural });
                }
            }
        }
        const condition = try self.parseCondition();
        var groupBy: ?[]const u8 = null;
        var groupByExprs: []const ast.Expr = &.{};
        if (self.acceptWord("group")) {
            try self.requireWord("by");
            var exprs = std.ArrayList(ast.Expr).empty;
            errdefer {
                for (exprs.items) |expr| common.freeParserExpr(self.allocator, expr);
                exprs.deinit(self.allocator);
            }
            while (true) {
                try exprs.append(self.allocator, try self.parseExpr());
                if (!self.acceptTag(.comma)) break;
            }
            groupByExprs = try exprs.toOwnedSlice(self.allocator);
            // Backward-compatible single simple/qualified identifier also
            // fills the legacy `groupBy` field used by existing paths/tests.
            if (groupByExprs.len == 1 and groupByExprs[0] == .identifier) {
                groupBy = groupByExprs[0].identifier;
            }
        }
        var havingItems = std.ArrayList(ast.HavingItem).empty;
        errdefer {
            for (havingItems.items) |item| {
                common.freeParserExpr(self.allocator, item.left);
                common.freeParserExpr(self.allocator, item.right);
            }
            havingItems.deinit(self.allocator);
        }
        if (self.acceptWord("having")) {
            var joinOr = false;
            while (true) {
                const left = try self.parseBitOr();
                var op: ast.CompareOp = .isTrue;
                var right: ast.Expr = .{ .literal = .null };
                if (self.acceptTag(.equal)) {
                    op = .equal;
                    right = try self.parseBitOr();
                } else if (self.acceptTag(.notEqual)) {
                    op = .notEqual;
                    right = try self.parseBitOr();
                } else if (self.acceptTag(.less)) {
                    op = .less;
                    right = try self.parseBitOr();
                } else if (self.acceptTag(.lessEqual)) {
                    op = .lessEqual;
                    right = try self.parseBitOr();
                } else if (self.acceptTag(.greater)) {
                    op = .greater;
                    right = try self.parseBitOr();
                } else if (self.acceptTag(.greaterEqual)) {
                    op = .greaterEqual;
                    right = try self.parseBitOr();
                } else if (self.acceptWord("is")) {
                    const isNot = self.acceptWord("not");
                    if (self.acceptWord("null")) {
                        op = if (isNot) .isNotNull else .isNull;
                    } else if (self.acceptWord("distinct")) {
                        try self.requireWord("from");
                        op = if (isNot) .isNotDistinct else .isDistinct;
                        right = try self.parseBitOr();
                    } else if (self.acceptWord("true")) {
                        op = if (isNot) .isNotTrue else .isTrue;
                    } else if (self.acceptWord("false")) {
                        op = if (isNot) .isNotFalse else .isFalse;
                    } else {
                        op = if (isNot) .isNotValue else .isValue;
                        right = try self.parseBitOr();
                    }
                }
                try havingItems.append(self.allocator, .{ .left = left, .op = op, .right = right, .joinOr = joinOr });
                if (self.acceptWord("or")) {
                    joinOr = true;
                } else if (self.acceptWord("and")) {
                    joinOr = false;
                } else break;
            }
        }
        var having: ?ast.Having = null;
        errdefer if (having) |items| {
            for (items) |item| {
                common.freeParserExpr(self.allocator, item.left);
                common.freeParserExpr(self.allocator, item.right);
            }
            self.allocator.free(items);
        };
        if (havingItems.items.len != 0) having = try havingItems.toOwnedSlice(self.allocator);
        // WINDOW clause (after HAVING, before ORDER BY). Definitions resolve
        // left to right so later names may build on earlier ones; every
        // `OVER name` use in the projections/having/where is expanded into
        // a full spec copy, then the definitions are freed.
        var namedWindows = std.ArrayList(NamedWindowDef).empty;
        defer {
            for (namedWindows.items) |def| common.freeWindowSpec(self, def.spec);
            namedWindows.deinit(self.allocator);
        }
        if (self.acceptWord("window")) {
            while (true) {
                const defName = try self.word();
                try self.requireWord("as");
                var spec = try self.parseWindowSpec();
                errdefer common.freeWindowSpec(self, spec);
                if (spec.base) |baseName| {
                    const base = common.findNamedWindow(namedWindows.items, baseName) orelse return Error.InvalidSql;
                    const overlay = spec;
                    spec = try common.resolveWindowBase(self, overlay, base);
                }
                try namedWindows.append(self.allocator, .{ .name = defName, .spec = spec });
                if (!self.acceptTag(.comma)) break;
            }
            if (self.acceptWord("window")) return Error.InvalidSql;
        }
        for (projections.items) |*proj| {
            try common.resolveWindowRefs(self, &proj.expr, namedWindows.items);
        }
        if (having) |arms| {
            for (0..arms.len) |idx| {
                const item: *ast.HavingItem = @constCast(&arms[idx]);
                try common.resolveWindowRefs(self, &item.left, namedWindows.items);
                try common.resolveWindowRefs(self, &item.right, namedWindows.items);
            }
        }
        if (condition) |conds| try common.resolveWindowRefsInConditions(self, conds, namedWindows.items);
        var orders = std.ArrayList(ast.Order).empty;
        errdefer orders.deinit(self.allocator);
        if (self.acceptWord("order")) {
            try self.requireWord("by");
            while (true) {
                var orderColumn = try self.identifierOrNumber();
                while (self.acceptTag(.dot)) {
                    const orderPart = try self.word();
                    const combined = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ orderColumn, orderPart });
                    defer self.allocator.free(combined);
                    orderColumn = try self.copy(combined);
                }
                // Reference order is COLLATE then direction; also accept the
                // swapped form so hand-written queries are not brittle.
                var descending = self.acceptWord("desc");
                if (!descending) _ = self.acceptWord("asc");
                const orderCollate: ?[]const u8 = if (self.acceptWord("collate")) try self.word() else null;
                if (!descending) descending = self.acceptWord("desc");
                if (!descending) _ = self.acceptWord("asc");
                var orderNullsFirst: ?bool = null;
                if (self.acceptWord("nulls")) {
                    if (self.acceptWord("first")) {
                        orderNullsFirst = true;
                    } else if (self.acceptWord("last")) {
                        orderNullsFirst = false;
                    } else return Error.UnexpectedToken;
                }
                try orders.append(self.allocator, .{ .column = orderColumn, .descending = descending, .collate = orderCollate, .nullsFirst = orderNullsFirst });
                if (!self.acceptTag(.comma)) break;
            }
        }
        return .{ .select = .{ .projections = try projections.toOwnedSlice(self.allocator), .table = table, .tableAlias = tableAlias, .fromSubquery = fromSubquery, .joins = if (joins.items.len == 0) &.{} else try joins.toOwnedSlice(self.allocator), .condition = condition, .groupBy = groupBy, .groupByExprs = groupByExprs, .having = having, .orders = try orders.toOwnedSlice(self.allocator), .limit = null, .offset = null, .distinct = distinct } };
    }

    fn branchOrderStart(self: *Parser, endIndex: usize) ?usize {
        var j = endIndex;
        if (j == 0) return null;
        j -= 1;
        // Walk back over `key [ASC|DESC] (, key [ASC|DESC])*`, where each key
        // is a word/number with optional dotted qualifiers, then expect BY.
        // Quoted words are identifiers, never the ORDER/BY/ASC/DESC keywords.
        while (true) {
            if (self.tokens[j].tag == .word and !self.tokens[j].quoted and (std.ascii.eqlIgnoreCase(self.tokens[j].text, "desc") or std.ascii.eqlIgnoreCase(self.tokens[j].text, "asc"))) {
                if (j == 0) return null;
                j -= 1;
            }
            if (self.tokens[j].tag != .word and self.tokens[j].tag != .number) return null;
            while (j >= 2 and self.tokens[j - 1].tag == .dot and self.tokens[j - 2].tag == .word) j -= 2;
            if (j == 0) return null;
            j -= 1;
            if (self.tokens[j].tag == .comma) {
                if (j == 0) return null;
                j -= 1;
                continue;
            }
            if (self.tokens[j].tag != .word or self.tokens[j].quoted or !std.ascii.eqlIgnoreCase(self.tokens[j].text, "by")) return null;
            if (j == 0) return null;
            j -= 1;
            if (self.tokens[j].tag != .word or self.tokens[j].quoted or !std.ascii.eqlIgnoreCase(self.tokens[j].text, "order")) return null;
            return j;
        }
    }

    fn parseSelectOrCompound(self: *Parser) anyerror!ast.Statement {
        const startPos = self.tokens[self.index - 1].position;
        var selectStmt = try self.parseSelect();
        errdefer ast.deinit(self.allocator, &selectStmt);
        var hasCompound = false;
        var lastOp: ast.CompoundOp = .unionOp;
        var leftEnd: usize = 0;
        var rightStart: usize = 0;
        var rightEnd: usize = 0;
        var pendingBranchHadOrder = selectStmt.select.orders.len != 0;
        var lastBranchOrders: []const ast.Order = &.{};
        var lastBranchOrderStart: ?usize = null;
        var terms: usize = 1;
        while (true) {
            const op: ast.CompoundOp = if (self.acceptWord("union"))
                (if (self.acceptWord("all")) .unionAllOp else .unionOp)
            else if (self.acceptWord("intersect"))
                .intersectOp
            else if (self.acceptWord("except"))
                .exceptOp
            else
                break;

            if (pendingBranchHadOrder) return Error.InvalidSql;
            hasCompound = true;
            terms += 1;
            // Compound SELECTs cap at 500 UNION/INTERSECT/EXCEPT terms.
            if (terms > limits.max_compound_terms) return error.SqlTooBig;
            lastOp = op;
            leftEnd = self.tokens[self.index - if (op == .unionAllOp) @as(usize, 2) else @as(usize, 1)].position;
            rightStart = self.current().position;
            try self.requireWord("select");
            var nextStmt = try self.parseSelect();
            pendingBranchHadOrder = nextStmt.select.orders.len != 0;
            if (nextStmt.select.orders.len != 0) {
                lastBranchOrderStart = self.branchOrderStart(self.index) orelse return Error.InvalidSql;
                lastBranchOrders = try self.allocator.dupe(ast.Order, nextStmt.select.orders);
            }
            ast.deinit(self.allocator, &nextStmt);
            rightEnd = self.current().position;
        }
        var limit: ?usize = null;
        var offset: ?usize = null;
        var limitExpr: ?ast.Expr = null;
        var offsetExpr: ?ast.Expr = null;
        errdefer if (limitExpr) |expr| common.freeParserExpr(self.allocator, expr);
        errdefer if (offsetExpr) |expr| common.freeParserExpr(self.allocator, expr);
        if (self.acceptWord("limit")) {
            // `LIMIT a, b` means LIMIT b OFFSET a (SQLite comma form).
            const first = try self.parseExpr();
            if (self.acceptTag(.comma)) {
                const second = try self.parseExpr();
                offsetExpr = first;
                limitExpr = second;
                limit = literalLimit(second);
                offset = literalLimit(first);
                if (limitExpr != null and limit != null) {
                    common.freeParserExpr(self.allocator, limitExpr.?);
                    limitExpr = null;
                }
                if (offsetExpr != null and offset != null) {
                    common.freeParserExpr(self.allocator, offsetExpr.?);
                    offsetExpr = null;
                }
            } else {
                limit = literalLimit(first);
                if (limit == null) {
                    limitExpr = first;
                } else {
                    common.freeParserExpr(self.allocator, first);
                }
            }
        }
        if (self.acceptWord("offset")) {
            const expr = try self.parseExpr();
            offset = literalLimit(expr);
            if (offset == null) {
                offsetExpr = expr;
            } else {
                common.freeParserExpr(self.allocator, expr);
            }
        }
        if (hasCompound) {
            if (lastBranchOrderStart) |orderStart| rightEnd = self.tokens[orderStart].position;
            ast.deinit(self.allocator, &selectStmt);
            errdefer if (lastBranchOrders.len != 0) self.allocator.free(lastBranchOrders);
            return .{ .compoundSelect = .{
                .leftSql = try self.copy(std.mem.trim(u8, self.source[startPos..leftEnd], " \t\r\n")),
                .op = lastOp,
                .rightSql = try self.copy(std.mem.trim(u8, self.source[rightStart..rightEnd], " \t\r\n")),
                .orders = lastBranchOrders,
                .limit = limit,
                .offset = offset,
                .limitExpr = limitExpr,
                .offsetExpr = offsetExpr,
            } };
        }
        selectStmt.select.limit = limit;
        selectStmt.select.offset = offset;
        selectStmt.select.limitExpr = limitExpr;
        selectStmt.select.offsetExpr = offsetExpr;
        return selectStmt;
    }

    /// Extract a non-negative integer LIMIT/OFFSET literal, else null.
    fn literalLimit(expr: ast.Expr) ?usize {
        return switch (expr) {
            .literal => |v| switch (v) {
                .integer => |i| if (i >= 0) @intCast(i) else null,
                .real => |r| if (r >= 0 and r == std.math.trunc(r) and r <= @as(f64, @floatFromInt(std.math.maxInt(usize)))) @intCast(@as(i64, @intFromFloat(r))) else null,
                else => null,
            },
            else => null,
        };
    }

    fn parseUpdate(self: *Parser) !ast.Statement {
        var updateConflict: ast.ConflictPolicy = .none;
        if (self.acceptWord("or")) {
            if (self.acceptWord("ignore")) updateConflict = .ignore else if (self.acceptWord("replace")) updateConflict = .replace else if (self.acceptWord("abort")) updateConflict = .abort else if (self.acceptWord("fail")) updateConflict = .fail else if (self.acceptWord("rollback")) updateConflict = .rollback else return Error.UnexpectedToken;
        }
        const table = try self.tableName();
        try self.requireWord("set");
        var columns = std.ArrayList([]const u8).empty;
        var values = std.ArrayList(ast.Expr).empty;
        while (true) {
            try columns.append(self.allocator, try self.word());
            try self.requireTag(.equal);
            try values.append(self.allocator, try self.parseExpr());
            if (!self.acceptTag(.comma)) break;
        }
        var from: ?ast.UpdateFrom = null;
        var condition: ?ast.Conditions = null;
        if (self.acceptWord("from")) {
            const sourceTable = try self.tableName();
            try self.requireWord("where");
            const pairStart = self.index;
            if (self.tryParseUpdatePair()) |pair| {
                if (self.acceptWord("and")) {
                    condition = try self.parseConditionRest();
                    from = .{ .table = sourceTable, .leftTable = pair.leftTable, .leftColumn = pair.leftColumn, .rightTable = pair.rightTable, .rightColumn = pair.rightColumn };
                } else {
                    const next = self.current();
                    const done = next.tag == .eof or next.tag == .semicolon or (next.tag == .word and std.ascii.eqlIgnoreCase(next.text, "returning"));
                    if (done) {
                        from = .{ .table = sourceTable, .leftTable = pair.leftTable, .leftColumn = pair.leftColumn, .rightTable = pair.rightTable, .rightColumn = pair.rightColumn };
                    } else {
                        self.index = pairStart;
                        from = .{ .table = sourceTable, .leftTable = "", .leftColumn = "", .rightTable = "", .rightColumn = "" };
                        condition = try self.parseConditionRest();
                    }
                }
            } else {
                from = .{ .table = sourceTable, .leftTable = "", .leftColumn = "", .rightTable = "", .rightColumn = "" };
                condition = try self.parseConditionRest();
            }
        } else condition = try self.parseCondition();
        const returning = try self.parseReturning();
        return .{ .update = .{ .table = table, .columns = try columns.toOwnedSlice(self.allocator), .values = try values.toOwnedSlice(self.allocator), .condition = condition, .from = from, .conflict = updateConflict, .returning = returning } };
    }

    fn tryParseUpdatePair(self: *Parser) ?struct { leftTable: []const u8, leftColumn: []const u8, rightTable: []const u8, rightColumn: []const u8 } {
        const saved = self.index;
        const left = self.qualifiedName() catch {
            self.index = saved;
            return null;
        };
        if (!self.acceptTag(.equal)) {
            self.index = saved;
            return null;
        }
        const right = self.qualifiedName() catch {
            self.index = saved;
            return null;
        };
        if (right.table.len == 0) {
            self.index = saved;
            return null;
        }
        return .{ .leftTable = left.table, .leftColumn = left.column, .rightTable = right.table, .rightColumn = right.column };
    }

    fn parseDelete(self: *Parser) !ast.Statement {
        try self.requireWord("from");
        const table = try self.tableName();
        const condition = try self.parseCondition();
        const returning = try self.parseReturning();
        return .{ .delete = .{ .table = table, .condition = condition, .returning = returning } };
    }
};
