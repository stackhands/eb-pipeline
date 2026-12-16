//! Built-in site file templates embedded at compile time.
const std = @import("std");

pub const Template = struct {
    name: []const u8,
    summary: []const u8,
    text: []const u8,
};

pub const templates = [_]Template{
    .{
        .name = "workstation",
        .summary = "One machine, no scheduler: every phase runs on this host; no EESSI, quota or licences",
        .text = @embedFile("template_workstation"),
    },
    .{
        .name = "small-cluster",
        .summary = "Slurm, one CPU target; no EESSI, inode quota or licences",
        .text = @embedFile("template_small_cluster"),
    },
    .{
        .name = "eessi-site",
        .summary = "Slurm, CPU and GPU targets on an EESSI site layer, with quota, caches and licences",
        .text = @embedFile("template_eessi_site"),
    },
};

pub fn get(name: []const u8) ?*const Template {
    for (&templates) |*t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

test "all three built-in templates are embedded" {
    try std.testing.expect(get("workstation") != null);
    try std.testing.expect(get("small-cluster") != null);
    try std.testing.expect(get("eessi-site") != null);
    try std.testing.expect(get("unknown") == null);
}
