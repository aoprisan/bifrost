//! The garden server's outside services. Ops only see the declarations; the
//! implementations live here, outside `ops/` (rule handler-io).
//!
//! - `geoip.country`: an address's country. The Rust server reads a CSV of ranges
//!   (`GARDEN_GEOIP`); this port ships a fake that knows only the documentation
//!   ranges (203.0.113.0/24 is RO, 198.51.100.0/24 is GB), enough for the tests.
//! - `plantnet.identify`: a photograph to Pl@ntNet. The fake answers one match for any
//!   picture; a real one posts `image` (base64) to Pl@ntNet with the server's key.

const std = @import("std");
const bf = @import("bifrost");

pub const GeoRequest = struct { ip: []const u8 };
pub const GeoResponse = struct { country: ?[]const u8 = null };

pub const GeoIp = bf.external(.{
    .name = "geoip.country",
    .doc = "The country an address is in, when known.",
    .Request = GeoRequest,
    .Response = GeoResponse,
    .planned = struct {
        fn f(_: GeoRequest) GeoResponse {
            return .{};
        }
    }.f,
});

pub fn geoFake(_: std.Io, _: std.mem.Allocator, _: []const u8, req: GeoRequest) anyerror!GeoResponse {
    return geoStub(req);
}

pub fn geoStub(req: GeoRequest) anyerror!GeoResponse {
    if (std.mem.startsWith(u8, req.ip, "203.0.113.")) return .{ .country = "RO" };
    if (std.mem.startsWith(u8, req.ip, "198.51.100.")) return .{ .country = "GB" };
    return .{};
}

pub const Match = struct { score: f64, species: []const u8, genus: []const u8, family: []const u8, common: []const []const u8 = &.{} };
pub const IdRequest = struct { image: []const u8 };
pub const IdResponse = struct { results: []const Match = &.{} };

pub const PlantNet = bf.external(.{
    .name = "plantnet.identify",
    .doc = "Identify the plant in a photograph (base64 JPEG or PNG).",
    .Request = IdRequest,
    .Response = IdResponse,
    .planned = struct {
        fn f(_: IdRequest) IdResponse {
            return .{};
        }
    }.f,
});

pub fn plantFake(_: std.Io, _: std.mem.Allocator, _: []const u8, req: IdRequest) anyerror!IdResponse {
    return plantStub(req);
}

const basil = [_]Match{.{ .score = 0.91, .species = "Ocimum basilicum", .genus = "Ocimum", .family = "Lamiaceae", .common = &.{"Basil"} }};

pub fn plantStub(req: IdRequest) anyerror!IdResponse {
    if (req.image.len == 0) return .{};
    return .{ .results = &basil };
}
