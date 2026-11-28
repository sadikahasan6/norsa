//! Shared borrowed IR for predicates, projections, and assignments.
//!
//! All values are plain copies; strings and payloads stay borrowed.
//! Pure data with no failures; bad shapes fail later as `InvalidSql`.

const std = @import("std");
const Value = @import("../vm/value.zig").Value;

/// Borrowed reference to one column. `table`/`schema` may be empty for
/// unqualified references; `name` is never empty in well-formed IR.
pub const ColumnRef = struct {
    table: []const u8 = "",
    name: []const u8,
    schema: []const u8 = "",
};

/// Borrowed scalar-function call attached to a column (`LOWER(name)`).
/// `argument`/`argument2` are literal `Value`s (borrowed payloads).
pub const FuncCall = struct {
    name: []const u8,
    argument: Value = .null,
    argument2: Value = .null,
    hasArgument: bool = false,
    hasArgument2: bool = false,
};

/// Comparison / pattern predicate. Maps 1:1 onto `ast.CompareOp` via
/// `ast_builder.mapCompareOp`. `sql()` is for diagnostics only.
pub const Operator = enum {
    equal,
    notEqual,
    less,
    lessEqual,
    greater,
    greaterEqual,
    like,
    notLike,
    glob,
    notGlob,
    regexp,
    notRegexp,
    match,
    notMatch,
    isNull,
    isNotNull,
    isValue,
    isNotValue,
    isDistinct,
    isNotDistinct,
    between,
    notBetween,
    isTrue,
    isNotTrue,
    isFalse,
    isNotFalse,

    /// Reference keyword rendering for diagnostics/tests. Never parsed back.
    pub fn sql(self: Operator) []const u8 {
        return switch (self) {
            .equal => "=",
            .notEqual => "<>",
            .less => "<",
            .lessEqual => "<=",
            .greater => ">",
            .greaterEqual => ">=",
            .like => "LIKE",
            .notLike => "NOT LIKE",
            .glob => "GLOB",
            .notGlob => "NOT GLOB",
            .regexp => "REGEXP",
            .notRegexp => "NOT REGEXP",
            .match => "MATCH",
            .notMatch => "NOT MATCH",
            .isNull => "IS NULL",
            .isNotNull => "IS NOT NULL",
            .isValue => "IS",
            .isNotValue => "IS NOT",
            .isDistinct => "IS DISTINCT FROM",
            .isNotDistinct => "IS NOT DISTINCT FROM",
            .between => "BETWEEN",
            .notBetween => "NOT BETWEEN",
            .isTrue => "IS TRUE",
            .isNotTrue => "IS NOT TRUE",
            .isFalse => "IS FALSE",
            .isNotFalse => "IS NOT FALSE",
        };
    }
};

/// Right-hand side of a predicate: a literal `Value` or another column.
/// Borrowed; `ast_builder.rhsToExpr` resolves it against the query's strip base.
pub const Rhs = union(enum) {
    value: Value,
    column: ColumnRef,
};

/// One predicate (`column OP rhs [AND rhs2]`, optional function/escape).
/// `negated` wraps the predicate in logical NOT at AST build time.
pub const Expr = struct {
    column: ColumnRef,
    operator: Operator,
    rhs: Rhs = .{ .value = .null },
    rhs2: ?Rhs = null,
    function: ?FuncCall = null,
    escape: ?Value = null,
    collate: ?[]const u8 = null,
    negated: bool = false,

    /// True unless the operator is IS NULL / IS NOT NULL / IS [NOT] TRUE/FALSE (no RHS needed).
    pub fn needsRhs(self: Expr) bool {
        return self.operator != .isNull and self.operator != .isNotNull and self.operator != .isTrue and self.operator != .isNotTrue and self.operator != .isFalse and self.operator != .isNotFalse;
    }

    /// True only for BETWEEN / NOT BETWEEN (a second RHS bound is required).
    pub fn needsRhs2(self: Expr) bool {
        return self.operator == .between or self.operator == .notBetween;
    }

    /// Return a copy with the NOT flag toggled. The original is unchanged.
    pub fn notOp(self: Expr) Expr {
        var copy = self;
        copy.negated = !copy.negated;
        return copy;
    }

    /// Combine two predicates with AND (`User.id.eq(1).@"and"(User.name.eq("ann"))`).
    /// `and`/`or` are reserved words in Zig, so the escaped-identifier
    /// spelling is the canonical API. Builders flatten the pair into the
    /// condition list; see `ExprPair`.
    pub fn @"and"(self: Expr, other: Expr) ExprPair {
        return .{ .first = self, .second = other, .joinOr = false };
    }

    /// Combine two predicates with OR. Builders flatten the pair; an OR-pair
    /// nested under an AND-context distributes (`x AND (a OR b)` becomes
    /// `(x AND a) OR (x AND b)`) so SQL AND-binds-tighter precedence cannot
    /// misfire. Pure predicates only — DSL predicates have no side effects.
    pub fn @"or"(self: Expr, other: Expr) ExprPair {
        return .{ .first = self, .second = other, .joinOr = true };
    }
};

/// Two predicates joined by AND (`joinOr == false`) or OR (`joinOr == true`),
/// built by `Expr.and`/`Expr.or`. Plain borrowed copies; `where()` accepts a
/// pair by flattening, `andWhere()` distributes OR-pairs over existing
/// AND-groups, and `orWhere()` appends (AND-pairs stay grouped by SQL
/// precedence). Pairs do not nest; chain further predicates with the
/// builder's `andWhere`/`orWhere`.
pub const ExprPair = struct {
    first: Expr,
    second: Expr,
    joinOr: bool = false,
};

/// Sort key: borrowed column plus direction, NULL placement, and optional
/// scalar wrapper. `nullsFirst == null` selects SQLite's default (NULL
/// smallest: first on ASC, last on DESC).
pub const Order = struct {
    column: ColumnRef,
    descending: bool = false,
    nullsFirst: ?bool = null,
    function: ?FuncCall = null,

    /// NULLS FIRST override; the original is unchanged.
    pub fn withNullsFirst(self: Order) Order {
        var copy = self;
        copy.nullsFirst = true;
        return copy;
    }

    /// NULLS LAST override; the original is unchanged.
    pub fn withNullsLast(self: Order) Order {
        var copy = self;
        copy.nullsFirst = false;
        return copy;
    }
};

/// SELECT/RETURNING projection. `.star` is native `*`, `.countStar` is native
/// `COUNT(*)`; `.caseExpr`/`.window` index side tables carried by the builder.
/// All names/values borrowed; `alias` (if set) is borrowed too.
pub const Projection = struct {
    kind: enum { column, aggregate, scalar, star, countStar, caseExpr, window },
    column: ColumnRef = .{ .name = "" },
    function: []const u8 = "",
    argument: Value = .null,
    argument2: Value = .null,
    hasArgument: bool = false,
    hasArgument2: bool = false,
    distinct: bool = false,
    caseSlot: u8 = 0,
    windowSlot: u8 = 0,
    alias: ?[]const u8 = null,
    /// Optional FILTER predicate for aggregate projections.
    filterExpr: ?Expr = null,

    /// Borrowed alias copy (`SELECT x AS name`). Does not allocate.
    pub fn as(self: @This(), name: []const u8) @This() {
        var copy = self;
        copy.alias = name;
        return copy;
    }

    /// `FILTER (WHERE cond)` on an aggregate projection
    /// (`t.col.sum().filter(t.other.gt(0))`). Non-aggregates fail at build.
    pub fn filter(self: @This(), cond: Expr) @This() {
        var copy = self;
        copy.filterExpr = cond;
        return copy;
    }

    fn havingCond(self: @This(), op: []const u8, value: anytype) HavingCond {
        return .{ .proj = self, .op = op, .rhs = toHavingValue(value) };
    }

    /// HAVING helpers: attach a comparison against a literal to this
    /// projection. `value` is converted with the same rules as `toValue`.
    pub fn gt(self: @This(), value: anytype) HavingCond {
        return self.havingCond(">", value);
    }
    /// `>=` HAVING comparison; see `gt`.
    pub fn gte(self: @This(), value: anytype) HavingCond {
        return self.havingCond(">=", value);
    }
    /// `<` HAVING comparison; see `gt`.
    pub fn lt(self: @This(), value: anytype) HavingCond {
        return self.havingCond("<", value);
    }
    /// `<=` HAVING comparison; see `gt`.
    pub fn lte(self: @This(), value: anytype) HavingCond {
        return self.havingCond("<=", value);
    }
    /// `=` HAVING comparison; see `gt`.
    pub fn eq(self: @This(), value: anytype) HavingCond {
        return self.havingCond("=", value);
    }
    /// `<>` HAVING comparison; see `gt`.
    pub fn ne(self: @This(), value: anytype) HavingCond {
        return self.havingCond("<>", value);
    }
};

/// HAVING clause: borrowed projection plus borrowed op string plus literal RHS.
/// Materialized into `ast.Having` by `ast_builder`; invalid ops fail there.
pub const HavingCond = struct {
    proj: Projection,
    op: []const u8,
    rhs: Value,
};

/// Assignment arithmetic operator (`col + rhs`, ...).
pub const ArithOp = enum { add, sub, mul, div, mod };

/// One side of an assignment expression: literal or borrowed column.
pub const SetOperand = union(enum) {
    literal: Value,
    column: ColumnRef,
};

/// Binary assignment expression payload (`left op right`).
pub const SetArith = struct {
    op: ArithOp,
    left: SetOperand,
    right: SetOperand,
};

/// Value assigned to one column in INSERT/UPDATE/UPSERT: literal, column
/// reference (borrowed), or arithmetic tree over `SetOperand`s.
pub const SetValue = union(enum) {
    literal: Value,
    column: ColumnRef,
    arith: SetArith,
};

/// Builder-time arithmetic handle (`col.add(1)`). Convert with
/// `toSetValue` before storing it in an INSERT/UPDATE row struct.
pub const ArithExpr = struct {
    op: ArithOp,
    left: SetOperand,
    right: SetOperand,
    pub const isArithExpr = true;

    /// Lower this handle into a storable `SetValue` (copies operands).
    pub fn toSetValue(self: @This()) SetValue {
        return .{ .arith = .{ .op = self.op, .left = self.left, .right = self.right } };
    }
};

fn toHavingValue(value: anytype) Value {
    const T = @TypeOf(value);
    if (T == Value) return value;
    if (@typeInfo(T) == .optional) {
        if (value) |present| return toHavingValue(present);
        return .null;
    }
    return switch (@typeInfo(T)) {
        .bool => .{ .integer = if (value) 1 else 0 },
        .int, .comptime_int => .{ .integer = @intCast(value) },
        .float, .comptime_float => .{ .real = @floatCast(value) },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) return .{ .text = value };
            if (ptr.size == .one) {
                const child = @typeInfo(ptr.child);
                if (child == .array and child.array.child == u8) return .{ .text = value };
            }
            @compileError("unsupported HAVING value type");
        },
        .null => .null,
        else => @compileError("unsupported HAVING value type"),
    };
}

/// Native `COUNT(*)` projection. Borrowed; no column is touched, so the
/// all-columns collision rule does not apply here.
pub fn countStar() Projection {
    return .{ .kind = .countStar };
}
