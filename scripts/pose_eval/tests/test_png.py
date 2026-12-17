"""Tests for pure-Python PNG encoder/decoder, filters, sips conversion, and aHash."""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path

from poseeval.png import (
    DEFAULT_SIPS_BIN,
    PNG_SIGNATURE,
    ImageDecodeError,
    ahash_hamming,
    compute_ahash,
    decode_png,
    decode_png_bytes,
    encode_png,
    encode_png_bytes,
    load_image,
)


def _pack_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)


class PngTests(unittest.TestCase):
    def test_roundtrip_8bit_and_16bit_all_channels_and_filters(self) -> None:
        w, h = 7, 5
        for channels in (1, 2, 3, 4):
            for bit_depth in (8, 16):
                denom = 255.0 if bit_depth == 8 else 65535.0
                pixels = [
                    ((idx * 97 + c * 31) % (256 if bit_depth == 8 else 65536)) / denom
                    for idx in range(w * h)
                    for c in range(channels)
                ]
                for ftype in (0, 1, 2, 3, 4):
                    raw = encode_png_bytes(
                        width=w,
                        height=h,
                        channels=channels,
                        pixels=pixels,
                        bit_depth=bit_depth,
                        filter_type=ftype,
                    )
                    decoded = decode_png_bytes(raw)
                    self.assertEqual(decoded.width, w)
                    self.assertEqual(decoded.height, h)
                    self.assertEqual(decoded.channels, channels)
                    self.assertEqual(decoded.bit_depth, bit_depth)
                    self.assertEqual(len(decoded.pixels), len(pixels))
                    tol = 1e-6 if bit_depth == 8 else 1e-7
                    for a, b in zip(pixels, decoded.pixels):
                        self.assertAlmostEqual(a, b, delta=tol)

    def test_16bit_normalized_to_0_1(self) -> None:
        pixels = [0.0, 0.5, 1.0, 32768 / 65535.0, 1.0 / 65535.0, 65534.0 / 65535.0]
        raw = encode_png_bytes(2, 1, 3, pixels, bit_depth=16, filter_type=4)
        decoded = decode_png_bytes(raw)
        self.assertEqual(decoded.bit_depth, 16)
        self.assertTrue(all(0.0 <= p <= 1.0 for p in decoded.pixels))
        self.assertAlmostEqual(decoded.pixels[0], 0.0, places=7)
        self.assertAlmostEqual(decoded.pixels[2], 1.0, places=7)
        self.assertAlmostEqual(decoded.pixels[4], 1.0 / 65535.0, places=7)

    def test_palette_and_interlaced_png_rejected(self) -> None:
        ihdr_palette = struct.pack(">IIBBBBB", 2, 2, 8, 3, 0, 0, 0)
        palette_png = (
            PNG_SIGNATURE
            + _pack_chunk(b"IHDR", ihdr_palette)
            + _pack_chunk(b"PLTE", b"\x00\x00\x00\xff\xff\xff")
            + _pack_chunk(b"IDAT", zlib.compress(b"\x00\x00\x00\x00\x00\x00"))
            + _pack_chunk(b"IEND", b"")
        )
        with self.assertRaisesRegex(ImageDecodeError, "palette"):
            decode_png_bytes(palette_png)

        ihdr_interlaced = struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 1)
        interlaced_png = (
            PNG_SIGNATURE
            + _pack_chunk(b"IHDR", ihdr_interlaced)
            + _pack_chunk(b"IDAT", zlib.compress(b"\x00" * 14))
            + _pack_chunk(b"IEND", b"")
        )
        with self.assertRaisesRegex(ImageDecodeError, "Interlaced"):
            decode_png_bytes(interlaced_png)

    def test_sips_conversion_roundtrip(self) -> None:
        if not os.path.isfile(DEFAULT_SIPS_BIN) or not os.access(DEFAULT_SIPS_BIN, os.X_OK):
            self.skipTest(f"sips binary unavailable at {DEFAULT_SIPS_BIN!r}")

        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            src_png = tmp / "source.png"
            w, h = 16, 16
            pixels = [0.25 if (i % 3 == 0) else 0.75 for i in range(w * h * 3)]
            encode_png(src_png, w, h, 3, pixels, bit_depth=8)

            jpg_path = tmp / "converted.jpg"
            try:
                proc = subprocess.run(
                    [
                        DEFAULT_SIPS_BIN,
                        "-s",
                        "format",
                        "jpeg",
                        str(src_png),
                        "--out",
                        str(jpg_path),
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )
            except OSError as exc:
                self.skipTest(f"sips unavailable in this environment (oserror={exc})")

            if proc.returncode != 0 or not jpg_path.is_file() or jpg_path.stat().st_size == 0:
                stderr = (proc.stderr or "").strip()
                detail = stderr or (proc.stdout or "").strip() or "no output produced"
                self.skipTest(
                    f"sips unavailable in this environment (exit={proc.returncode}): {detail}"
                )

            img = load_image(jpg_path, sips_bin=DEFAULT_SIPS_BIN)
            self.assertEqual((img.width, img.height), (w, h))

    def test_missing_sips_binary_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            jpg_path = Path(tmpdir) / "fake.jpg"
            jpg_path.write_bytes(b"fake-jpeg")
            with self.assertRaisesRegex(ImageDecodeError, "sips"):
                load_image(jpg_path, sips_bin="/nonexistent/sips_binary")

    def test_failing_sips_binary_raises_decode_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            fake_sips = tmp / "fake_sips"
            fake_sips.write_text("#!/bin/sh\necho denied >&2\nexit 13\n", encoding="utf-8")
            os.chmod(fake_sips, 0o755)

            jpg_path = tmp / "sample.jpg"
            jpg_path.write_bytes(b"fake-jpeg")
            with self.assertRaisesRegex(ImageDecodeError, "sips") as ctx:
                load_image(jpg_path, sips_bin=str(fake_sips))
            self.assertIn("exit=13", str(ctx.exception))
            self.assertIn("denied", str(ctx.exception))

    def test_corrupt_png_without_signature_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            bad_png = Path(tmpdir) / "bad.png"
            bad_png.write_bytes(b"not-a-png")
            with self.assertRaises(ImageDecodeError):
                load_image(bad_png)

    def test_ahash_identical_vs_different(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            p1 = tmp / "a.png"
            p2 = tmp / "b.png"
            px_a = [((x + y) / 30.0) for y in range(16) for x in range(16)]
            px_b = [(1.0 - ((x + y) / 30.0)) for y in range(16) for x in range(16)]
            encode_png(p1, 16, 16, 1, px_a, bit_depth=8)
            encode_png(p2, 16, 16, 1, px_b, bit_depth=8)
            ha = compute_ahash(decode_png(p1))
            hb = compute_ahash(decode_png(p2))
            self.assertEqual(ahash_hamming(ha, ha), 0)
            self.assertGreater(ahash_hamming(ha, hb), 20)


if __name__ == "__main__":
    unittest.main()
