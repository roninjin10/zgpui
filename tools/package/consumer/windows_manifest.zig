//! Check the actual process activation context without displaying UI.
//! Any additional executable paths are mapped only for resource inspection.
const std = @import("std");
const Module = ?*anyopaque;

extern "kernel32" fn FindResourceW(Module, usize, usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LoadResource(Module, *anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SizeofResource(Module, *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn LockResource(*anyopaque) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) Module;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, Module, u32) callconv(.winapi) Module;
extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;

fn checkManifest(module: Module) !void {
    // CREATEPROCESS_MANIFEST_RESOURCE_ID = 1 and RT_MANIFEST = 24.
    const resource = FindResourceW(module, 1, 24) orelse return error.MissingProcessManifest;
    const size = SizeofResource(module, resource);
    const loaded = LoadResource(module, resource) orelse return error.ManifestLoadFailed;
    const bytes = LockResource(loaded) orelse return error.ManifestUnavailable;
    if (!std.mem.eql(u8, bytes[0..size], @embedFile("expected_manifest")))
        return error.UnexpectedProcessManifest;
}

pub fn main(init: std.process.Init) !void {
    _ = @import("zgpui").App;
    try checkManifest(null);
    // Follow the lazy lookup used in windows_services/dialog_native.zig.
    const controls = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("comctl32.dll")) orelse
        return error.CommonControlsUnavailable;
    defer _ = FreeLibrary(controls);
    if (GetProcAddress(controls, "TaskDialogIndirect") == null) return error.TaskDialogUnavailable;

    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    for (args[1..]) |path| {
        const datafile = 0x00000002;
        const image_resource = 0x00000020;
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        const exe = LoadLibraryExW(wide, null, datafile | image_resource) orelse
            return error.ExecutableResourcesUnavailable;
        defer _ = FreeLibrary(exe);
        try checkManifest(exe);
    }
}
