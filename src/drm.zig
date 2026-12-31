const std = @import("std");
const colortemp = @import("colortemp.zig");

const c = @import("drm_c");

pub const DrmError = error{
    NoDeviceFound,
    OpenFailed,
    GetResourcesFailed,
    /// Acquiring DRM master failed — usually EBUSY: another client holds it, either
    /// a compositor or a KMS-based console (e.g. kmscon) on the active VT.
    MasterUnavailable,
    SetGammaFailed,
    OutOfMemory,
};

pub const GammaRgb = struct {
    r: f64,
    g: f64,
    b: f64,
    brightness: f64,
};

/// Scan cards 0..9 and apply gamma to every card with an active display, so
/// multi-GPU setups (e.g. displays on both iGPU and dGPU) are all covered.
/// card_override: if not null, only try that card index.
/// Returns the number of displays (CRTCs) the gamma was applied to.
pub fn applyGammaAuto(allocator: std.mem.Allocator, card_override: ?u8, gamma: GammaRgb) DrmError!usize {
    if (card_override) |idx| {
        return applyGamma(allocator, idx, gamma);
    }
    var applied: usize = 0;
    var first_err: ?DrmError = null;
    var i: u8 = 0;
    while (i < 10) : (i += 1) {
        applied += applyGamma(allocator, i, gamma) catch |err| switch (err) {
            // Missing card, or not a KMS card with an active display: skip.
            DrmError.OpenFailed, DrmError.GetResourcesFailed => continue,
            else => {
                std.log.warn("card{d}: {s}", .{ i, @errorName(err) });
                if (first_err == null) first_err = err;
                continue;
            },
        };
    }
    if (applied > 0) return applied;
    return first_err orelse DrmError.NoDeviceFound;
}

fn applyGamma(allocator: std.mem.Allocator, card_index: u8, gamma: GammaRgb) DrmError!usize {
    var path_buf: [32]u8 = undefined;
    const path = std.mem.printSentinel(&path_buf, "/dev/dri/card{d}", .{card_index}, 0) catch return DrmError.OpenFailed;

    const linux = std.os.linux;
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(rc) != .SUCCESS) return DrmError.OpenFailed;
    const fd: c_int = @intCast(@as(isize, @bitCast(rc)));
    defer _ = linux.close(fd);

    if (c.drmSetMaster(fd) != 0) {
        const e = std.c.errno(@as(c_int, -1));
        std.log.warn("card{d}: drmSetMaster failed: {s}", .{ card_index, @tagName(e) });
        return DrmError.MasterUnavailable;
    }
    defer _ = c.drmDropMaster(fd);

    const res: *c.drmModeRes = @ptrCast(c.drmModeGetResources(fd) orelse return DrmError.GetResourcesFailed);
    defer c.drmModeFreeResources(res);

    const crtc_count: usize = @intCast(res.count_crtcs);
    if (crtc_count == 0) return DrmError.GetResourcesFailed;

    var applied: usize = 0;
    var failed: usize = 0;
    for (0..crtc_count) |i| {
        const crtc_id = res.crtcs[i];
        const crtc: *c.drmModeCrtc = @ptrCast(c.drmModeGetCrtc(fd, crtc_id) orelse continue);
        defer c.drmModeFreeCrtc(crtc);

        // Skip CRTCs with no active display (mode_valid == 0 means unconnected)
        if (crtc.mode_valid == 0) continue;

        const gamma_size: usize = @intCast(crtc.gamma_size);
        if (gamma_size == 0) continue;

        const lut = allocator.alloc(u16, 3 * gamma_size) catch return DrmError.OutOfMemory;
        defer allocator.free(lut);
        const red = lut[0..gamma_size];
        const green = lut[gamma_size .. 2 * gamma_size];
        const blue = lut[2 * gamma_size ..];

        colortemp.fillLut(red, gamma.r, gamma.brightness);
        colortemp.fillLut(green, gamma.g, gamma.brightness);
        colortemp.fillLut(blue, gamma.b, gamma.brightness);

        const ret = c.drmModeCrtcSetGamma(fd, crtc_id, @intCast(gamma_size), red.ptr, green.ptr, blue.ptr);
        if (ret != 0) {
            // Keep going so one failing display does not leave the others unset.
            std.log.err("card{d}: drmModeCrtcSetGamma failed for CRTC {d}: errno {d}", .{ card_index, crtc_id, -ret });
            failed += 1;
            continue;
        }
        applied += 1;
    }

    if (applied == 0) return if (failed > 0) DrmError.SetGammaFailed else DrmError.GetResourcesFailed;
    return applied;
}
