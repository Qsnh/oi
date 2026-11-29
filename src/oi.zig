//! The oi kernel as a library. The CLI (main.zig), the C ABI (lib.zig) and
//! the tests all build on this module.

const std = @import("std");

pub const json = @import("json.zig");
pub const util = @import("util.zig");
pub const sqlite = @import("sqlite.zig");
pub const config = @import("config.zig");
pub const Store = @import("Store.zig");
pub const Kernel = @import("Kernel.zig");
pub const Scope = @import("Scope.zig");
pub const Turn = @import("Turn.zig");
pub const subagent = @import("subagent.zig");
pub const catalog = @import("catalog.zig");
pub const llm = @import("llm.zig");
pub const sse = @import("sse.zig");
pub const transport = @import("transport.zig");
pub const secrets = @import("secrets.zig");
pub const gate = @import("gate.zig");
pub const tools = @import("tools.zig");
pub const dispatch = @import("dispatch.zig");
pub const agent = @import("agent.zig");
pub const sandbox = @import("sandbox.zig");
pub const platform = @import("platform.zig");
pub const replay = @import("replay.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const plane = @import("plane/plane.zig");
pub const rpc = @import("rpc.zig");
pub const serve = @import("serve.zig");

pub const version = @import("build_options").version;

test {
    std.testing.refAllDecls(@This());
    _ = @import("wire/tests.zig");
    _ = @import("agent_tests.zig");
}
