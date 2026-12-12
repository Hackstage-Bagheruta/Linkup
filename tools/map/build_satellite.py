#!/usr/bin/env python3
"""Reproducible Copernicus Sentinel-2 L2A offline satellite builder for LinkUp (SAT-2a).

Zero third-party Python dependencies (pure Python 3 stdlib).
- Default / --check mode runs 100% offline: verifies fixtures/map/satellite/
  (metadata JSON, corners matching fixtures/map/nibiru.geojson + 200 m, JPEG/WebP
  magic + dimensions, file size <= 4 MB, SHA-256 integrity, and Copernicus
  attribution).
- --fetch mode queries the public Element84 Earth Search STAC API (AWS Open Data
  Registry, no account or API key required) for a cloud-free 2025-2026 Copernicus
  Sentinel-2 L2A True Color (TCI) COG scene, fetches ONLY the intersecting 1024x1024
  COG tiles via HTTP Range requests, warps EPSG:32635 (UTM 35N) -> EPSG:3857
  (Web Mercator) with Catmull-Rom bicubic resampling, and writes:
    - fixtures/map/satellite/nibiru_sentinel2.jpg
    - fixtures/map/satellite/nibiru_sentinel2.json
    - fixtures/map/satellite/ATTRIBUTION.txt
- --verify-remote re-fetches the pinned scene from public AWS Open Data and verifies
  that the deterministic warped RGB buffer matches raw_rgb_sha256 byte-for-byte.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import shutil
import ssl
import struct
import subprocess
import sys
import tempfile
import urllib.request
import zlib
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
GEOJSON_PATH = REPO_ROOT / "fixtures" / "map" / "nibiru.geojson"
OUT_DIR = REPO_ROOT / "fixtures" / "map" / "satellite"
IMAGE_FILENAME = "nibiru_sentinel2.jpg"
META_FILENAME = "nibiru_sentinel2.json"
ATTRIBUTION_FILENAME = "ATTRIBUTION.txt"

STAC_SEARCH_URL = "https://earth-search.aws.element84.com/v1/search"
STAC_COLLECTION = "sentinel-2-l2a"
# Pinned cloud-free peak-summer 2026 scene over Nibiru / Costinesti (0.00% cloud cover).
DEFAULT_SCENE_ID = "S2A_35TPJ_20260806_1_L2A"

MARGIN_METERS = 200.0
MAX_IMAGE_BYTES = 4 * 1024 * 1024  # 4 MB hard ceiling (SAT-2a spec)
TARGET_WIDTH = 1072  # ~3x native 10 m Sentinel-2 pixels across 3.57 km width
JPEG_QUALITY = 88
CORNER_TOLERANCE_DEG = 1e-5

WGS84_A = 6378137.0
WGS84_F = 1.0 / 298.257223563
WGS84_E2 = WGS84_F * (2.0 - WGS84_F)


def _ssl_context() -> ssl.SSLContext:
    ca_candidates = (
        os.environ.get("SSL_CERT_FILE"),
        "/etc/ssl/cert.pem",
        "/etc/ssl/certs/ca-certificates.crt",
    )
    for ca in ca_candidates:
        if ca and os.path.isfile(ca):
            return ssl.create_default_context(cafile=ca)
    return ssl.create_default_context()


def compute_geojson_bbox(geojson_path: Path, margin_m: float = MARGIN_METERS) -> tuple[float, float, float, float]:
    """Return (west, south, east, north) WGS84 degrees for all features + margin_m."""
    doc = json.loads(geojson_path.read_text(encoding="utf-8"))
    lats: list[float] = []
    lons: list[float] = []

    def walk(coords: Any) -> None:
        if not coords:
            return
        if isinstance(coords[0], (int, float)):
            lons.append(float(coords[0]))
            lats.append(float(coords[1]))
        else:
            for item in coords:
                walk(item)

    for feat in doc.get("features", []):
        geom = feat.get("geometry") or {}
        walk(geom.get("coordinates", []))

    if not lats or not lons:
        raise ValueError(f"No coordinates found in {geojson_path}")

    south, north = min(lats), max(lats)
    west, east = min(lons), max(lons)

    mid_lat_rad = math.radians((south + north) / 2.0)
    m_per_deg_lat = (
        111132.92
        - 559.82 * math.cos(2.0 * mid_lat_rad)
        + 1.175 * math.cos(4.0 * mid_lat_rad)
    )
    m_per_deg_lon = (
        111412.84 * math.cos(mid_lat_rad)
        - 93.5 * math.cos(3.0 * mid_lat_rad)
    )
    dlat = margin_m / m_per_deg_lat
    dlon = margin_m / m_per_deg_lon

    return (
        round(west - dlon, 6),
        round(south - dlat, 6),
        round(east + dlon, 6),
        round(north + dlat, 6),
    )


def lonlat_to_mercator(lon_deg: float, lat_deg: float) -> tuple[float, float]:
    x = WGS84_A * math.radians(lon_deg)
    y = WGS84_A * math.log(math.tan(math.pi / 4.0 + math.radians(lat_deg) / 2.0))
    return x, y


def mercator_to_lonlat(x: float, y: float) -> tuple[float, float]:
    lon = math.degrees(x / WGS84_A)
    lat = math.degrees(2.0 * math.atan(math.exp(y / WGS84_A)) - math.pi / 2.0)
    return lon, lat


def lonlat_to_utm(lon_deg: float, lat_deg: float, zone: int) -> tuple[float, float]:
    """Exact WGS84 -> UTM (northern hemisphere) transverse Mercator projection."""
    k0 = 0.9996
    e2 = WGS84_E2
    ep2 = e2 / (1.0 - e2)

    lat = math.radians(lat_deg)
    lon = math.radians(lon_deg)
    lon0 = math.radians((zone - 1) * 6 - 180 + 3)

    sin_lat = math.sin(lat)
    cos_lat = math.cos(lat)
    tan_lat = math.tan(lat)

    n = WGS84_A / math.sqrt(1.0 - e2 * sin_lat * sin_lat)
    t = tan_lat * tan_lat
    c = ep2 * cos_lat * cos_lat
    a_val = cos_lat * (lon - lon0)

    e4 = e2 * e2
    e6 = e4 * e2
    m = WGS84_A * (
        (1.0 - e2 / 4.0 - 3.0 * e4 / 64.0 - 5.0 * e6 / 256.0) * lat
        - (3.0 * e2 / 8.0 + 3.0 * e4 / 32.0 + 45.0 * e6 / 1024.0) * math.sin(2.0 * lat)
        + (15.0 * e4 / 256.0 + 45.0 * e6 / 1024.0) * math.sin(4.0 * lat)
        - (35.0 * e6 / 3072.0) * math.sin(6.0 * lat)
    )

    a2 = a_val * a_val
    a3 = a2 * a_val
    a4 = a2 * a2
    a5 = a4 * a_val
    a6 = a4 * a2

    easting = 500000.0 + k0 * n * (
        a_val
        + (1.0 - t + c) * a3 / 6.0
        + (5.0 - 18.0 * t + t * t + 72.0 * c - 58.0 * ep2) * a5 / 120.0
    )
    northing = k0 * (
        m
        + n * tan_lat * (
            a2 / 2.0
            + (5.0 - t + 9.0 * c + 4.0 * c * c) * a4 / 24.0
            + (61.0 - 58.0 * t + t * t + 600.0 * c - 330.0 * ep2) * a6 / 720.0
        )
    )
    if lat_deg < 0.0:
        northing += 10000000.0
    return easting, northing


def _http_get_range(url: str, start: int, end: int, ctx: ssl.SSLContext) -> bytes:
    req = urllib.request.Request(url, method="GET")
    req.add_header("Range", f"bytes={start}-{end}")
    req.add_header("User-Agent", "LinkUp-SAT2a/1.0")
    with urllib.request.urlopen(req, context=ctx, timeout=60) as resp:
        return resp.read()


def query_stac_scene(
    bbox: tuple[float, float, float, float],
    scene_id: str | None,
    ctx: ssl.SSLContext,
) -> dict[str, Any]:
    """Fetch STAC item metadata from public Earth Search v1 (no auth/API key)."""
    if scene_id:
        payload: dict[str, Any] = {
            "collections": [STAC_COLLECTION],
            "ids": [scene_id],
            "limit": 1,
        }
    else:
        payload = {
            "collections": [STAC_COLLECTION],
            "bbox": list(bbox),
            "datetime": "2025-05-01T00:00:00Z/2026-12-31T23:59:59Z",
            "query": {
                "eo:cloud_cover": {"lt": 2.0},
                "s2:nodata_pixel_percentage": {"lt": 10.0},
            },
            "limit": 10,
            "sortby": [{"field": "properties.datetime", "direction": "desc"}],
        }

    req = urllib.request.Request(
        STAC_SEARCH_URL,
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
    )
    req.add_header("Content-Type", "application/json")
    req.add_header("User-Agent", "LinkUp-SAT2a/1.0")
    with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))

    features = data.get("features", [])
    if not features:
        raise RuntimeError(f"No matching Sentinel-2 L2A scene found (scene_id={scene_id})")
    return features[0]


def parse_cog_header(url: str, ctx: ssl.SSLContext) -> dict[str, Any]:
    """Parse classic tiled RGB DEFLATE GeoTIFF IFD0 via a single 64 KB Range GET."""
    hdr = _http_get_range(url, 0, 65535, ctx)
    if hdr[:2] == b"II":
        endian = "<"
    elif hdr[:2] == b"MM":
        endian = ">"
    else:
        raise ValueError("Not a valid TIFF header")

    magic = struct.unpack(endian + "H", hdr[2:4])[0]
    if magic != 42:
        raise ValueError(f"Unsupported TIFF magic {magic} (expected classic TIFF 42)")

    ifd_off = struct.unpack(endian + "I", hdr[4:8])[0]
    tag_count = struct.unpack(endian + "H", hdr[ifd_off : ifd_off + 2])[0]

    type_sizes = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8}
    type_fmt = {1: "B", 3: "H", 4: "I", 12: "d"}

    tags: dict[int, tuple[Any, ...]] = {}
    for i in range(tag_count):
        e = ifd_off + 2 + i * 12
        tag, typ, cnt, val_off = struct.unpack(endian + "HHII", hdr[e : e + 12])
        if typ not in type_fmt:
            continue
        sz = type_sizes[typ] * cnt
        if sz <= 4:
            raw = hdr[e + 8 : e + 8 + sz]
        else:
            if val_off + sz > len(hdr):
                raw = _http_get_range(url, val_off, val_off + sz - 1, ctx)
            else:
                raw = hdr[val_off : val_off + sz]
        tags[tag] = struct.unpack(endian + type_fmt[typ] * cnt, raw[:sz])

    width = int(tags[256][0])
    height = int(tags[257][0])
    compression = int(tags[259][0])
    spp = int(tags[277][0])
    planar = int(tags.get(284, (1,))[0])
    predictor = int(tags.get(317, (1,))[0])
    tile_w = int(tags[322][0])
    tile_h = int(tags[323][0])
    tile_offsets = list(tags[324])
    tile_counts = list(tags[325])
    scale = tags[33550]
    tiepoint = tags[33922]

    if compression != 8:
        raise ValueError(f"Expected DEFLATE compression (8), got {compression}")
    if spp != 3 or planar != 1:
        raise ValueError(f"Expected interleaved RGB (spp=3, planar=1), got spp={spp}, planar={planar}")

    return {
        "width": width,
        "height": height,
        "tile_w": tile_w,
        "tile_h": tile_h,
        "tiles_x": math.ceil(width / tile_w),
        "tiles_y": math.ceil(height / tile_h),
        "predictor": predictor,
        "tile_offsets": tile_offsets,
        "tile_counts": tile_counts,
        "scale_x": float(scale[0]),
        "scale_y": float(scale[1]),
        "tie_x": float(tiepoint[3]),
        "tie_y": float(tiepoint[4]),
    }


def decode_cog_tile(
    url: str,
    cog: dict[str, Any],
    tx: int,
    ty: int,
    ctx: ssl.SSLContext,
) -> bytearray:
    idx = ty * cog["tiles_x"] + tx
    off = cog["tile_offsets"][idx]
    cnt = cog["tile_counts"][idx]
    compressed = _http_get_range(url, off, off + cnt - 1, ctx)
    raw = bytearray(zlib.decompress(compressed))

    tw = cog["tile_w"]
    th = cog["tile_h"]
    row_bytes = tw * 3
    if cog["predictor"] == 2:
        for r in range(th):
            base = r * row_bytes
            for c in range(3, row_bytes):
                raw[base + c] = (raw[base + c] + raw[base + c - 3]) & 0xFF
    return raw


def _catmull_rom_weights(t: float) -> tuple[float, float, float, float]:
    t2 = t * t
    t3 = t2 * t
    w0 = -0.5 * t + t2 - 0.5 * t3
    w1 = 1.0 - 2.5 * t2 + 1.5 * t3
    w2 = 0.5 * t + 2.0 * t2 - 1.5 * t3
    w3 = -0.5 * t2 + 0.5 * t3
    return w0, w1, w2, w3


def render_warped_rgb(
    cog_url: str,
    epsg: int,
    bbox: tuple[float, float, float, float],
    target_width: int,
    ctx: ssl.SSLContext,
) -> tuple[int, int, bytes]:
    """Fetch needed COG tiles and warp UTM -> Web Mercator axis-aligned RGB buffer."""
    if not (32601 <= epsg <= 32660):
        raise ValueError(f"Unsupported UTM EPSG {epsg} (expected WGS84 UTM North 32601..32660)")
    utm_zone = epsg - 32600

    cog = parse_cog_header(cog_url, ctx)
    west, south, east, north = bbox
    mx_w, my_s = lonlat_to_mercator(west, south)
    mx_e, my_n = lonlat_to_mercator(east, north)

    aspect = (my_n - my_s) / (mx_e - mx_w)
    out_w = target_width
    out_h = int(round(out_w * aspect))

    # Determine UTM pixel bounds needed (with 4-pixel padding for Catmull-Rom 4x4 kernel).
    corners_ll = ((west, north), (east, north), (east, south), (west, south))
    cols: list[float] = []
    rows: list[float] = []
    for lon, lat in corners_ll:
        ux, uy = lonlat_to_utm(lon, lat, utm_zone)
        cols.append((ux - cog["tie_x"]) / cog["scale_x"] - 0.5)
        rows.append((cog["tie_y"] - uy) / cog["scale_y"] - 0.5)

    min_col = max(0, int(math.floor(min(cols))) - 4)
    max_col = min(cog["width"] - 1, int(math.ceil(max(cols))) + 4)
    min_row = max(0, int(math.floor(min(rows))) - 4)
    max_row = min(cog["height"] - 1, int(math.ceil(max(rows))) + 4)

    tw, th = cog["tile_w"], cog["tile_h"]
    tx0, tx1 = min_col // tw, max_col // tw
    ty0, ty1 = min_row // th, max_row // th

    tiles: dict[tuple[int, int], bytearray] = {}
    for ty in range(ty0, ty1 + 1):
        for tx in range(tx0, tx1 + 1):
            tiles[(tx, ty)] = decode_cog_tile(cog_url, cog, tx, ty, ctx)

    # Assemble tight local RGB crop for fast sampling.
    crop_w = max_col - min_col + 1
    crop_h = max_row - min_row + 1
    crop = bytearray(crop_w * crop_h * 3)
    for r in range(crop_h):
        src_r = min_row + r
        ty = src_r // th
        lr = src_r - ty * th
        dst_row_off = r * crop_w * 3
        c = 0
        while c < crop_w:
            src_c = min_col + c
            tx = src_c // tw
            lc = src_c - tx * tw
            run = min(crop_w - c, tw - lc)
            tile_buf = tiles[(tx, ty)]
            src_off = (lr * tw + lc) * 3
            dst_off = dst_row_off + c * 3
            crop[dst_off : dst_off + run * 3] = tile_buf[src_off : src_off + run * 3]
            c += run

    # Warp every output Web Mercator pixel center -> WGS84 -> UTM -> Catmull-Rom RGB.
    out = bytearray(out_w * out_h * 3)
    dx_m = (mx_e - mx_w) / out_w
    dy_m = (my_n - my_s) / out_h
    tie_x, tie_y = cog["tie_x"], cog["tie_y"]
    scale_x, scale_y = cog["scale_x"], cog["scale_y"]
    crop_stride = crop_w * 3
    max_cx = crop_w - 1
    max_cy = crop_h - 1

    # Precompute lon per column (constant across rows in Web Mercator).
    lons_col = [math.degrees((mx_w + (px + 0.5) * dx_m) / WGS84_A) for px in range(out_w)]

    for py in range(out_h):
        my = my_n - (py + 0.5) * dy_m
        lat = math.degrees(2.0 * math.atan(math.exp(my / WGS84_A)) - math.pi / 2.0)
        row_out = py * out_w * 3
        for px in range(out_w):
            ux, uy = lonlat_to_utm(lons_col[px], lat, utm_zone)
            fx = (ux - tie_x) / scale_x - 0.5 - min_col
            fy = (tie_y - uy) / scale_y - 0.5 - min_row

            ix = int(math.floor(fx))
            iy = int(math.floor(fy))
            wx = _catmull_rom_weights(fx - ix)
            wy = _catmull_rom_weights(fy - iy)

            r_acc = g_acc = b_acc = 0.0
            for j in range(4):
                sy = iy - 1 + j
                if sy < 0:
                    sy = 0
                elif sy > max_cy:
                    sy = max_cy
                wy_j = wy[j]
                s_row = sy * crop_stride
                for i in range(4):
                    sx = ix - 1 + i
                    if sx < 0:
                        sx = 0
                    elif sx > max_cx:
                        sx = max_cx
                    w = wy_j * wx[i]
                    off = s_row + sx * 3
                    r_acc += crop[off] * w
                    g_acc += crop[off + 1] * w
                    b_acc += crop[off + 2] * w

            o = row_out + px * 3
            out[o] = 0 if r_acc < 0.0 else (255 if r_acc > 255.0 else int(round(r_acc)))
            out[o + 1] = 0 if g_acc < 0.0 else (255 if g_acc > 255.0 else int(round(g_acc)))
            out[o + 2] = 0 if b_acc < 0.0 else (255 if b_acc > 255.0 else int(round(b_acc)))

    return out_w, out_h, bytes(out)


def write_png(path: Path, width: int, height: int, rgb: bytes) -> None:
    """Write an uncompressed-filter RGB PNG using pure Python stdlib zlib."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw_rows = bytearray()
    stride = width * 3
    for y in range(height):
        raw_rows.append(0)  # filter type None
        raw_rows.extend(rgb[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw_rows), level=6))
        + chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def encode_jpeg_from_rgb(out_path: Path, width: int, height: int, rgb: bytes, quality: int = JPEG_QUALITY) -> None:
    """Encode RGB buffer to JPEG using PIL, macOS sips, or cjpeg/magick."""
    try:
        from PIL import Image  # type: ignore

        img = Image.frombytes("RGB", (width, height), rgb)
        img.save(out_path, format="JPEG", quality=quality, optimize=True)
        return
    except ImportError:
        pass

    with tempfile.TemporaryDirectory() as tmp:
        tmp_png = Path(tmp) / "frame.png"
        write_png(tmp_png, width, height, rgb)
        if shutil.which("sips"):
            subprocess.run(
                ["sips", "-s", "format", "jpeg", "-s", "formatOptions", str(quality), str(tmp_png), "--out", str(out_path)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            return
        if shutil.which("magick"):
            subprocess.run(["magick", str(tmp_png), "-quality", str(quality), str(out_path)], check=True)
            return
        if shutil.which("convert"):
            subprocess.run(["convert", str(tmp_png), "-quality", str(quality), str(out_path)], check=True)
            return
    raise RuntimeError("No JPEG encoder found (install Pillow, sips, or ImageMagick)")


def read_jpeg_dimensions(data: bytes) -> tuple[int, int]:
    """Parse JPEG SOF0/SOF2 width & height using pure Python stdlib."""
    if len(data) < 4 or data[:2] != b"\xff\xd8" or data[-2:] != b"\xff\xd9":
        raise ValueError("Invalid JPEG magic bytes (expected SOI FF D8 and EOI FF D9)")
    i = 2
    n = len(data)
    while i + 4 <= n:
        if data[i] != 0xFF:
            raise ValueError(f"Malformed JPEG marker at offset {i}")
        while i < n and data[i] == 0xFF:
            i += 1
        if i >= n:
            break
        marker = data[i]
        i += 1
        if marker in (0xD8, 0xD9) or (0xD0 <= marker <= 0xD7):
            continue
        if i + 2 > n:
            break
        seg_len = struct.unpack(">H", data[i : i + 2])[0]
        if seg_len < 2 or i + seg_len > n:
            raise ValueError(f"Truncated JPEG segment 0x{marker:02X}")
        if marker in (0xC0, 0xC1, 0xC2):
            height, width = struct.unpack(">HH", data[i + 3 : i + 7])
            return width, height
        i += seg_len
    raise ValueError("No SOF frame header found in JPEG")


def build_attribution_text(meta: dict[str, Any]) -> str:
    return (
        f"{meta['attribution']}\n"
        f"\n"
        f"Source: {meta['source']}\n"
        f"License: {meta['license']}\n"
        f"Scene ID: {meta['scene_id']}\n"
        f"Captured At (UTC): {meta['captured_at']}\n"
        f"Cloud Cover: {meta['cloud_cover_pct']}%\n"
        f"MGRS Tile: {meta['mgrs_tile']} (Source EPSG:{meta['source_epsg']} -> Target {meta['projection']})\n"
        f"BBox (W, S, E, N): {meta['bbox']}\n"
        f"Image: {meta['image']} ({meta['width']}x{meta['height']}, {meta['size_bytes']} bytes, sha256={meta['sha256']})\n"
        f"Reproduce: python3 tools/map/build_satellite.py --fetch --scene-id {meta['scene_id']}\n"
    )


def fetch_and_build(scene_id: str | None) -> dict[str, Any]:
    ctx = _ssl_context()
    bbox = compute_geojson_bbox(GEOJSON_PATH, MARGIN_METERS)
    item = query_stac_scene(bbox, scene_id, ctx)

    props = item["properties"]
    actual_scene_id = str(item["id"])
    captured_at = str(props["datetime"])
    year = captured_at[:4]
    cloud_pct = round(float(props.get("eo:cloud_cover", 0.0)), 2)
    epsg = int(props.get("proj:epsg") or str(props.get("proj:code", "EPSG:32635")).split(":")[-1])
    grid_code = str(props.get("grid:code", "MGRS-35TPJ")).replace("MGRS-", "")
    visual_href = str(item["assets"]["visual"]["href"])

    width, height, rgb = render_warped_rgb(visual_href, epsg, bbox, TARGET_WIDTH, ctx)
    raw_rgb_sha256 = hashlib.sha256(rgb).hexdigest()

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    img_path = OUT_DIR / IMAGE_FILENAME
    encode_jpeg_from_rgb(img_path, width, height, rgb, JPEG_QUALITY)

    img_bytes = img_path.read_bytes()
    img_sha256 = hashlib.sha256(img_bytes).hexdigest()
    if len(img_bytes) > MAX_IMAGE_BYTES:
        raise RuntimeError(f"Generated image exceeds 4 MB budget: {len(img_bytes)} bytes")

    west, south, east, north = bbox
    coords = [
        [west, north],  # top-left
        [east, north],  # top-right
        [east, south],  # bottom-right
        [west, south],  # bottom-left
    ]
    meta: dict[str, Any] = {
        "sat_v": 1,
        "image": IMAGE_FILENAME,
        "format": "jpeg",
        "width": width,
        "height": height,
        "size_bytes": len(img_bytes),
        "sha256": img_sha256,
        "raw_rgb_sha256": raw_rgb_sha256,
        "projection": "EPSG:3857",
        "margin_m": int(MARGIN_METERS),
        "bbox": [west, south, east, north],
        "coordinates": coords,
        "corners_named": {
            "top_left": coords[0],
            "top_right": coords[1],
            "bottom_right": coords[2],
            "bottom_left": coords[3],
        },
        "source": "Copernicus Sentinel-2 L2A (10 m True Color TCI)",
        "license": "Copernicus Open Data (Regulation (EU) 2021/696)",
        "attribution": f"Contains modified Copernicus Sentinel data {year}",
        "scene_id": actual_scene_id,
        "captured_at": captured_at,
        "cloud_cover_pct": cloud_pct,
        "mgrs_tile": grid_code,
        "source_epsg": epsg,
        "stac_collection": STAC_COLLECTION,
        "cog_asset": "visual",
    }

    meta_path = OUT_DIR / META_FILENAME
    meta_path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")

    attr_path = OUT_DIR / ATTRIBUTION_FILENAME
    attr_path.write_text(build_attribution_text(meta), encoding="utf-8")

    return meta


def check_assets(
    out_dir: Path = OUT_DIR,
    geojson_path: Path = GEOJSON_PATH,
    verify_remote: bool = False,
) -> list[str]:
    """Validate offline satellite asset contract. Returns list of error strings (empty = PASS)."""
    errors: list[str] = []
    meta_path = out_dir / META_FILENAME
    attr_path = out_dir / ATTRIBUTION_FILENAME

    if not meta_path.is_file():
        return [f"Missing metadata file: {meta_path}"]

    raw_meta_text = meta_path.read_text(encoding="utf-8")
    if "http://" in raw_meta_text or "https://" in raw_meta_text:
        errors.append("Bundled metadata JSON must not contain http:// or https:// URLs")

    try:
        meta = json.loads(raw_meta_text)
    except json.JSONDecodeError as exc:
        return [f"Invalid JSON in {meta_path}: {exc}"]

    if meta.get("sat_v") != 1:
        errors.append(f"Expected sat_v == 1, got {meta.get('sat_v')}")

    img_name = meta.get("image")
    if not isinstance(img_name, str) or "/" in img_name or "\\" in img_name:
        errors.append(f"Invalid image filename: {img_name!r}")
        return errors

    img_path = out_dir / img_name
    if not img_path.is_file():
        errors.append(f"Missing image file: {img_path}")
        return errors

    img_bytes = img_path.read_bytes()
    if len(img_bytes) == 0:
        errors.append("Image file is empty")
    if len(img_bytes) > MAX_IMAGE_BYTES:
        errors.append(f"Image exceeds 4 MB budget: {len(img_bytes)} > {MAX_IMAGE_BYTES}")
    if meta.get("size_bytes") != len(img_bytes):
        errors.append(f"size_bytes mismatch: meta={meta.get('size_bytes')} actual={len(img_bytes)}")

    actual_sha = hashlib.sha256(img_bytes).hexdigest()
    if meta.get("sha256") != actual_sha:
        errors.append(f"sha256 mismatch: meta={meta.get('sha256')} actual={actual_sha}")

    try:
        w, h = read_jpeg_dimensions(img_bytes)
        if w != meta.get("width") or h != meta.get("height"):
            errors.append(f"Image dimensions mismatch: meta=({meta.get('width')},{meta.get('height')}) actual=({w},{h})")
    except ValueError as exc:
        errors.append(str(exc))

    # Verify corners against nibiru.geojson + 200 m margin.
    expected_bbox = compute_geojson_bbox(geojson_path, MARGIN_METERS)
    actual_bbox = meta.get("bbox")
    if not (isinstance(actual_bbox, list) and len(actual_bbox) == 4):
        errors.append(f"bbox must be [W, S, E, N], got {actual_bbox!r}")
    else:
        for idx, (exp_v, act_v) in enumerate(zip(expected_bbox, actual_bbox)):
            if abs(float(act_v) - exp_v) > CORNER_TOLERANCE_DEG:
                errors.append(f"bbox[{idx}] drift: expected {exp_v}, got {act_v}")

    west, south, east, north = expected_bbox
    expected_coords = [
        [west, north],
        [east, north],
        [east, south],
        [west, south],
    ]
    coords = meta.get("coordinates")
    if not (isinstance(coords, list) and len(coords) == 4):
        errors.append("coordinates must contain 4 [lon, lat] corners (TL, TR, BR, BL)")
    else:
        for i, (exp_pt, act_pt) in enumerate(zip(expected_coords, coords)):
            if not (isinstance(act_pt, list) and len(act_pt) == 2):
                errors.append(f"coordinates[{i}] must be [lon, lat]")
                continue
            if abs(float(act_pt[0]) - exp_pt[0]) > CORNER_TOLERANCE_DEG or abs(float(act_pt[1]) - exp_pt[1]) > CORNER_TOLERANCE_DEG:
                errors.append(f"coordinates[{i}] mismatch: expected {exp_pt}, got {act_pt}")

    # Verify Copernicus Sentinel-2 provenance + attribution.
    scene_id = str(meta.get("scene_id", ""))
    captured_at = str(meta.get("captured_at", ""))
    year = captured_at[:4]
    if not scene_id.startswith(("S2A_", "S2B_", "S2C_")) or not scene_id.endswith("_L2A"):
        errors.append(f"scene_id must be a Copernicus Sentinel-2 L2A scene, got {scene_id!r}")
    if year not in ("2025", "2026"):
        errors.append(f"captured_at must be in 2025-2026, got {captured_at!r}")

    expected_attr = f"Contains modified Copernicus Sentinel data {year}"
    if meta.get("attribution") != expected_attr:
        errors.append(f"attribution must be {expected_attr!r}, got {meta.get('attribution')!r}")

    if not attr_path.is_file():
        errors.append(f"Missing attribution file: {attr_path}")
    else:
        attr_text = attr_path.read_text(encoding="utf-8")
        if expected_attr not in attr_text:
            errors.append(f"{ATTRIBUTION_FILENAME} missing required text: {expected_attr!r}")
        if scene_id not in attr_text or captured_at not in attr_text:
            errors.append(f"{ATTRIBUTION_FILENAME} must document scene_id and captured_at")

    if verify_remote and not errors:
        ctx = _ssl_context()
        item = query_stac_scene(expected_bbox, scene_id, ctx)
        visual_href = str(item["assets"]["visual"]["href"])
        w_r, h_r, rgb_r = render_warped_rgb(visual_href, int(meta["source_epsg"]), expected_bbox, int(meta["width"]), ctx)
        remote_rgb_sha = hashlib.sha256(rgb_r).hexdigest()
        if (w_r, h_r) != (meta["width"], meta["height"]):
            errors.append(f"Remote rebuild dimensions mismatch: {(w_r, h_r)}")
        if remote_rgb_sha != meta.get("raw_rgb_sha256"):
            errors.append(f"Remote RGB hash mismatch: expected {meta.get('raw_rgb_sha256')}, got {remote_rgb_sha}")

    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build or check LinkUp Sentinel-2 offline satellite asset.")
    parser.add_argument("--fetch", action="store_true", help="Fetch public Sentinel-2 L2A COG and rebuild fixtures/map/satellite/")
    parser.add_argument("--scene-id", default=DEFAULT_SCENE_ID, help=f"Pinned Sentinel-2 L2A scene ID (default: {DEFAULT_SCENE_ID}; pass 'auto' for newest cloud-free)")
    parser.add_argument("--check", action="store_true", help="Verify committed fixtures/map/satellite/ offline (CI mode)")
    parser.add_argument("--verify-remote", action="store_true", help="Also re-fetch pinned scene and verify byte-identical warped RGB SHA-256")
    args = parser.parse_args(argv)

    if args.fetch:
        sid = None if args.scene_id == "auto" else args.scene_id
        meta = fetch_and_build(sid)
        print(
            f"OK built {meta['image']} ({meta['width']}x{meta['height']}, "
            f"{meta['size_bytes']} B, scene={meta['scene_id']}, "
            f"sha256={meta['sha256'][:12]}..., raw_rgb={meta['raw_rgb_sha256'][:12]}...)"
        )
        return 0

    errors = check_assets(verify_remote=args.verify_remote)
    if errors:
        for err in errors:
            print(f"FAIL: {err}", file=sys.stderr)
        return 1
    meta = json.loads((OUT_DIR / META_FILENAME).read_text(encoding="utf-8"))
    print(
        f"OK SAT-2a asset verified: {meta['image']} ({meta['width']}x{meta['height']}, "
        f"{meta['size_bytes']} B <= {MAX_IMAGE_BYTES} B, scene={meta['scene_id']}, "
        f"attr='{meta['attribution']}')"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
