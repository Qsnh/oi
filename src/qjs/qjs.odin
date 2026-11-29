// Minimal foreign bindings for quickjs-ng (v0.18), statically linked from build/libqjs.a.
//
// ABI note: on 64-bit targets quickjs-ng (without NaN boxing) defines
//     typedef struct JSValue { JSValueUnion u; int64_t tag; } JSValue;
// The union is classified INTEGER by both SysV x86-64 and AAPCS64, so a
// struct of two 64-bit integers is passed/returned identically. Floats are
// carried as their bit pattern in `u`.
package qjs

import "core:c"

when ODIN_OS == .Windows {
	foreign import lib "../../build/qjs.lib"
} else {
	foreign import lib {"../../build/libqjs.a", "system:m", "system:pthread"}
}

#assert(size_of(rawptr) == 8, "oi only supports 64-bit targets")

Runtime :: struct {}
Context :: struct {}
Atom    :: u32

Value :: struct {
	u:   u64,
	tag: i64,
}

TAG_BIG_INT       :: -9
TAG_SYMBOL        :: -8
TAG_STRING        :: -7
TAG_STRING_ROPE   :: -6
TAG_OBJECT        :: -1
TAG_INT           :: 0
TAG_BOOL          :: 1
TAG_NULL          :: 2
TAG_UNDEFINED     :: 3
TAG_UNINITIALIZED :: 4
TAG_EXCEPTION     :: 6
TAG_FLOAT64       :: 8

UNDEFINED :: Value{0, TAG_UNDEFINED}
NULL      :: Value{0, TAG_NULL}
EXCEPTION :: Value{0, TAG_EXCEPTION}
TRUE      :: Value{1, TAG_BOOL}
FALSE     :: Value{0, TAG_BOOL}

EVAL_TYPE_GLOBAL :: 0
EVAL_TYPE_MODULE :: 1
EVAL_FLAG_STRICT :: 1 << 3
EVAL_FLAG_ASYNC  :: 1 << 7

PROMISE_NOT_A_PROMISE :: -1
PROMISE_PENDING       :: 0
PROMISE_FULFILLED     :: 1
PROMISE_REJECTED      :: 2

Malloc_Functions :: struct {
	js_calloc:             proc "c" (opaque: rawptr, count: c.size_t, size: c.size_t) -> rawptr,
	js_malloc:             proc "c" (opaque: rawptr, size: c.size_t) -> rawptr,
	js_free:               proc "c" (opaque: rawptr, ptr: rawptr),
	js_realloc:            proc "c" (opaque: rawptr, ptr: rawptr, size: c.size_t) -> rawptr,
	js_malloc_usable_size: proc "c" (ptr: rawptr) -> c.size_t,
}

C_Function    :: proc "c" (ctx: ^Context, this_val: Value, argc: c.int, argv: [^]Value) -> Value
C_Closure     :: proc "c" (ctx: ^Context, this_val: Value, argc: c.int, argv: [^]Value, magic: c.int, opaque: rawptr) -> Value
Closure_Final :: proc "c" (opaque: rawptr)
Interrupt     :: proc "c" (rt: ^Runtime, opaque: rawptr) -> c.int

CFUNC_generic :: 0

@(default_calling_convention = "c")
foreign lib {
	JS_NewRuntime2 :: proc(mf: ^Malloc_Functions, opaque: rawptr) -> ^Runtime ---
	JS_FreeRuntime :: proc(rt: ^Runtime) ---
	JS_SetRuntimeOpaque :: proc(rt: ^Runtime, opaque: rawptr) ---
	JS_GetRuntimeOpaque :: proc(rt: ^Runtime) -> rawptr ---
	JS_SetMemoryLimit :: proc(rt: ^Runtime, limit: c.size_t) ---
	JS_SetMaxStackSize :: proc(rt: ^Runtime, size: c.size_t) ---
	JS_UpdateStackTop :: proc(rt: ^Runtime) ---
	JS_SetInterruptHandler :: proc(rt: ^Runtime, cb: Interrupt, opaque: rawptr) ---
	JS_RunGC :: proc(rt: ^Runtime) ---
	JS_ExecutePendingJob :: proc(rt: ^Runtime, pctx: ^^Context) -> c.int ---
	JS_IsJobPending :: proc(rt: ^Runtime) -> bool ---

	JS_NewContext :: proc(rt: ^Runtime) -> ^Context ---
	JS_FreeContext :: proc(ctx: ^Context) ---
	JS_GetRuntime :: proc(ctx: ^Context) -> ^Runtime ---
	JS_GetContextOpaque :: proc(ctx: ^Context) -> rawptr ---
	JS_SetContextOpaque :: proc(ctx: ^Context, opaque: rawptr) ---

	JS_Eval :: proc(ctx: ^Context, input: cstring, input_len: c.size_t, filename: cstring, flags: c.int) -> Value ---
	JS_GetGlobalObject :: proc(ctx: ^Context) -> Value ---
	JS_Call :: proc(ctx: ^Context, func: Value, this_val: Value, argc: c.int, argv: [^]Value) -> Value ---

	JS_FreeValue :: proc(ctx: ^Context, v: Value) ---
	JS_DupValue :: proc(ctx: ^Context, v: Value) -> Value ---
	JS_Throw :: proc(ctx: ^Context, v: Value) -> Value ---
	JS_GetException :: proc(ctx: ^Context) -> Value ---
	JS_HasException :: proc(ctx: ^Context) -> bool ---
	JS_IsError :: proc(v: Value) -> bool ---
	JS_NewError :: proc(ctx: ^Context) -> Value ---
	JS_ThrowOutOfMemory :: proc(ctx: ^Context) -> Value ---

	JS_NewObject :: proc(ctx: ^Context) -> Value ---
	JS_NewArray :: proc(ctx: ^Context) -> Value ---
	JS_IsArray :: proc(v: Value) -> bool ---
	JS_IsFunction :: proc(ctx: ^Context, v: Value) -> bool ---
	JS_GetPropertyStr :: proc(ctx: ^Context, obj: Value, prop: cstring) -> Value ---
	JS_SetPropertyStr :: proc(ctx: ^Context, obj: Value, prop: cstring, val: Value) -> c.int ---
	JS_GetPropertyUint32 :: proc(ctx: ^Context, obj: Value, idx: u32) -> Value ---
	JS_SetPropertyUint32 :: proc(ctx: ^Context, obj: Value, idx: u32, val: Value) -> c.int ---
	JS_GetLength :: proc(ctx: ^Context, obj: Value, pres: ^i64) -> c.int ---

	JS_NewStringLen :: proc(ctx: ^Context, str: [^]u8, len: c.size_t) -> Value ---
	JS_ToCStringLen2 :: proc(ctx: ^Context, plen: ^c.size_t, v: Value, cesu8: bool) -> cstring ---
	JS_FreeCString :: proc(ctx: ^Context, ptr: cstring) ---
	JS_ToInt64 :: proc(ctx: ^Context, pres: ^i64, v: Value) -> c.int ---
	JS_ToFloat64 :: proc(ctx: ^Context, pres: ^f64, v: Value) -> c.int ---
	JS_ToBool :: proc(ctx: ^Context, v: Value) -> c.int ---

	JS_ParseJSON :: proc(ctx: ^Context, buf: [^]u8, len: c.size_t, filename: cstring) -> Value ---
	JS_JSONStringify :: proc(ctx: ^Context, obj: Value, replacer: Value, space: Value) -> Value ---

	JS_NewCFunction2 :: proc(ctx: ^Context, func: C_Function, name: cstring, length: c.int, cproto: c.int, magic: c.int) -> Value ---
	JS_NewCClosure :: proc(ctx: ^Context, func: C_Closure, name: cstring, finalize: Closure_Final, length: c.int, magic: c.int, opaque: rawptr) -> Value ---

	JS_NewPromiseCapability :: proc(ctx: ^Context, resolving_funcs: ^[2]Value) -> Value ---
	JS_PromiseThen :: proc(ctx: ^Context, promise: Value, on_fulfilled: Value, on_rejected: Value) -> Value ---
	JS_PromiseState :: proc(ctx: ^Context, promise: Value) -> c.int ---
	JS_PromiseResult :: proc(ctx: ^Context, promise: Value) -> Value ---
	JS_IsPromise :: proc(v: Value) -> bool ---

	JS_GetVersion :: proc() -> cstring ---
}

// --- inline helpers re-implemented on the Odin side ------------------------

is_exception :: #force_inline proc "contextless" (v: Value) -> bool { return v.tag == TAG_EXCEPTION }
is_undefined :: #force_inline proc "contextless" (v: Value) -> bool { return v.tag == TAG_UNDEFINED }
is_null      :: #force_inline proc "contextless" (v: Value) -> bool { return v.tag == TAG_NULL }
is_object    :: #force_inline proc "contextless" (v: Value) -> bool { return v.tag == TAG_OBJECT }
is_string    :: #force_inline proc "contextless" (v: Value) -> bool { return v.tag == TAG_STRING || v.tag == TAG_STRING_ROPE }

new_bool :: #force_inline proc "contextless" (b: bool) -> Value { return Value{u64(b), TAG_BOOL} }
new_int32 :: #force_inline proc "contextless" (i: i32) -> Value { return Value{u64(u32(i)), TAG_INT} }
new_float64 :: #force_inline proc "contextless" (f: f64) -> Value { return Value{transmute(u64)f, TAG_FLOAT64} }

new_number :: proc "contextless" (i: i64) -> Value {
	if i >= i64(min(i32)) && i <= i64(max(i32)) {
		return new_int32(i32(i))
	}
	return new_float64(f64(i))
}

new_string :: proc "contextless" (ctx: ^Context, s: string) -> Value {
	return JS_NewStringLen(ctx, raw_data(s), c.size_t(len(s)))
}

// Copies a JS value's string form into an Odin string allocated with `allocator`.
to_string :: proc(ctx: ^Context, v: Value, allocator := context.allocator) -> (s: string, ok: bool) {
	n: c.size_t
	cs := JS_ToCStringLen2(ctx, &n, v, false)
	if cs == nil {
		return "", false
	}
	defer JS_FreeCString(ctx, cs)
	buf := make([]u8, int(n), allocator)
	copy(buf, ([^]u8)(cs)[:n])
	return string(buf), true
}

throw_error :: proc(ctx: ^Context, msg: string) -> Value {
	err := JS_NewError(ctx)
	JS_SetPropertyStr(ctx, err, "message", new_string(ctx, msg))
	return JS_Throw(ctx, err)
}
