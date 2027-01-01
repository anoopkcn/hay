const DarwinEntries = @This();
const std = @import("std");
const Io = std.Io;
const Stamp = @import("Discovery.zig").Stamp;

const name_attr = 0x00000001;
const type_attr = 0x00000008;
const modified_attr = 0x00000400;
const changed_attr = 0x00000800;
const file_id_attr = 0x02000000;
const stamp_attrs = modified_attr | changed_attr | file_id_attr;
const error_attr = 0x20000000;
const returned_attrs = 0x80000000;
const data_length = 0x00000200;
const pack_invalid_attrs = 0x00000008;

const Attributes = extern struct {
    common: u32,
    volume: u32 = 0,
    directory: u32 = 0,
    file: u32,
    fork: u32 = 0,
};

const Request = extern struct {
    count: u16 = 5,
    reserved: u16 = 0,
    attrs: Attributes = .{ .common = returned_attrs | error_attr | name_attr | type_attr, .file = data_length },
};

const Record = extern struct {
    len: u32,
    attrs: Attributes,
    err: u32,
    name_offset: i32,
    name_len: u32,
    kind: u32,
};

const Metadata = extern struct {
    modified: std.posix.timespec align(4),
    changed: std.posix.timespec align(4),
    inode: u64 align(4),
    size: u64 align(4),

    fn stamp(m: Metadata) Stamp {
        return .{
            .size = m.size,
            .inode = m.inode,
            .modified = @as(i96, m.modified.sec) * std.time.ns_per_s + m.modified.nsec,
            .changed = @as(i96, m.changed.sec) * std.time.ns_per_s + m.changed.nsec,
        };
    }
};

extern "c" fn getattrlistbulk(fd: c_int, request: *Request, buffer: [*]u8, len: usize, options: u64) c_int;

limit: ?usize,
fallback: bool = false,
offset: usize = 0,
remaining: usize = 0,

fn readStandard(io: Io, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry, stamps: ?[]?Stamp) !usize {
    const n = try reader.read(io, entries);
    if (stamps) |out| @memset(out[0..n], null);
    return n;
}

pub fn read(d: *DarwinEntries, io: Io, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry, stamps: ?[]?Stamp) !usize {
    if (d.fallback or (d.limit == null and stamps == null)) return readStandard(io, reader, entries, stamps);
    const buffer = reader.buffer;
    if (d.remaining == 0) {
        var request: Request = .{};
        if (stamps != null) request.attrs.common |= stamp_attrs;
        const n = while (true) {
            const result = getattrlistbulk(reader.dir.handle, &request, buffer.ptr, buffer.len, pack_invalid_attrs);
            if (result >= 0) break result;
            if (std.c.errno(result) == .INTR) continue;
            if (d.offset != 0) return error.Unexpected;
            d.fallback = true;
            reader.reset();
            return readStandard(io, reader, entries, stamps);
        };
        if (n == 0) reader.state = .finished;
        d.remaining = @intCast(n);
        d.offset = 0;
    }
    const extra: usize = if (stamps != null) @sizeOf(Metadata) else @sizeOf(u64);
    var used: usize = 0;
    while (d.remaining != 0 and used < entries.len) : (d.remaining -= 1) {
        const bytes = buffer[d.offset..];
        if (bytes.len < @sizeOf(Record)) return error.Unexpected;
        const record = std.mem.bytesToValue(Record, bytes[0..@sizeOf(Record)]);
        if (record.len < @sizeOf(Record) or record.len > bytes.len) return error.Unexpected;
        d.offset += record.len;
        if (record.attrs.common & name_attr == 0) continue;
        if (record.name_offset < 0 or record.name_len < 2) return error.Unexpected;
        const start = @offsetOf(Record, "name_offset") + @as(usize, @intCast(record.name_offset));
        if (start < @sizeOf(Record) or start + record.name_len > record.len) return error.Unexpected;
        const name = bytes[start..][0 .. record.name_len - 1];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const unknown = record.attrs.common & type_attr == 0 or (record.attrs.common & error_attr != 0 and record.err != 0);
        const kind: Io.File.Kind = if (unknown) .unknown else switch (record.kind) {
            1 => .file,
            2 => .directory,
            else => continue,
        };
        const tail = bytes[@sizeOf(Record)..];
        const sized = kind == .file and record.attrs.file & data_length != 0 and start >= @sizeOf(Record) + extra;
        if (stamps) |out| {
            out[used] = if (sized and record.attrs.common & stamp_attrs == stamp_attrs)
                std.mem.bytesToValue(Metadata, tail[0..@sizeOf(Metadata)]).stamp()
            else
                null;
        } else if (sized) {
            const size = std.mem.bytesToValue(u64, tail[0..8]);
            if ((size == 0 or size > d.limit.?) and
                !std.mem.eql(u8, name, ".gitignore") and !std.mem.eql(u8, name, ".git")) continue;
        }
        entries[used] = .{ .name = name, .kind = kind, .inode = 0 };
        used += 1;
    }
    return used;
}
