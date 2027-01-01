//! Internal module surface re-exported for `test/tear/host.zig` (opt-in CPU-only tear model host).
pub const mcp_server = @import("mcp/server.zig");
pub const agent_bridge = @import("agent/bridge.zig");
pub const domain = @import("agent/domain.zig");
pub const studio_app = @import("studio/app.zig");
pub const stage = @import("project/stage.zig");
pub const watcher = @import("project/watcher.zig");
pub const safe_fs = @import("project/safe_fs.zig");
