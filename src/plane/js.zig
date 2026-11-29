//! A thin, typed layer over the quickjs-ng C API (`@import("c")`).
//!
//! ABI note: on 64-bit targets quickjs-ng (without NaN boxing) defines
//!     typedef struct JSValue { JSValueUnion u; int64_t tag; } JSValue;
//! translate-c gives us that struct as `c.JSValue`, but the JS_UNDEFINED /
//! JS_MKVAL macros are compound literals, so the constant values are built
//! here in Zig. Floats are carried as their bit pattern in `u`.
//!
//! Reference counting follows the C API: functions returning a `Value` hand
//! the caller one reference (free it with `free`); `setProp` and `throw`
//! take ownership of the value passed in; everything else borrows.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const c = @import("c");

comptime {
    if (@sizeOf(usize) != 8) @compileError("oi only supports 64-bit targets");
}

pub const Value = c.JSValue;
pub const Context = c.JSContext;
pub const Runtime = c.JSRuntime;
pub const MallocFunctions = c.JSMallocFunctions;

pub const Tag = enum(i64) {
    big_int = -9,
    symbol = -8,
    string = -7,
    string_rope = -6,
    object = -1,
    int = 0,
    bool = 1,
    null = 2,
    undefined = 3,
    uninitialized = 4,
    exception = 6,
    float64 = 8,
    _,
};

pub fn mk(tag: Tag, payload: u64) Value {
    return .{ .u = .{ .uint64 = payload }, .tag = @backingInt(tag) };
}

pub const undefined_value = mk(.undefined, 0);
pub const null_value = mk(.null, 0);
pub const exception_value = mk(.exception, 0);

pub fn tagOf(v: Value) Tag {
    return @fromBackingInt(@intCast(v.tag));
}

pub fn isException(v: Value) bool {
    return tagOf(v) == .exception;
}
pub fn isUndefined(v: Value) bool {
    return tagOf(v) == .undefined;
}
pub fn isObject(v: Value) bool {
    return tagOf(v) == .object;
}
pub fn isString(v: Value) bool {
    return tagOf(v) == .string or tagOf(v) == .string_rope;
}
pub fn isPromise(v: Value) bool {
    return c.JS_IsPromise(v);
}
pub fn isFunction(ctx: *Context, v: Value) bool {
    return c.JS_IsFunction(ctx, v);
}

pub fn boolean(b: bool) Value {
    return mk(.bool, @intFromBool(b));
}

pub fn free(ctx: *Context, v: Value) void {
    c.JS_FreeValue(ctx, v);
}

pub fn dup(ctx: *Context, v: Value) Value {
    return c.JS_DupValue(ctx, v);
}

pub fn newString(ctx: *Context, s: []const u8) Value {
    return c.JS_NewStringLen(ctx, s.ptr, s.len);
}

/// The string form of `v` (ToString), copied into `a`. Null when the
/// conversion throws (the exception stays pending) or memory runs out.
pub fn toString(ctx: *Context, a: Allocator, v: Value) ?[]u8 {
    var n: usize = 0;
    const p = c.JS_ToCStringLen2(ctx, &n, v, false);
    if (p == null) return null;
    defer c.JS_FreeCString(ctx, p);
    return a.dupe(u8, p[0..n]) catch null;
}

/// `obj[name]` (a new reference).
pub fn getProp(ctx: *Context, obj: Value, name: [:0]const u8) Value {
    return c.JS_GetPropertyStr(ctx, obj, name.ptr);
}

/// `obj[name] = val`; takes ownership of `val`.
pub fn setProp(ctx: *Context, obj: Value, name: [:0]const u8, val: Value) void {
    _ = c.JS_SetPropertyStr(ctx, obj, name.ptr, val);
}

/// Throws `new Error(msg)`; returns the exception marker to hand back to QuickJS.
pub fn throwError(ctx: *Context, msg: []const u8) Value {
    const err = c.JS_NewError(ctx);
    if (isException(err)) return err;
    setProp(ctx, err, "message", newString(ctx, msg));
    return c.JS_Throw(ctx, err);
}

/// `throwError` with a formatted message.
pub fn throwFmt(ctx: *Context, comptime fmt: []const u8, args: anytype) Value {
    var buf: [512]u8 = undefined;
    return throwError(ctx, std.fmt.bufPrint(&buf, fmt, args) catch fmt);
}

/// Takes the pending exception (a new reference).
pub fn takeException(ctx: *Context) Value {
    return c.JS_GetException(ctx);
}

/// Calls `func(...args)` with `this` undefined.
pub fn call(ctx: *Context, func: Value, args: []Value) Value {
    return c.JS_Call(ctx, func, undefined_value, @intCast(args.len), args.ptr);
}

/// Evaluates a classic (global) script. QuickJS needs a NUL after the source.
pub fn eval(ctx: *Context, src: [:0]const u8, filename: [:0]const u8) Value {
    return c.JS_Eval(ctx, src.ptr, src.len, filename.ptr, c.JS_EVAL_TYPE_GLOBAL);
}

/// JSON.parse; QuickJS needs a NUL after the text.
pub fn parseJson(ctx: *Context, text: [:0]const u8) Value {
    return c.JS_ParseJSON(ctx, text.ptr, text.len, "<host>");
}

/// JSON.stringify(v) (a string value, undefined, or an exception).
pub fn stringifyJson(ctx: *Context, v: Value) Value {
    return c.JS_JSONStringify(ctx, v, undefined_value, undefined_value);
}

/// A fresh Promise; `funcs` receives its resolve and reject functions.
pub fn newPromise(ctx: *Context, funcs: *[2]Value) Value {
    return c.JS_NewPromiseCapability(ctx, funcs);
}

pub fn promiseThen(ctx: *Context, promise: Value, on_ok: Value, on_err: Value) Value {
    return c.JS_PromiseThen(ctx, promise, on_ok, on_err);
}

pub fn globalObject(ctx: *Context) Value {
    return c.JS_GetGlobalObject(ctx);
}

/// A host function backed by a typed opaque pointer. `f` receives the
/// pointer, the context, the arguments and `magic`; `finalize` (if any)
/// runs when QuickJS frees the function object.
pub fn closure(
    ctx: *Context,
    comptime T: type,
    comptime f: fn (data: *T, ctx: *Context, args: []const Value, magic: c_int) Value,
    name: [:0]const u8,
    length: c_int,
    magic: c_int,
    data: *T,
    comptime finalize: ?fn (data: *T) void,
) Value {
    const S = struct {
        fn trampoline(cx: ?*Context, this: Value, argc: c_int, argv: [*c]Value, mg: c_int, op: ?*anyopaque) callconv(.c) Value {
            _ = this;
            const args: []const Value = if (argc > 0) argv[0..@intCast(argc)] else &.{};
            return f(@ptrCast(@alignCast(op.?)), cx.?, args, mg);
        }
        fn fin(op: ?*anyopaque) callconv(.c) void {
            if (finalize) |g| g(@ptrCast(@alignCast(op.?)));
        }
    };
    return c.JS_NewCClosure(ctx, S.trampoline, name.ptr, if (finalize != null) S.fin else null, length, magic, data);
}
