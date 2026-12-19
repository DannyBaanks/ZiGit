//! HTTPS exchange with authenticated EOF, IP-in-SAN verification,
//! `http.sslVersion`, and `http.sslCert`/`http.sslKey` (client certificates).
const std = @import("std");
const http_client = @import("http_client.zig");
const TlsClient = @import("http_tls_client.zig");
const der = std.crypto.Certificate.der;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub fn exchangeHttps(
    client: *http_client.HttpClient,
    stream: *std.Io.net.Stream,
    method: Str,
    uri: std.Uri,
    host: Str,
    port: u16,
    hdrs: []const std.http.Header,
    content_type: ?Str,
    payload: ?[]const u8,
) !http_client.Response {
    const c = client.c;
    const a = c.gpa;

    const client_auth = try loadClientAuth(c, client.ssl_cert, client.ssl_key);

    const min_buf = TlsClient.min_buffer_len;
    const sock_r_buf = try a.alloc(u8, min_buf);
    const sock_w_buf = try a.alloc(u8, min_buf);
    const tls_r_buf = try a.alloc(u8, min_buf + 8192);
    const tls_w_buf = try a.alloc(u8, min_buf);

    var sr = stream.reader(c.io, sock_r_buf);
    var sw = stream.writer(c.io, sock_w_buf);

    var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
    c.io.random(&entropy);

    const version_policy: TlsClient.Options.VersionPolicy = switch (client.ssl_version) {
        .default => .default,
        .tls_1_2 => .tls_1_2,
        .tls_1_3 => .tls_1_3,
    };

    var tls_conn = try TlsClient.init(&sr.interface, &sw.interface, .{
        .host = .{ .explicit = host },
        .ca = if (!client.ssl_verify) .no_verification else .{
            .bundle = .{
                .gpa = client.client.allocator,
                .io = c.io,
                .lock = &client.client.ca_bundle_lock,
                .bundle = &client.client.ca_bundle,
            },
        },
        .read_buffer = tls_r_buf,
        .write_buffer = tls_w_buf,
        .entropy = &entropy,
        .realtime_now = std.Io.Clock.real.now(c.io),
        .allow_truncation_attacks = false,
        .version_policy = version_policy,
        .client_auth = client_auth,
    });

    return http_client.exchangeHttp11(
        c,
        &tls_conn.reader,
        &tls_conn.writer,
        method,
        uri,
        host,
        port,
        false,
        null,
        client.authorization,
        hdrs,
        content_type,
        payload,
    ) catch |err| {
        if (err == error.ReadFailed) {
            if (tls_conn.read_err) |cause| return cause;
        }
        return err;
    };
}

fn loadClientAuth(c: *@import("main.zig").Ctx, cert_path: ?Str, key_path: ?Str) !?TlsClient.Options.ClientAuth {
    const cp = cert_path orelse {
        if (key_path != null) return error.MissingSslCert;
        return null;
    };
    const a = c.gpa;
    const cert_pem = try std.Io.Dir.cwd().readFileAlloc(c.io, cp, a, .limited(2 * 1024 * 1024));
    const certs = try decodePemBlocks(a, cert_pem, "CERTIFICATE");
    if (certs.len == 0) return error.InvalidSslCert;

    const key_pem = if (key_path) |kp|
        try std.Io.Dir.cwd().readFileAlloc(c.io, kp, a, .limited(1024 * 1024))
    else
        cert_pem; // Combined PEM file (cert + key)

    const key = try parsePemPrivateKey(a, key_pem);
    var salt: [32]u8 = undefined;
    c.io.random(&salt);
    return .{
        .certs_der = certs,
        .key = key,
        .salt = salt,
    };
}

fn decodePemBlocks(a: Allocator, pem: Str, label: Str) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const begin_marker = try std.fmt.allocPrint(a, "-----BEGIN {s}-----", .{label});
    const end_marker = try std.fmt.allocPrint(a, "-----END {s}-----", .{label});
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, pem, pos, begin_marker)) |start| {
        const body_start = start + begin_marker.len;
        const end = std.mem.indexOfPos(u8, pem, body_start, end_marker) orelse return error.InvalidPem;
        const b64_raw = pem[body_start..end];
        var clean: std.ArrayList(u8) = .empty;
        for (b64_raw) |ch| {
            if (!std.ascii.isWhitespace(ch)) try clean.append(a, ch);
        }
        const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(clean.items);
        const decoded = try a.alloc(u8, decoded_len);
        try std.base64.standard.Decoder.decode(decoded, clean.items);
        try out.append(a, decoded);
        pos = end + end_marker.len;
    }
    return out.items;
}

const oid_rsa_encryption = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01 };
const oid_ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const oid_secp384r1 = [_]u8{ 0x2b, 0x81, 0x04, 0x00, 0x22 };
const oid_ed25519 = [_]u8{ 0x2b, 0x65, 0x70 };

fn parsePemPrivateKey(a: Allocator, pem: Str) !TlsClient.Options.ClientKey {
    // 1. PKCS#8 "PRIVATE KEY"
    const pkcs8_blocks = try decodePemBlocks(a, pem, "PRIVATE KEY");
    if (pkcs8_blocks.len > 0) {
        return try parsePkcs8Key(pkcs8_blocks[0]);
    }
    // 2. PKCS#1 "RSA PRIVATE KEY"
    const rsa_blocks = try decodePemBlocks(a, pem, "RSA PRIVATE KEY");
    if (rsa_blocks.len > 0) {
        return try parsePkcs1RsaKey(rsa_blocks[0]);
    }
    // 3. SEC1 "EC PRIVATE KEY"
    const ec_blocks = try decodePemBlocks(a, pem, "EC PRIVATE KEY");
    if (ec_blocks.len > 0) {
        return try parseSec1EcKey(ec_blocks[0], null);
    }
    return error.UnsupportedSslKeyFormat;
}

fn stripLeadingZeros(bytes: Str) Str {
    var i: usize = 0;
    while (i < bytes.len and bytes[i] == 0) : (i += 1) {}
    return bytes[i..];
}

fn parsePkcs1RsaKey(bytes: Str) !TlsClient.Options.ClientKey {
    // RSAPrivateKey ::= SEQUENCE { version, modulus (n), publicExponent (e), privateExponent (d), ... }
    const seq = try der.Element.parse(bytes, 0);
    const ver = try der.Element.parse(bytes, seq.slice.start);
    const mod_el = try der.Element.parse(bytes, ver.slice.end);
    const pub_el = try der.Element.parse(bytes, mod_el.slice.end);
    const priv_el = try der.Element.parse(bytes, pub_el.slice.end);
    const n = stripLeadingZeros(bytes[mod_el.slice.start..mod_el.slice.end]);
    const d = stripLeadingZeros(bytes[priv_el.slice.start..priv_el.slice.end]);
    if (n.len < 64 or n.len > 512 or d.len == 0 or d.len > 512) return error.InvalidSslKey;
    return .{ .rsa = .{ .n = n, .d = d } };
}

fn parsePkcs8Key(bytes: Str) !TlsClient.Options.ClientKey {
    // PrivateKeyInfo ::= SEQUENCE { version INTEGER, privateKeyAlgorithm AlgorithmIdentifier, privateKey OCTET STRING }
    const seq = try der.Element.parse(bytes, 0);
    const ver = try der.Element.parse(bytes, seq.slice.start);
    const alg = try der.Element.parse(bytes, ver.slice.end);
    const priv_oct = try der.Element.parse(bytes, alg.slice.end);

    const alg_oid_el = try der.Element.parse(bytes, alg.slice.start);
    const alg_oid = bytes[alg_oid_el.slice.start..alg_oid_el.slice.end];
    const priv_bytes = bytes[priv_oct.slice.start..priv_oct.slice.end];

    if (std.mem.eql(u8, alg_oid, &oid_rsa_encryption)) {
        return try parsePkcs1RsaKey(priv_bytes);
    }
    if (std.mem.eql(u8, alg_oid, &oid_ed25519)) {
        // RFC 8410: CurvePrivateKey ::= OCTET STRING (32 bytes)
        const inner = try der.Element.parse(priv_bytes, 0);
        const seed = priv_bytes[inner.slice.start..inner.slice.end];
        if (seed.len != 32) return error.InvalidSslKey;
        return .{ .ed25519 = seed[0..32].* };
    }
    if (std.mem.eql(u8, alg_oid, &oid_ec_public_key)) {
        var curve_oid: ?Str = null;
        if (alg_oid_el.slice.end < alg.slice.end) {
            const param_el = try der.Element.parse(bytes, alg_oid_el.slice.end);
            curve_oid = bytes[param_el.slice.start..param_el.slice.end];
        }
        return try parseSec1EcKey(priv_bytes, curve_oid);
    }
    return error.UnsupportedSslKeyFormat;
}

fn parseSec1EcKey(bytes: Str, hint_curve: ?Str) !TlsClient.Options.ClientKey {
    // ECPrivateKey ::= SEQUENCE { version INTEGER(1), privateKey OCTET STRING, [0] parameters OPTIONAL, ... }
    const seq = try der.Element.parse(bytes, 0);
    const ver = try der.Element.parse(bytes, seq.slice.start);
    const priv_el = try der.Element.parse(bytes, ver.slice.end);
    const priv = bytes[priv_el.slice.start..priv_el.slice.end];

    var curve = hint_curve;
    if (curve == null and priv_el.slice.end < seq.slice.end) {
        const next = try der.Element.parse(bytes, priv_el.slice.end);
        if (next.identifier.class == .context_specific and @intFromEnum(next.identifier.tag) == 0) {
            const inner = try der.Element.parse(bytes, next.slice.start);
            curve = bytes[inner.slice.start..inner.slice.end];
        }
    }

    if (curve) |c_oid| {
        if (std.mem.eql(u8, c_oid, &oid_prime256v1)) {
            return .{ .ecdsa_p256 = padKey(32, priv) orelse return error.InvalidSslKey };
        }
        if (std.mem.eql(u8, c_oid, &oid_secp384r1)) {
            return .{ .ecdsa_p384 = padKey(48, priv) orelse return error.InvalidSslKey };
        }
        return error.UnsupportedSslKeyFormat;
    }
    if (priv.len == 32) return .{ .ecdsa_p256 = priv[0..32].* };
    if (priv.len == 48) return .{ .ecdsa_p384 = priv[0..48].* };
    return error.UnsupportedSslKeyFormat;
}

fn padKey(comptime N: usize, raw: Str) ?[N]u8 {
    if (raw.len > N) return null;
    var out = [_]u8{0} ** N;
    @memcpy(out[N - raw.len ..], raw);
    return out;
}
