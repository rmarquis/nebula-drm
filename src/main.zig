const std = @import("std");
const solar = @import("solar.zig");
const colortemp = @import("colortemp.zig");
const drm = @import("drm.zig");

const usage =
    \\Usage: nebula-drm -l LAT:LON -t DAY:NIGHT [-d CARD] [-b DAY:NIGHT] [-v]
    \\
    \\  -l LAT:LON      Location in decimal degrees (e.g. 47.37:8.54)
    \\  -t DAY:NIGHT    Color temperatures in Kelvin, 1000-25000 (e.g. 6500:4500)
    \\  -d CARD         DRM card index to use (default: auto-detect 0-9)
    \\  -b DAY:NIGHT    Brightness multipliers 0.1-1.0 (default: 1.0:0.8)
    \\  -v              Verbose output
    \\
;

const min_kelvin = 1000;
const max_kelvin = 25000;
/// Lower bound keeps a typo from blanking the screen before login.
const min_brightness = 0.1;
const max_brightness = 1.0;

/// Total wait for a usable DRM device: retry_attempts * retry_interval_ms.
const retry_attempts = 20;
const retry_interval_ms = 500;

const Args = struct {
    lat: f64 = 0.0,
    lon: f64 = 0.0,
    day_k: u32 = 6500,
    night_k: u32 = 4500,
    card: ?u8 = null,
    day_brightness: f64 = 1.0,
    night_brightness: f64 = 0.8,
    verbose: bool = false,
    lat_set: bool = false,
    temp_set: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_iter.next(); // skip argv[0]

    var cfg = Args{};

    while (args_iter.next()) |arg| {
        if (arg.len == 0) continue;
        if (std.mem.eql(u8, arg, "-l")) {
            const val = args_iter.next() orelse fatal("missing value for -l");
            cfg = parseLocation(cfg, val) catch
                fatal("invalid location, expected LAT:LON with LAT in -90..90 and LON in -180..180");
        } else if (std.mem.eql(u8, arg, "-t")) {
            const val = args_iter.next() orelse fatal("missing value for -t");
            cfg = parseTemps(cfg, val) catch
                fatal("invalid temperatures, expected DAY:NIGHT in Kelvin, each 1000-25000");
        } else if (std.mem.eql(u8, arg, "-d")) {
            const val = args_iter.next() orelse fatal("missing value for -d");
            cfg.card = std.fmt.parseInt(u8, val, 10) catch fatal("invalid card index");
        } else if (std.mem.eql(u8, arg, "-b")) {
            const val = args_iter.next() orelse fatal("missing value for -b");
            cfg = parseBrightness(cfg, val) catch
                fatal("invalid brightness, expected DAY:NIGHT, each 0.1-1.0");
        } else if (std.mem.eql(u8, arg, "-v")) {
            cfg.verbose = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            std.process.exit(0);
        } else {
            std.log.err("unknown argument: {s}", .{arg});
            std.debug.print("{s}", .{usage});
            std.process.exit(1);
        }
    }

    if (!cfg.lat_set or !cfg.temp_set) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }

    if (cfg.lat == 0.0 and cfg.lon == 0.0) {
        std.log.warn("location is 0:0 (Gulf of Guinea); did you forget to set it?", .{});
    }

    // Compute solar position from current UTC time and location
    const now = std.Io.Clock.now(.real, init.io).toSeconds();
    const elevation = solar.solarElevation(.{
        .latitude_deg = cfg.lat,
        .longitude_deg = cfg.lon,
        .unix_timestamp = now,
    });
    const factor = solar.blendFactor(elevation);
    const kelvin = solar.interpolateTemp(cfg.day_k, cfg.night_k, factor);
    const brightness = cfg.night_brightness + factor * (cfg.day_brightness - cfg.night_brightness);

    if (cfg.verbose) {
        std.log.info("solar elevation: {d:.2}°, blend: {d:.3}, temperature: {d}K", .{ elevation, factor, kelvin });
    }

    // Convert temperature to RGB gamma multipliers
    const rgb = colortemp.kelvinToRgb(kelvin);

    if (cfg.verbose) {
        std.log.info("gamma RGB: R={d:.4} G={d:.4} B={d:.4} brightness={d:.3}", .{ rgb.r, rgb.g, rgb.b, brightness });
    }

    // Apply gamma to DRM. At boot the GPU driver may still be loading (or only
    // the gamma-less simpledrm boot framebuffer exists yet), so retry for a while.
    const gamma: drm.GammaRgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .brightness = brightness };
    const displays = applyWithRetry(init.io, allocator, cfg, gamma) catch |err| {
        std.log.err("DRM error: {s}", .{@errorName(err)});
        if (err == drm.DrmError.MasterUnavailable) {
            std.log.err("hint: another DRM client holds master — run this tool before the display manager starts;", .{});
            std.log.err("hint: KMS-based consoles such as kmscon hold master on their VT — refresh from a plain getty VT instead", .{});
        }
        std.process.exit(1);
    };

    if (cfg.verbose) {
        std.log.info("gamma applied to {d} display(s)", .{displays});
    }
}

fn applyWithRetry(io: std.Io, allocator: std.mem.Allocator, cfg: Args, gamma: drm.GammaRgb) !usize {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        return drm.applyGammaAuto(allocator, cfg.card, gamma) catch |err| switch (err) {
            drm.DrmError.NoDeviceFound, drm.DrmError.OpenFailed, drm.DrmError.GetResourcesFailed => {
                if (attempt >= retry_attempts) return err;
                if (cfg.verbose and attempt == 1) {
                    std.log.info("no usable DRM device yet ({s}), waiting for GPU driver", .{@errorName(err)});
                }
                try io.sleep(.fromMilliseconds(retry_interval_ms), .awake);
                continue;
            },
            else => return err,
        };
    }
}

fn fatal(msg: []const u8) noreturn {
    std.log.err("{s}", .{msg});
    std.process.exit(1);
}

fn parseLocation(cfg: Args, val: []const u8) !Args {
    const colon = std.mem.indexOfScalar(u8, val, ':') orelse return error.InvalidFormat;
    var result = cfg;
    result.lat = try std.fmt.parseFloat(f64, val[0..colon]);
    result.lon = try std.fmt.parseFloat(f64, val[colon + 1 ..]);
    if (!inRange(result.lat, -90.0, 90.0) or !inRange(result.lon, -180.0, 180.0)) return error.OutOfRange;
    result.lat_set = true;
    return result;
}

fn parseTemps(cfg: Args, val: []const u8) !Args {
    const colon = std.mem.indexOfScalar(u8, val, ':') orelse return error.InvalidFormat;
    var result = cfg;
    result.day_k = try std.fmt.parseInt(u32, val[0..colon], 10);
    result.night_k = try std.fmt.parseInt(u32, val[colon + 1 ..], 10);
    for ([_]u32{ result.day_k, result.night_k }) |k| {
        if (k < min_kelvin or k > max_kelvin) return error.OutOfRange;
    }
    result.temp_set = true;
    return result;
}

fn parseBrightness(cfg: Args, val: []const u8) !Args {
    const colon = std.mem.indexOfScalar(u8, val, ':') orelse return error.InvalidFormat;
    var result = cfg;
    result.day_brightness = try std.fmt.parseFloat(f64, val[0..colon]);
    result.night_brightness = try std.fmt.parseFloat(f64, val[colon + 1 ..]);
    if (!inRange(result.day_brightness, min_brightness, max_brightness) or
        !inRange(result.night_brightness, min_brightness, max_brightness)) return error.OutOfRange;
    return result;
}

/// Written so that NaN (which parseFloat accepts) is rejected.
fn inRange(x: f64, lo: f64, hi: f64) bool {
    return x >= lo and x <= hi;
}

test "parseLocation validates range" {
    const ok = try parseLocation(.{}, "47.37:8.54");
    try std.testing.expectEqual(@as(f64, 47.37), ok.lat);
    try std.testing.expectEqual(@as(f64, 8.54), ok.lon);
    try std.testing.expect(ok.lat_set);
    _ = try parseLocation(.{}, "-90:180");
    try std.testing.expectError(error.OutOfRange, parseLocation(.{}, "91:0"));
    try std.testing.expectError(error.OutOfRange, parseLocation(.{}, "0:-181"));
    try std.testing.expectError(error.OutOfRange, parseLocation(.{}, "nan:0"));
    try std.testing.expectError(error.InvalidFormat, parseLocation(.{}, "47.37"));
}

test "parseTemps validates range" {
    const ok = try parseTemps(.{}, "6500:3400");
    try std.testing.expectEqual(@as(u32, 6500), ok.day_k);
    try std.testing.expectEqual(@as(u32, 3400), ok.night_k);
    try std.testing.expectError(error.OutOfRange, parseTemps(.{}, "6500:0"));
    try std.testing.expectError(error.OutOfRange, parseTemps(.{}, "65000:4500"));
}

test "parseBrightness validates range" {
    const ok = try parseBrightness(.{}, "1.0:0.7");
    try std.testing.expectEqual(@as(f64, 0.7), ok.night_brightness);
    try std.testing.expectError(error.OutOfRange, parseBrightness(.{}, "1.0:0"));
    try std.testing.expectError(error.OutOfRange, parseBrightness(.{}, "1.0:-0.5"));
    try std.testing.expectError(error.OutOfRange, parseBrightness(.{}, "1.5:0.8"));
    try std.testing.expectError(error.OutOfRange, parseBrightness(.{}, "1.0:nan"));
}


test {
    // Force analysis of every declaration so `zig build test` catches
    // compile errors in code only reachable from main().
    std.testing.refAllDecls(@This());
}
