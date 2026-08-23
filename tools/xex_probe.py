#!/usr/bin/env python3
"""Small dependency-free XEX2 metadata probe used by this project.

It intentionally does not decrypt/decompress the executable or try to replace
ReXGlue's loader. It only records enough header metadata to make bring-up and
regression checks reproducible.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import struct
from pathlib import Path
from typing import Any

HEADER_NAMES = {
    0x000002FF: "resource_info",
    0x000003FF: "file_format_info",
    0x00010100: "entry_point",
    0x00010201: "image_base",
    0x000103FF: "import_libraries",
    0x00018002: "checksum_timestamp",
    0x000183FF: "original_pe_name",
    0x000200FF: "static_libraries",
    0x00020104: "tls_info",
    0x00020200: "default_stack_size",
    0x00030000: "default_filesystem_cache_size",
    0x00040006: "execution_info",
    0x00040310: "game_ratings",
    0x00040404: "lan_key",
    0x000405FF: "xbox360_logo",
}


def be16(data: bytes, off: int) -> int:
    return struct.unpack_from(">H", data, off)[0]


def be32(data: bytes, off: int) -> int:
    return struct.unpack_from(">I", data, off)[0]


def checked_slice(data: bytes, off: int, size: int) -> bytes:
    if off < 0 or size < 0 or off + size > len(data):
        raise ValueError(f"range 0x{off:X}+0x{size:X} outside file (0x{len(data):X})")
    return data[off : off + size]


def cstrings(blob: bytes) -> list[str]:
    out: list[str] = []
    for raw in blob.split(b"\0"):
        if raw:
            out.append(raw.decode("ascii", errors="replace"))
    return out


def parse(path: Path) -> dict[str, Any]:
    data = path.read_bytes()
    if len(data) < 0x18 or data[:4] != b"XEX2":
        raise ValueError("not a XEX2 executable")

    module_flags = be32(data, 0x04)
    pe_data_offset = be32(data, 0x08)
    reserved = be32(data, 0x0C)
    security_info_offset = be32(data, 0x10)
    header_count = be32(data, 0x14)

    optional: list[dict[str, Any]] = []
    by_key: dict[int, int] = {}
    for i in range(header_count):
        off = 0x18 + i * 8
        checked_slice(data, off, 8)
        key = be32(data, off)
        value = be32(data, off + 4)
        by_key[key] = value
        optional.append(
            {
                "key": f"0x{key:08X}",
                "name": HEADER_NAMES.get(key, "unknown"),
                "value": f"0x{value:08X}",
            }
        )

    image_base = by_key.get(0x00010201)
    entry_point = by_key.get(0x00010100)

    file_format: dict[str, Any] | None = None
    ff = by_key.get(0x000003FF)
    if ff is not None:
        checked_slice(data, ff, 8)
        info_size = be32(data, ff)
        enc = be16(data, ff + 4)
        comp = be16(data, ff + 6)
        file_format = {
            "offset": f"0x{ff:08X}",
            "info_size": f"0x{info_size:X}",
            "encryption_type": enc,
            "compression_type": comp,
        }

    original_name: str | None = None
    name_off = by_key.get(0x000183FF)
    if name_off is not None:
        checked_slice(data, name_off, 4)
        block_size = be32(data, name_off)
        raw = checked_slice(data, name_off + 4, max(0, block_size - 4))
        original_name = raw.split(b"\0", 1)[0].decode("ascii", errors="replace")

    imports: dict[str, Any] | None = None
    imp_off = by_key.get(0x000103FF)
    if imp_off is not None:
        checked_slice(data, imp_off, 12)
        total_size = be32(data, imp_off)
        string_table_size = be32(data, imp_off + 4)
        library_count = be32(data, imp_off + 8)
        strings = checked_slice(data, imp_off + 12, string_table_size)
        imports = {
            "offset": f"0x{imp_off:08X}",
            "total_size": f"0x{total_size:X}",
            "string_table_size": string_table_size,
            "library_count": library_count,
            "libraries": cstrings(strings)[:library_count],
        }

    static_libraries: list[dict[str, Any]] = []
    libs_off = by_key.get(0x000200FF)
    if libs_off is not None:
        checked_slice(data, libs_off, 4)
        block_size = be32(data, libs_off)
        if block_size >= 4:
            count = (block_size - 4) // 16
            for i in range(count):
                record = checked_slice(data, libs_off + 4 + i * 16, 16)
                name = record[:8].split(b"\0", 1)[0].decode("ascii", errors="replace")
                static_libraries.append({"name": name, "metadata_hex": record[8:].hex()})

    execution: dict[str, Any] | None = None
    ex_off = by_key.get(0x00040006)
    if ex_off is not None:
        checked_slice(data, ex_off, 24)
        media_id, version, base_version, title_id = struct.unpack_from(">IIII", data, ex_off)
        platform = data[ex_off + 16]
        executable_type = data[ex_off + 17]
        disc_number = data[ex_off + 18]
        disc_count = data[ex_off + 19]
        savegame_id = be32(data, ex_off + 20)
        execution = {
            "offset": f"0x{ex_off:08X}",
            "media_id": f"0x{media_id:08X}",
            "version": f"0x{version:08X}",
            "base_version": f"0x{base_version:08X}",
            "title_id": f"0x{title_id:08X}",
            "platform": platform,
            "executable_type": executable_type,
            "disc_number": disc_number,
            "disc_count": disc_count,
            "savegame_id": f"0x{savegame_id:08X}",
        }

    sha256 = hashlib.sha256(data).hexdigest()
    md5 = hashlib.md5(data).hexdigest()  # used only as a binary identity fingerprint
    return {
        "file": path.name,
        "size_bytes": len(data),
        "sha256": sha256,
        "md5": md5,
        "xex": {
            "magic": "XEX2",
            "module_flags": f"0x{module_flags:08X}",
            "pe_data_offset": f"0x{pe_data_offset:08X}",
            "reserved": f"0x{reserved:08X}",
            "security_info_offset": f"0x{security_info_offset:08X}",
            "optional_header_count": header_count,
            "image_base": f"0x{image_base:08X}" if image_base is not None else None,
            "entry_point": f"0x{entry_point:08X}" if entry_point is not None else None,
            "entry_rva": f"0x{entry_point - image_base:08X}"
            if image_base is not None and entry_point is not None
            else None,
            "default_stack_size": f"0x{by_key[0x00020200]:X}"
            if 0x00020200 in by_key
            else None,
            "original_pe_name": original_name,
            "file_format": file_format,
            "imports": imports,
            "static_libraries": static_libraries,
            "execution_info": execution,
            "optional_headers": optional,
        },
    }


def markdown(report: dict[str, Any]) -> str:
    x = report["xex"]
    ex = x.get("execution_info") or {}
    imp = x.get("imports") or {}
    ff = x.get("file_format") or {}
    libs = x.get("static_libraries") or []
    lines = [
        "# Cars Xbox 360 — XEX report",
        "",
        "Generated by `tools/xex_probe.py` from the user-supplied executable.",
        "",
        "## Identity",
        "",
        f"- File: `{report['file']}`",
        f"- Size: `{report['size_bytes']}` bytes",
        f"- SHA-256: `{report['sha256']}`",
        f"- MD5: `{report['md5']}`",
        f"- Internal PE name: `{x.get('original_pe_name')}`",
        "",
        "## XEX execution",
        "",
        f"- Image base: `{x.get('image_base')}`",
        f"- Entry point: `{x.get('entry_point')}`",
        f"- Entry RVA: `{x.get('entry_rva')}`",
        f"- Default stack: `{x.get('default_stack_size')}`",
        f"- Encryption type: `{ff.get('encryption_type')}`",
        f"- Compression type: `{ff.get('compression_type')}`",
        f"- Title ID: `{ex.get('title_id')}`",
        f"- Media ID: `{ex.get('media_id')}`",
        f"- Disc: `{ex.get('disc_number')}/{ex.get('disc_count')}`",
        "",
        "## Imports",
        "",
    ]
    for name in imp.get("libraries", []):
        lines.append(f"- `{name}`")
    lines += ["", "## Static libraries", ""]
    for item in libs:
        lines.append(f"- `{item['name']}`")
    lines += ["", "## Optional headers", ""]
    for item in x.get("optional_headers", []):
        lines.append(f"- `{item['key']}` — {item['name']}: `{item['value']}`")
    lines.append("")
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("xex", type=Path)
    ap.add_argument("--json", type=Path)
    ap.add_argument("--markdown", type=Path)
    args = ap.parse_args()
    report = parse(args.xex.resolve())
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.markdown:
        args.markdown.parent.mkdir(parents=True, exist_ok=True)
        args.markdown.write_text(markdown(report), encoding="utf-8")
    if not args.json and not args.markdown:
        print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
