#!/usr/bin/env python3
"""
Preserve custom non-Liquid-Glass fallback icons from Assets.xcassets alongside
Icon Composer (.icon) IconImageStack assets in the compiled Assets.car.

Xcode 26.1+ ignores --enable-icon-stack-fallback-generation=disabled and
flattens AppIcon.icon (with pre-baked Liquid Glass reflections) over
AppIcon.appiconset for pre-26 OSes. This script compiles Assets.xcassets alone
with the active toolchain's actool and swaps only the flat AppIcon renditions
(and standalone AppIcon*.png / AppIcon.icns files) into the built bundle,
leaving IconImageStack / IconGroup / Color / Gradient / Vector assets for
iOS/macOS 26+ untouched.
"""

from __future__ import annotations

import ctypes
import glob
import os
import shutil
import struct
import subprocess
import sys
import tempfile


def load_bom():
    bom = ctypes.CDLL("/System/Library/PrivateFrameworks/Bom.framework/Bom")
    bom.BOMStorageOpen.restype = ctypes.c_void_p
    bom.BOMStorageOpen.argtypes = [ctypes.c_char_p, ctypes.c_bool]
    bom.BOMStorageGetNamedBlock.restype = ctypes.c_uint32
    bom.BOMStorageGetNamedBlock.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    bom.BOMStorageSizeOfBlock.restype = ctypes.c_size_t
    bom.BOMStorageSizeOfBlock.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    bom.BOMStorageCopyFromBlock.restype = ctypes.c_int
    bom.BOMStorageCopyFromBlock.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p]
    bom.BOMStorageCopyToBlock.restype = ctypes.c_int
    bom.BOMStorageCopyToBlock.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_size_t]
    bom.BOMTreeOpenWithName.restype = ctypes.c_void_p
    bom.BOMTreeOpenWithName.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_bool]
    bom.BOMTreeIteratorNew.restype = ctypes.c_void_p
    bom.BOMTreeIteratorNew.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    bom.BOMTreeIteratorIsAtEnd.restype = ctypes.c_bool
    bom.BOMTreeIteratorIsAtEnd.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorKey.restype = ctypes.c_void_p
    bom.BOMTreeIteratorKey.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorKeySize.restype = ctypes.c_size_t
    bom.BOMTreeIteratorKeySize.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorValue.restype = ctypes.c_void_p
    bom.BOMTreeIteratorValue.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorValueSize.restype = ctypes.c_size_t
    bom.BOMTreeIteratorValueSize.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorNext.argtypes = [ctypes.c_void_p]
    bom.BOMTreeIteratorFree.argtypes = [ctypes.c_void_p]
    bom.BOMTreeSetValue.restype = ctypes.c_int
    bom.BOMTreeSetValue.argtypes = [
        ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int
    ]
    bom.BOMTreeRemoveValue.restype = ctypes.c_int
    bom.BOMTreeRemoveValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t]
    bom.BOMTreeCommit.restype = ctypes.c_int
    bom.BOMTreeCommit.argtypes = [ctypes.c_void_p]
    bom.BOMTreeFree.argtypes = [ctypes.c_void_p]
    bom.BOMStorageCommit.restype = ctypes.c_int
    bom.BOMStorageCommit.argtypes = [ctypes.c_void_p]
    bom.BOMStorageCompact.restype = ctypes.c_int
    bom.BOMStorageCompact.argtypes = [ctypes.c_void_p]
    bom.BOMStorageFree.argtypes = [ctypes.c_void_p]
    return bom


def read_block(bom, storage, name: bytes) -> bytes:
    block_id = bom.BOMStorageGetNamedBlock(storage, name)
    if not block_id:
        raise RuntimeError(f"Missing BOM block {name!r}")
    size = bom.BOMStorageSizeOfBlock(storage, block_id)
    buf = ctypes.create_string_buffer(size)
    if bom.BOMStorageCopyFromBlock(storage, block_id, buf) != 0:
        raise RuntimeError(f"Failed reading BOM block {name!r}")
    return buf.raw


def read_keyformat(bom, storage) -> tuple[int, ...]:
    raw = read_block(bom, storage, b"KEYFORMAT")
    _, _, count = struct.unpack_from("<4sII", raw, 0)
    return struct.unpack_from(f"<{count}I", raw, 12)


def read_tree(bom, storage, name: bytes) -> dict[bytes, bytes]:
    tree = bom.BOMTreeOpenWithName(storage, name, False)
    if not tree:
        return {}
    out: dict[bytes, bytes] = {}
    it = bom.BOMTreeIteratorNew(tree, None, 0, 0)
    while not bom.BOMTreeIteratorIsAtEnd(it):
        k = ctypes.string_at(bom.BOMTreeIteratorKey(it), bom.BOMTreeIteratorKeySize(it))
        v = ctypes.string_at(bom.BOMTreeIteratorValue(it), bom.BOMTreeIteratorValueSize(it))
        out[k] = v
        bom.BOMTreeIteratorNext(it)
    bom.BOMTreeIteratorFree(it)
    bom.BOMTreeFree(tree)
    return out


def decode_key(attrs: tuple[int, ...], raw_key: bytes) -> dict[int, int]:
    return dict(zip(attrs, struct.unpack(f"<{len(raw_key) // 2}H", raw_key)))


def encode_key(attrs: tuple[int, ...], mapping: dict[int, int]) -> bytes:
    return struct.pack(f"<{len(attrs)}H", *(mapping.get(a, 0) for a in attrs))


def facet_identifier(facets: dict[bytes, bytes], icon_name: bytes) -> int:
    raw = facets.get(icon_name)
    if raw is None:
        raise RuntimeError(f"Facet {icon_name!r} not found in FACETKEYS")
    _, _, count = struct.unpack_from("<HHH", raw, 0)
    pairs = dict(struct.unpack_from("<HH", raw, 6 + 4 * i) for i in range(count))
    return pairs[17]


def rendition_name(csi: bytes) -> str:
    if len(csi) < 168:
        return ""
    return csi[40:168].split(b"\x00", 1)[0].decode("utf-8", errors="replace")


def needs_patch(bom, car_path: str, icon_name: bytes) -> bool:
    st = bom.BOMStorageOpen(car_path.encode(), False)
    if not st:
        raise RuntimeError(f"Could not open {car_path}")
    try:
        attrs = read_keyformat(bom, st)
        facets = read_tree(bom, st, b"FACETKEYS")
        if icon_name not in facets:
            return False
        icon_id = facet_identifier(facets, icon_name)
        rends = read_tree(bom, st, b"RENDITIONS")
        prefix = icon_name.decode("utf-8")
        has_stack = False
        has_flattened_glass = False
        for k, v in rends.items():
            kd = decode_key(attrs, k)
            if kd.get(1) == 85 and kd.get(17) == icon_id:
                if kd.get(2) == 245:
                    has_stack = True
                elif kd.get(2) == 220 and rendition_name(v).startswith(prefix):
                    has_flattened_glass = True
        return has_stack and has_flattened_glass
    finally:
        bom.BOMStorageFree(st)


def merge_legacy_icon(bom, glass_car: str, flat_car: str, icon_name: bytes) -> tuple[int, int]:
    flat_st = bom.BOMStorageOpen(flat_car.encode(), False)
    if not flat_st:
        raise RuntimeError(f"Could not open {flat_car}")
    try:
        flat_attrs = read_keyformat(bom, flat_st)
        flat_facets = read_tree(bom, flat_st, b"FACETKEYS")
        flat_apps = {
            k.decode(): struct.unpack("<H", v)[0]
            for k, v in read_tree(bom, flat_st, b"APPEARANCEKEYS").items()
        }
        flat_rends = read_tree(bom, flat_st, b"RENDITIONS")
        flat_id = facet_identifier(flat_facets, icon_name)
    finally:
        bom.BOMStorageFree(flat_st)

    glass_st = bom.BOMStorageOpen(glass_car.encode(), True)
    if not glass_st:
        raise RuntimeError(f"Could not open {glass_car} for writing")
    try:
        glass_attrs = read_keyformat(bom, glass_st)
        glass_facets = read_tree(bom, glass_st, b"FACETKEYS")
        glass_apps = {
            k.decode(): struct.unpack("<H", v)[0]
            for k, v in read_tree(bom, glass_st, b"APPEARANCEKEYS").items()
        }
        glass_rends = read_tree(bom, glass_st, b"RENDITIONS")
        glass_id = facet_identifier(glass_facets, icon_name)

        flat_app_name = {v: k for k, v in flat_apps.items()}
        app_id_map = {fid: glass_apps[name] for fid, name in flat_app_name.items() if name in glass_apps}

        # Preserve device thinning if Xcode thinned the primary Assets.car to specific idioms.
        allowed_idioms: set[int] | None = None
        if 15 in glass_attrs:
            allowed_idioms = {
                decode_key(glass_attrs, k)[15]
                for k in glass_rends
                if decode_key(glass_attrs, k).get(1) == 85
                and decode_key(glass_attrs, k).get(17) == glass_id
                and decode_key(glass_attrs, k).get(2) in (218, 220)
            }

        other_packed = False
        for k, v in glass_rends.items():
            kd = decode_key(glass_attrs, k)
            layout = struct.unpack_from("<H", v, 36)[0] if len(v) >= 40 else -1
            if layout == 1003 and not (kd.get(1) == 85 and kd.get(17) == glass_id and kd.get(2) == 220):
                other_packed = True

        replace_packed = any(
            decode_key(flat_attrs, k).get(1) == 9 and decode_key(flat_attrs, k).get(2) == 181
            for k in flat_rends
        )
        if replace_packed and other_packed:
            raise RuntimeError("Cannot replace PackedImage when non-AppIcon renditions share it")

        rt = bom.BOMTreeOpenWithName(glass_st, b"RENDITIONS", True)
        if not rt:
            raise RuntimeError("Could not open RENDITIONS tree for writing")

        removed = 0
        for k in list(glass_rends.keys()):
            kd = decode_key(glass_attrs, k)
            is_appicon_flat = kd.get(1) == 85 and kd.get(17) == glass_id and kd.get(2) in (218, 220)
            is_packed = replace_packed and kd.get(1) == 9 and kd.get(2) == 181
            if is_appicon_flat or is_packed:
                if bom.BOMTreeRemoveValue(rt, k, len(k)) != 0:
                    raise RuntimeError("BOMTreeRemoveValue failed")
                removed += 1

        added = 0
        for k, v in flat_rends.items():
            kd = decode_key(flat_attrs, k)
            is_appicon_flat = kd.get(1) == 85 and kd.get(17) == flat_id and kd.get(2) in (218, 220)
            is_packed = replace_packed and kd.get(1) == 9 and kd.get(2) == 181
            if not (is_appicon_flat or is_packed):
                continue
            if is_appicon_flat and allowed_idioms is not None and kd.get(15) not in allowed_idioms:
                continue
            new_kd = dict(kd)
            if is_appicon_flat:
                new_kd[17] = glass_id
            if 7 in new_kd and new_kd[7] in app_id_map:
                new_kd[7] = app_id_map[new_kd[7]]
            new_k = encode_key(glass_attrs, new_kd)
            if bom.BOMTreeSetValue(rt, new_k, len(new_k), v, len(v), 0) != 0:
                raise RuntimeError("BOMTreeSetValue failed")
            added += 1

        if bom.BOMTreeCommit(rt) != 0:
            raise RuntimeError("BOMTreeCommit failed")
        bom.BOMTreeFree(rt)

        # Keep CARHEADER's renditionCount in sync with the updated RENDITIONS tree.
        header_id = bom.BOMStorageGetNamedBlock(glass_st, b"CARHEADER")
        header = bytearray(read_block(bom, glass_st, b"CARHEADER"))
        new_total = len(glass_rends) - removed + added
        struct.pack_into("<I", header, 16, new_total)
        if bom.BOMStorageCopyToBlock(glass_st, header_id, bytes(header), len(header)) != 0:
            raise RuntimeError("BOMStorageCopyToBlock(CARHEADER) failed")

        if bom.BOMStorageCommit(glass_st) != 0:
            raise RuntimeError("BOMStorageCommit failed")
        if bom.BOMStorageCompact(glass_st) != 0:
            raise RuntimeError("BOMStorageCompact failed")
        return removed, added
    finally:
        bom.BOMStorageFree(glass_st)


def main() -> int:
    srcroot = os.environ.get("SRCROOT")
    target_build_dir = os.environ.get("TARGET_BUILD_DIR")
    resources_rel = os.environ.get("UNLOCALIZED_RESOURCES_FOLDER_PATH")
    platform = os.environ.get("PLATFORM_NAME")
    icon_name = os.environ.get("ASSETCATALOG_COMPILER_APPICON_NAME", "AppIcon")

    if not all([srcroot, target_build_dir, resources_rel, platform]):
        print("patch-legacy-app-icon: missing Xcode build environment variables", file=sys.stderr)
        return 1

    resources_dir = os.path.join(target_build_dir, resources_rel)
    assets_car = os.path.join(resources_dir, "Assets.car")
    xcassets = os.path.join(srcroot, "wBlock", "Resources", "Assets.xcassets")

    if not os.path.isfile(assets_car) or not os.path.isdir(xcassets):
        return 0

    bom = load_bom()
    icon_bytes = icon_name.encode("utf-8")
    if not needs_patch(bom, assets_car, icon_bytes):
        return 0

    if platform == "macosx":
        min_target = os.environ.get("MACOSX_DEPLOYMENT_TARGET", "12.3")
        devices = ["--target-device", "mac"]
    elif platform in ("iphoneos", "iphonesimulator"):
        min_target = os.environ.get("IPHONEOS_DEPLOYMENT_TARGET", "15.4")
        devices = ["--target-device", "iphone", "--target-device", "ipad"]
    else:
        return 0

    with tempfile.TemporaryDirectory(prefix="wblock-legacy-icon-") as tmpdir:
        cmd = [
            "xcrun",
            "actool",
            "--output-format",
            "human-readable-text",
            "--notices",
            "--warnings",
            "--platform",
            platform,
            "--minimum-deployment-target",
            min_target,
            *devices,
            "--app-icon",
            icon_name,
            "--output-partial-info-plist",
            os.path.join(tmpdir, "partial.plist"),
            "--compile",
            tmpdir,
        ]
        if os.environ.get("COMPRESS_PNG_FILES", "NO").upper() == "YES" or platform == "iphoneos":
            cmd.append("--compress-pngs")
        cmd.append(xcassets)

        subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)

        flat_car = os.path.join(tmpdir, "Assets.car")
        removed, added = merge_legacy_icon(bom, assets_car, flat_car, icon_bytes)

        copied_files: list[str] = []
        if platform == "macosx":
            icns_src = os.path.join(tmpdir, f"{icon_name}.icns")
            if os.path.isfile(icns_src):
                shutil.copy2(icns_src, os.path.join(resources_dir, f"{icon_name}.icns"))
                copied_files.append(f"{icon_name}.icns")
        else:
            for png_src in sorted(glob.glob(os.path.join(tmpdir, f"{icon_name}*.png"))):
                name = os.path.basename(png_src)
                shutil.copy2(png_src, os.path.join(resources_dir, name))
                copied_files.append(name)

        print(
            f"patch-legacy-app-icon ({platform}): replaced {removed} flattened glass renditions "
            f"with {added} legacy renditions from Assets.xcassets; updated {', '.join(copied_files) or 'none'}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
