#!/usr/bin/env python3
"""Static & release-archive verifier for Ashen Blade (Soulstice RE-UE4SS modpack)."""

import argparse
import hashlib
import re
import sys
import zipfile
from pathlib import Path

MODS = [
    ("AutoDash", "Soulstice_AutoDash_Mod.zip"),
    ("AutoWeaponSwitch", "Soulstice_AutoWeaponSwitch_Mod.zip"),
    ("AutoPerfectCounter", "Soulstice_AutoPerfectCounter_Mod.zip"),
    ("NoAssistScorePenalty", "Soulstice_NoAssistScorePenalty_Mod.zip"),
]

FORBIDDEN_PATTERNS = [
    (r"GetAllActorsOfClass", "UE4SS v3.0.1 crash risk (UGameplayStatics:GetAllActorsOfClass)"),
    (r"RegisterLoadMapPreHook", "UE4SS v3.0.1 uncaught C++ exception (0xe06d7363)"),
    (r"PlayLevelSequence\b", "UE4SS DelegateProperty hook error"),
    (r"if\s+not\s+cls\s+then\s+return\s+true\b", "IsObjectA must fail closed when cls is nil"),
    (r"(?<!pcall\()(?<!\w)StaticFindObject\s*\(", "Unprotected StaticFindObject call (must wrap in pcall)"),
]


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def strip_lua_comments_and_strings(src: str) -> str:
    src = re.sub(r"--\[\[.*?\]\]", " ", src, flags=re.S)
    src = re.sub(r"--[^\n]*", "", src)
    src = re.sub(r'"(?:\\.|[^"\\])*"', '""', src)
    src = re.sub(r"'(?:\\.|[^'\\])*'", "''", src)
    return src


def check_lua_syntax_and_safety(mod_name: str, lua_path: Path) -> list[str]:
    errs = []
    raw = lua_path.read_text(encoding="utf-8")
    cleaned = strip_lua_comments_and_strings(raw)

    # Every `for` and `while` pairs with a `do`, so counting `function|if|do` matches `end` 1:1.
    openers = len(re.findall(r"(?<![.:])\b(?:function|if|do)\b", cleaned))
    ends = len(re.findall(r"(?<![.:])\bend\b", cleaned))
    repeats = len(re.findall(r"(?<![.:])\brepeat\b", cleaned))
    untils = len(re.findall(r"(?<![.:])\buntil\b", cleaned))
    if openers != ends:
        errs.append(f"{mod_name}: unbalanced blocks (openers={openers}, ends={ends})")
    if repeats != untils:
        errs.append(f"{mod_name}: unbalanced repeat/until ({repeats} vs {untils})")

    # Top-level / duplicate local function check
    seen_funcs = set()
    for m in re.finditer(r"(?m)^local\s+function\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", raw):
        fn = m.group(1)
        if fn in seen_funcs:
            errs.append(f"{mod_name}: duplicate top-level local function '{fn}'")
        seen_funcs.add(fn)

    for pattern, msg in FORBIDDEN_PATTERNS:
        if re.search(pattern, cleaned):
            errs.append(f"{mod_name}: forbidden pattern matched -> {msg}")

    if mod_name == "AutoDash" and re.search(r"\bFindAllOf\b", cleaned):
        errs.append("AutoDash: must not call FindAllOf (use event tracking)")

    return errs


def check_mods_txt(mods_txt_path: Path) -> list[str]:
    errs = []
    lines = [l.strip() for l in mods_txt_path.read_text(encoding="utf-8").splitlines() if l.strip()]
    positions = {}
    for idx, line in enumerate(lines):
        if line.startswith(";"):
            continue
        m = re.match(r"^([A-Za-z0-9_]+)\s*:\s*([01])$", line)
        if m:
            positions[m.group(1)] = (idx, int(m.group(2)))

    if "Keybinds" not in positions or positions["Keybinds"][1] != 1:
        errs.append("mods.txt: Keybinds : 1 missing")
        return errs

    kb_idx = positions["Keybinds"][0]
    for mod_name, _ in MODS:
        if mod_name not in positions:
            errs.append(f"mods.txt: missing entry for {mod_name}")
        elif positions[mod_name][1] != 1:
            errs.append(f"mods.txt: {mod_name} is not enabled (: 1)")
        elif positions[mod_name][0] > kb_idx:
            errs.append(f"mods.txt: {mod_name} appears after Keybinds : 1")
    return errs


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    ap.add_argument("--zips", type=Path, default=None, help="Directory containing standalone & modpack zips")
    ap.add_argument("--live", type=Path, default=None, help="Live Soulstice Mods directory to compare SHA-256")
    args = ap.parse_args()

    errors = []
    repo_hashes = {}

    mods_txt = args.repo / "Mods" / "mods.txt"
    if not mods_txt.is_file():
        errors.append(f"Missing {mods_txt}")
    else:
        errors.extend(check_mods_txt(mods_txt))

    for mod_name, _ in MODS:
        mod_dir = args.repo / "Mods" / mod_name
        lua_path = mod_dir / "Scripts" / "main.lua"
        enabled_path = mod_dir / "enabled.txt"
        if not enabled_path.is_file():
            errors.append(f"Missing {enabled_path}")
        if not lua_path.is_file():
            errors.append(f"Missing {lua_path}")
            continue
        repo_hashes[mod_name] = sha256_bytes(lua_path.read_bytes())
        errors.extend(check_lua_syntax_and_safety(mod_name, lua_path))

    if args.live:
        for mod_name, _ in MODS:
            live_lua = args.live / mod_name / "Scripts" / "main.lua"
            if not live_lua.is_file():
                errors.append(f"Live script missing: {live_lua}")
            else:
                live_hash = sha256_bytes(live_lua.read_bytes())
                if live_hash != repo_hashes.get(mod_name):
                    errors.append(f"{mod_name}: live SHA-256 != repo SHA-256")

    if args.zips:
        for mod_name, zip_name in MODS:
            zp = args.zips / zip_name
            if not zp.is_file():
                errors.append(f"Missing standalone zip: {zp}")
                continue
            with zipfile.ZipFile(zp) as zf:
                names = zf.namelist()
                if len(names) != 10:
                    errors.append(f"{zip_name}: expected 10 entries, found {len(names)}")
                target_entry = f"Mods/{mod_name}/Scripts/main.lua"
                if target_entry not in names:
                    errors.append(f"{zip_name}: missing {target_entry}")
                else:
                    zh = sha256_bytes(zf.read(target_entry))
                    if zh != repo_hashes.get(mod_name):
                        errors.append(f"{zip_name}: {target_entry} SHA-256 mismatch")

        pack_zip = args.zips / "Soulstice_Modpack_v1.0.0.zip"
        if not pack_zip.is_file():
            errors.append(f"Missing modpack zip: {pack_zip}")
        else:
            with zipfile.ZipFile(pack_zip) as zf:
                names = set(zf.namelist())
                for req in ["README.md", "UE4SS-settings.ini", "UE4SS.dll", "dwmapi.dll", "Mods/mods.txt"]:
                    if req not in names:
                        errors.append(f"{pack_zip.name}: missing {req}")
                for mod_name, _ in MODS:
                    target_entry = f"Mods/{mod_name}/Scripts/main.lua"
                    if target_entry not in names:
                        errors.append(f"{pack_zip.name}: missing {target_entry}")
                    elif sha256_bytes(zf.read(target_entry)) != repo_hashes.get(mod_name):
                        errors.append(f"{pack_zip.name}: {target_entry} SHA-256 mismatch")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print("OK: All Lua checks, mods.txt ordering, and SHA-256 parity checks passed.")
    for mod_name, h in repo_hashes.items():
        print(f"  {mod_name:<22} {h}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
