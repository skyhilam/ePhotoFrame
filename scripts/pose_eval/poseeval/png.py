"""Pure-Python PNG decoder/encoder, sips bridge, and perceptual aHash helpers."""

from __future__ import annotations

import hashlib
import os
import struct
import subprocess
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
DEFAULT_SIPS_BIN = "/usr/bin/sips"

_COLOR_TYPE_TO_CHANNELS: Dict[int, int] = {
    0: 1,  # Grayscale
    2: 3,  # RGB
    4: 2,  # Grayscale + Alpha
    6: 4,  # RGBA
}

_CHANNELS_TO_COLOR_TYPE: Dict[int, int] = {
    1: 0,
    2: 4,
    3: 2,
    4: 6,
}

# Reasonable safety guard against malformed headers claiming huge allocations.
MAX_PNG_DIMENSION = 32768
MAX_RAW_IMAGE_BYTES = 256 * 1024 * 1024


class ImageDecodeError(ValueError):
    """Raised when an image cannot be decoded or converted cleanly."""


@dataclass(frozen=True)
class DecodedImage:
    """Decoded image with pixel values normalized to [0.0, 1.0]."""

    width: int
    height: int
    channels: int
    bit_depth: int
    color_type: int
    pixels: Tuple[float, ...]


def _paeth_predictor(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _unfilter_scanlines(
    raw: bytes,
    width: int,
    height: int,
    channels: int,
    bit_depth: int,
) -> bytes:
    bytes_per_sample = bit_depth // 8
    bpp = channels * bytes_per_sample
    stride = width * bpp
    expected_len = height * (1 + stride)
    if len(raw) != expected_len:
        raise ImageDecodeError(
            f"Decompressed PNG byte length {len(raw)} does not match expected {expected_len}"
        )

    out = bytearray(height * stride)
    prev = bytearray(stride)
    view = memoryview(raw)

    for row in range(height):
        row_offset = row * (1 + stride)
        ftype = view[row_offset]
        line = view[row_offset + 1 : row_offset + 1 + stride]
        recon = bytearray(stride)

        if ftype == 0:
            recon[:] = line
        elif ftype == 1:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                recon[i] = (line[i] + a) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                recon[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                a = recon[i - bpp] if i >= bpp else 0
                b = prev[i]
                recon[i] = (line[i] + ((a + b) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                if i >= bpp:
                    a = recon[i - bpp]
                    c = prev[i - bpp]
                else:
                    a = 0
                    c = 0
                b = prev[i]
                p = a + b - c
                pa = abs(p - a)
                pb = abs(p - b)
                pc = abs(p - c)
                if pa <= pb and pa <= pc:
                    pr = a
                elif pb <= pc:
                    pr = b
                else:
                    pr = c
                recon[i] = (line[i] + pr) & 0xFF
        else:
            raise ImageDecodeError(f"Unsupported PNG scanline filter type: {ftype}")

        out_start = row * stride
        out[out_start : out_start + stride] = recon
        prev = recon

    return bytes(out)


def decode_png_bytes(data: bytes) -> DecodedImage:
    """Decode a non-interlaced 8-bit or 16-bit Grayscale/RGB/RGBA PNG."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise ImageDecodeError("PNG data must be bytes")
    raw_bytes = bytes(data)
    if len(raw_bytes) < 8 or raw_bytes[:8] != PNG_SIGNATURE:
        raise ImageDecodeError("Invalid PNG signature")

    pos = 8
    total_len = len(raw_bytes)
    ihdr_parsed = False
    seen_iend = False
    idat_parts: List[bytes] = []

    width = 0
    height = 0
    bit_depth = 0
    color_type = 0
    channels = 0

    while pos < total_len:
        if pos + 12 > total_len:
            raise ImageDecodeError("Truncated PNG chunk header")
        chunk_len = struct.unpack_from(">I", raw_bytes, pos)[0]
        chunk_type = raw_bytes[pos + 4 : pos + 8]
        data_start = pos + 8
        data_end = data_start + chunk_len
        if data_end + 4 > total_len:
            raise ImageDecodeError(f"Truncated PNG chunk {chunk_type!r}")
        chunk_data = raw_bytes[data_start:data_end]
        expected_crc = struct.unpack_from(">I", raw_bytes, data_end)[0]
        actual_crc = zlib.crc32(chunk_type + chunk_data) & 0xFFFFFFFF
        if actual_crc != expected_crc:
            raise ImageDecodeError(f"CRC mismatch in PNG chunk {chunk_type!r}")
        pos = data_end + 4

        if not ihdr_parsed:
            if chunk_type != b"IHDR":
                raise ImageDecodeError("First PNG chunk must be IHDR")
            if chunk_len != 13:
                raise ImageDecodeError(f"Invalid IHDR length: {chunk_len}")
            width, height, bit_depth, color_type, comp, flt, interlace = struct.unpack(
                ">IIBBBBB", chunk_data
            )
            if width == 0 or height == 0:
                raise ImageDecodeError("PNG dimensions must be positive")
            if width > MAX_PNG_DIMENSION or height > MAX_PNG_DIMENSION:
                raise ImageDecodeError(f"PNG dimensions exceed safety limit: {width}x{height}")
            if comp != 0:
                raise ImageDecodeError(f"Unsupported PNG compression method: {comp}")
            if flt != 0:
                raise ImageDecodeError(f"Unsupported PNG filter method: {flt}")
            if interlace != 0:
                raise ImageDecodeError(
                    f"Interlaced PNG is not supported (interlace_method={interlace})"
                )
            if color_type == 3:
                raise ImageDecodeError(
                    "Indexed-color (palette) PNG is not supported (color_type=3)"
                )
            if color_type not in _COLOR_TYPE_TO_CHANNELS:
                raise ImageDecodeError(f"Unsupported PNG color_type: {color_type}")
            if bit_depth not in (8, 16):
                raise ImageDecodeError(
                    f"Unsupported PNG bit_depth={bit_depth}; only 8-bit and 16-bit are supported"
                )
            channels = _COLOR_TYPE_TO_CHANNELS[color_type]
            raw_estimate = height * (1 + width * channels * (bit_depth // 8))
            if raw_estimate > MAX_RAW_IMAGE_BYTES:
                raise ImageDecodeError("PNG image exceeds maximum decoded byte limit")
            ihdr_parsed = True
        elif chunk_type == b"IDAT":
            if seen_iend:
                raise ImageDecodeError("IDAT chunk found after IEND")
            idat_parts.append(chunk_data)
        elif chunk_type == b"IEND":
            if chunk_len != 0:
                raise ImageDecodeError("IEND chunk must have zero length")
            seen_iend = True
            break

    if not ihdr_parsed:
        raise ImageDecodeError("Missing IHDR chunk")
    if not seen_iend:
        raise ImageDecodeError("Missing IEND chunk")
    if not idat_parts:
        raise ImageDecodeError("Missing IDAT chunk")

    try:
        decompressed = zlib.decompress(b"".join(idat_parts))
    except zlib.error as exc:
        raise ImageDecodeError(f"zlib decompression failed: {exc}") from exc

    unfiltered = _unfilter_scanlines(decompressed, width, height, channels, bit_depth)
    sample_count = width * height * channels

    if bit_depth == 8:
        inv = 1.0 / 255.0
        pixels = tuple(b * inv for b in unfiltered)
    else:
        samples = struct.unpack(f">{sample_count}H", unfiltered)
        inv = 1.0 / 65535.0
        pixels = tuple(s * inv for s in samples)

    return DecodedImage(
        width=width,
        height=height,
        channels=channels,
        bit_depth=bit_depth,
        color_type=color_type,
        pixels=pixels,
    )


def decode_png(path: Path) -> DecodedImage:
    """Read and decode a PNG file from disk."""
    try:
        data = Path(path).read_bytes()
    except OSError as exc:
        raise ImageDecodeError(f"Unable to read PNG file {path}: {exc}") from exc
    return decode_png_bytes(data)


def _pack_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def encode_png_bytes(
    width: int,
    height: int,
    channels: int,
    pixels: Sequence[float],
    bit_depth: int = 8,
    filter_type: int = 0,
) -> bytes:
    """Encode normalized [0.0, 1.0] pixels into a non-interlaced PNG."""
    if width <= 0 or height <= 0:
        raise ValueError("Image width and height must be positive")
    if channels not in _CHANNELS_TO_COLOR_TYPE:
        raise ValueError(f"Unsupported channel count: {channels}")
    if bit_depth not in (8, 16):
        raise ValueError(f"Unsupported bit_depth: {bit_depth}")
    if filter_type not in (0, 1, 2, 3, 4):
        raise ValueError(f"Unsupported PNG filter_type: {filter_type}")

    expected_samples = width * height * channels
    if len(pixels) != expected_samples:
        raise ValueError(
            f"Expected {expected_samples} pixel values, got {len(pixels)}"
        )

    color_type = _CHANNELS_TO_COLOR_TYPE[channels]
    if bit_depth == 8:
        raw_samples = bytes(
            0 if v <= 0.0 else (255 if v >= 1.0 else int(round(v * 255.0)))
            for v in pixels
        )
    else:
        int_samples = [
            0 if v <= 0.0 else (65535 if v >= 1.0 else int(round(v * 65535.0)))
            for v in pixels
        ]
        raw_samples = struct.pack(f">{expected_samples}H", *int_samples)

    bpp = channels * (bit_depth // 8)
    stride = width * bpp
    filtered = bytearray(height * (1 + stride))
    prev = bytes(stride)

    for row in range(height):
        src_start = row * stride
        cur = raw_samples[src_start : src_start + stride]
        dst_start = row * (1 + stride)
        filtered[dst_start] = filter_type
        out_slice = dst_start + 1

        if filter_type == 0:
            filtered[out_slice : out_slice + stride] = cur
        elif filter_type == 1:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                filtered[out_slice + i] = (cur[i] - a) & 0xFF
        elif filter_type == 2:
            for i in range(stride):
                filtered[out_slice + i] = (cur[i] - prev[i]) & 0xFF
        elif filter_type == 3:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                filtered[out_slice + i] = (cur[i] - ((a + prev[i]) >> 1)) & 0xFF
        else:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                c = prev[i - bpp] if i >= bpp else 0
                b = prev[i]
                filtered[out_slice + i] = (cur[i] - _paeth_predictor(a, b, c)) & 0xFF

        prev = cur

    ihdr = struct.pack(">IIBBBBB", width, height, bit_depth, color_type, 0, 0, 0)
    compressed = zlib.compress(bytes(filtered), level=6)
    return (
        PNG_SIGNATURE
        + _pack_chunk(b"IHDR", ihdr)
        + _pack_chunk(b"IDAT", compressed)
        + _pack_chunk(b"IEND", b"")
    )


def encode_png(
    path: Path,
    width: int,
    height: int,
    channels: int,
    pixels: Sequence[float],
    bit_depth: int = 8,
    filter_type: int = 0,
) -> None:
    """Write normalized [0.0, 1.0] pixels to a PNG file."""
    data = encode_png_bytes(
        width=width,
        height=height,
        channels=channels,
        pixels=pixels,
        bit_depth=bit_depth,
        filter_type=filter_type,
    )
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)


def load_image(path: Path, sips_bin: str = DEFAULT_SIPS_BIN) -> DecodedImage:
    """Load PNG directly or convert non-PNG images via /usr/bin/sips into a temp dir."""
    src = Path(path)
    if not src.is_file():
        raise ImageDecodeError(f"Image file does not exist: {src}")

    try:
        with src.open("rb") as fh:
            header = fh.read(8)
    except OSError as exc:
        raise ImageDecodeError(f"Unable to read image file {src}: {exc}") from exc

    if header == PNG_SIGNATURE:
        return decode_png(src)

    if src.suffix.lower() == ".png":
        raise ImageDecodeError(f"File has .png extension without PNG signature: {src}")

    if not sips_bin or not os.path.isfile(sips_bin) or not os.access(sips_bin, os.X_OK):
        raise ImageDecodeError(
            f"Non-PNG conversion requires executable sips at {sips_bin!r}"
        )

    with tempfile.TemporaryDirectory(prefix="pose_eval_sips_") as tmpdir:
        out_png = Path(tmpdir) / "converted.png"
        try:
            proc = subprocess.run(
                [sips_bin, "-s", "format", "png", str(src), "--out", str(out_png)],
                capture_output=True,
                text=True,
                check=False,
            )
        except OSError as exc:
            raise ImageDecodeError(f"Failed executing sips for {src}: {exc}") from exc

        if proc.returncode != 0 or not out_png.is_file() or out_png.stat().st_size == 0:
            detail = (proc.stderr or proc.stdout or "").strip()
            raise ImageDecodeError(
                f"sips conversion failed for {src} (exit={proc.returncode}): {detail}"
            )

        return decode_png(out_png)


def _pixel_luminance(img: DecodedImage, pixel_idx: int) -> float:
    base = pixel_idx * img.channels
    if img.channels <= 2:
        return img.pixels[base]
    r = img.pixels[base]
    g = img.pixels[base + 1]
    b = img.pixels[base + 2]
    return 0.299 * r + 0.587 * g + 0.114 * b


def compute_ahash(img: DecodedImage) -> int:
    """Compute a 64-bit 8x8 average perceptual hash (aHash) from decoded pixels."""
    w = img.width
    h = img.height
    grid_vals: List[float] = []

    for gy in range(8):
        y0 = (gy * h) // 8
        y1 = ((gy + 1) * h) // 8
        if y1 <= y0:
            y0 = min(h - 1, y0)
            y1 = y0 + 1
        for gx in range(8):
            x0 = (gx * w) // 8
            x1 = ((gx + 1) * w) // 8
            if x1 <= x0:
                x0 = min(w - 1, x0)
                x1 = x0 + 1
            acc = 0.0
            count = 0
            for y in range(y0, y1):
                row_base = y * w
                for x in range(x0, x1):
                    acc += _pixel_luminance(img, row_base + x)
                    count += 1
            grid_vals.append(acc / count if count else 0.0)

    mean_val = sum(grid_vals) / 64.0
    bits = 0
    for idx, val in enumerate(grid_vals):
        if val >= mean_val:
            bits |= 1 << idx
    return bits


def ahash_hamming(hash_a: int, hash_b: int) -> int:
    """Return Hamming distance between two 64-bit aHash values (Python 3.9 safe)."""
    return bin(hash_a ^ hash_b).count("1")


def sha256_file(path: Path) -> str:
    """Compute SHA-256 hex digest of a file."""
    digest = hashlib.sha256()
    with Path(path).open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()
