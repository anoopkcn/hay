pub const max_query_len = @import("limits.zig").max_query_len;
pub const match = @import("match.zig");
pub const literal = @import("literal.zig");
pub const Store = @import("Store.zig");
pub const Searcher = @import("Searcher.zig");
pub const Discovery = @import("Discovery.zig");
pub const Page = @import("Page.zig");
pub const Grep = @import("Grep.zig");
pub const Session = @import("Session.zig");
pub const threads = @import("threads.zig");

test {
    _ = match;
    _ = literal;
    _ = Store;
    _ = Searcher;
    _ = Discovery;
    _ = Grep;
    _ = Session;
    _ = threads;
    _ = match.Regex;
}
