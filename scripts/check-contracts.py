#!/usr/bin/env python3
"""Mechanical contract & hygiene checks for Dolly (CI, release, and local pre-tag).

Checks enforced:
  1. build.zig.zon pins Kiln via git URL + hash (never a local `.path` override).
  2. No hardcoded personal home paths (`/home/<user>/`, `/Users/<user>/`) or tracked secrets/DBs.
  3. Required license & third-party notice files exist and match Kiln v1.2.0 packaging.
  4. Single-source version parity across build.zig.zon, Homebrew, AUR, and GitHub Action defaults.
  5. Every dotted set_param name documented in skills/dolly/SKILL.md exists in PARAM_SPECS.
  6. Schema-to-Zig-to-MCP enum parity for EasingKind, HitVoice, and TransitionKind.

Helper modes:
  --verify-test-summary <log>    Fail if any test skipped or fewer than --min-tests passed.
  --check-semver-no-downgrade <formula.rb> <candidate_ver>
      Exit 0 if candidate >= existing (or existing has no version / doesn't exist),
      exit 10 if candidate < existing (historical republish — caller should skip tap update),
      exit 1 on parse/usage error.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

SEMVER_RE = re.compile(
    r"^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$"
)


def parse_semver(raw: str) -> tuple[int, int, int, tuple[tuple[int, int | str], ...]]:
    m = SEMVER_RE.match(raw.strip())
    if not m:
        raise ValueError(f"invalid SemVer: {raw!r}")
    major, minor, patch = int(m.group(1)), int(m.group(2)), int(m.group(3))
    pre_str = m.group(4)
    if pre_str is None:
        return (major, minor, patch, ())
    parts: list[tuple[int, int | str]] = []
    for ident in pre_str.split("."):
        if ident.isdigit():
            parts.append((0, int(ident)))
        else:
            parts.append((1, ident))
    return (major, minor, patch, tuple(parts))


def compare_semver(a: str, b: str) -> int:
    """True SemVer 2.0.0 comparison (prerelease sorts below its release)."""
    ma, mia, pa, prea = parse_semver(a)
    mb, mib, pb, preb = parse_semver(b)
    if (ma, mia, pa) != (mb, mib, pb):
        return -1 if (ma, mia, pa) < (mb, mib, pb) else 1
    if not prea and not preb:
        return 0
    if not prea:
        return 1
    if not preb:
        return -1
    for xa, xb in zip(prea, preb):
        if xa != xb:
            return -1 if xa < xb else 1
    if len(prea) != len(preb):
        return -1 if len(prea) < len(preb) else 1
    return 0


def check_semver_no_downgrade(formula_path: Path, candidate: str) -> int:
    parse_semver(candidate)  # validate candidate strictly
    if not formula_path.exists():
        print(f"No existing formula at {formula_path}; allowing {candidate}.")
        return 0
    text = formula_path.read_text(encoding="utf-8")
    m = re.search(r'^\s*version\s+"([^"]+)"', text, re.MULTILINE)
    if not m:
        print(f"No version line in {formula_path}; allowing {candidate}.")
        return 0
    existing = m.group(1)
    cmp = compare_semver(candidate, existing)
    if cmp < 0:
        print(
            f"SKIP_DOWNGRADE: candidate {candidate} is older than existing formula version {existing}."
        )
        return 10
    print(f"OK: candidate {candidate} >= existing formula version {existing}.")
    return 0


def verify_test_summary(log_path: Path, min_tests: int) -> int:
    text = log_path.read_text(encoding="utf-8", errors="replace")
    m = re.search(r"(\d+)/(\d+)\s+tests\s+passed", text)
    if not m:
        # Also support zig's `run test N pass (N total)` line
        m2 = re.search(r"run test\s+(\d+)\s+pass(?:\s*,\s*(\d+)\s+skip)?\s+\((\d+)\s+total\)", text)
        if not m2:
            print(f"ERROR: could not find Zig test summary in {log_path}", file=sys.stderr)
            return 1
        passed = int(m2.group(1))
        skipped = int(m2.group(2) or 0)
        total = int(m2.group(3))
    else:
        passed = int(m.group(1))
        total = int(m.group(2))
        skip_m = re.search(r"(\d+)\s+skip", text)
        skipped = int(skip_m.group(1)) if skip_m else 0

    if skipped > 0:
        print(f"ERROR: {skipped} test(s) were skipped in strict mode!", file=sys.stderr)
        return 1
    if passed != total:
        print(f"ERROR: only {passed}/{total} tests passed!", file=sys.stderr)
        return 1
    if passed < min_tests:
        print(
            f"ERROR: expected at least {min_tests} executed tests, found {passed}.",
            file=sys.stderr,
        )
        return 1
    print(f"OK: strict test summary verified ({passed}/{total} passed, 0 skipped).")
    return 0


def run_contracts() -> int:
    errors: list[str] = []

    # 1. build.zig.zon: valid version + pinned Kiln URL/hash (never local `.path`)
    zon_path = REPO_ROOT / "build.zig.zon"
    zon_text = zon_path.read_text(encoding="utf-8")
    ver_m = re.search(r'^\s*\.version\s*=\s*"([^"]+)"', zon_text, re.MULTILINE)
    if not ver_m:
        errors.append("build.zig.zon: missing .version")
        version = ""
    else:
        version = ver_m.group(1)
        try:
            parse_semver(version)
        except ValueError as exc:
            errors.append(f"build.zig.zon: {exc}")

    if re.search(r"\.path\s*=", zon_text):
        errors.append("build.zig.zon: local `.path` dependency override is forbidden (Rule 6)")
    if not re.search(r'\.url\s*=\s*"git\+https://github\.com/0xBreadguy/kiln\?ref=v', zon_text):
        errors.append("build.zig.zon: kiln dependency must pin an upstream git tag URL")
    if not re.search(r'\.hash\s*=\s*"kiln-', zon_text):
        errors.append("build.zig.zon: kiln dependency must include a pinned .hash")

    # 2. Version parity across checked-in packaging manifests
    if version:
        tag = f"v{version}"
        for filename, pattern in (
            ("action.yml", r"""^  version:\n(?:    .*\n)*?    default: +['"]?([^'"\s]+)['"]? *$"""),
            ("packaging/scripts/run-action.sh", r'^ *INPUT_VERSION="\$\{INPUT_VERSION:-([^}]+)\}" *$'),
        ):
            match = re.search(pattern, (REPO_ROOT / filename).read_text("utf-8"), re.MULTILINE)
            if not match or match.group(1) != tag:
                actual = match.group(1) if match else "missing"
                errors.append(f"{filename} version default ({actual}) != build.zig.zon tag ({tag})")
        formula_path = REPO_ROOT / "packaging/homebrew/dolly.rb"
        if formula_path.exists():
            fm = re.search(r'^\s*version\s+"([^"]+)"', formula_path.read_text("utf-8"), re.MULTILINE)
            if not fm or fm.group(1) != version:
                errors.append(
                    f"packaging/homebrew/dolly.rb version ({fm.group(1) if fm else 'missing'}) "
                    f"!= build.zig.zon ({version})"
                )
        pkgbuild_path = REPO_ROOT / "packaging/aur/dolly-bin/PKGBUILD"
        if pkgbuild_path.exists():
            pm = re.search(r"^pkgver=(.+)$", pkgbuild_path.read_text("utf-8"), re.MULTILINE)
            if not pm or pm.group(1).strip() != version:
                errors.append(
                    f"packaging/aur/dolly-bin/PKGBUILD pkgver ({pm.group(1).strip() if pm else 'missing'}) "
                    f"!= build.zig.zon ({version})"
                )
        srcinfo_path = REPO_ROOT / "packaging/aur/dolly-bin/.SRCINFO"
        if srcinfo_path.exists():
            sm = re.search(r"^\s*pkgver\s*=\s*(.+)$", srcinfo_path.read_text("utf-8"), re.MULTILINE)
            if not sm or sm.group(1).strip() != version:
                errors.append(
                    f"packaging/aur/dolly-bin/.SRCINFO pkgver ({sm.group(1).strip() if sm else 'missing'}) "
                    f"!= build.zig.zon ({version})"
                )

    # 3. License & THIRD_PARTY_NOTICES.md parity
    for rel in (
        "LICENSE",
        "THIRD_PARTY_NOTICES.md",
        "licenses/OFL-PlusJakartaSans.txt",
        "licenses/OFL-JetBrainsMono.txt",
    ):
        p = REPO_ROOT / rel
        if not p.is_file() or p.stat().st_size == 0:
            errors.append(f"Missing or empty required license/notice file: {rel}")

    notices = (REPO_ROOT / "THIRD_PARTY_NOTICES.md").read_text("utf-8")
    if "stb_image_write" in notices:
        errors.append("THIRD_PARTY_NOTICES.md still references removed stb_image_write")
    if "altered" not in notices.lower() and "modified" not in notices.lower():
        errors.append("THIRD_PARTY_NOTICES.md must note that Clay is a modified/altered source version")
    if "kiln-bake-atlas" not in notices:
        errors.append("THIRD_PARTY_NOTICES.md must clarify stb_truetype is host build tool only (kiln-bake-atlas)")

    # 4. SKILL.md set_param parameter names match PARAM_SPECS in src/agent/domain.zig
    domain_text = (REPO_ROOT / "src/agent/domain.zig").read_text("utf-8")
    specs_block = re.search(r"pub const PARAM_SPECS\s*=\s*\[_\]ParamSpec\{(.*?)\};", domain_text, re.DOTALL)
    if not specs_block:
        errors.append("src/agent/domain.zig: could not locate PARAM_SPECS")
    else:
        valid_params = set(re.findall(r'\.name\s*=\s*"([^"]+)"', specs_block.group(1)))
        skill_text = (REPO_ROOT / "skills/dolly/SKILL.md").read_text("utf-8")
        for line_no, line in enumerate(skill_text.splitlines(), 1):
            if "set_param" in line:
                for token in re.findall(r"`([a-z]+\.[a-z0-9_]+)`", line):
                    if token not in valid_params:
                        errors.append(
                            f"skills/dolly/SKILL.md:{line_no}: unknown set_param name `{token}` (not in PARAM_SPECS)"
                        )
            if "screen.subpixel_pitch" in line:
                errors.append(f"skills/dolly/SKILL.md:{line_no}: stale non-existent param `screen.subpixel_pitch`")

    # 5. Tracked-file hygiene: no hardcoded personal home paths, no tracked secret/DB extensions
    tracked = subprocess.check_output(
        ["git", "-C", str(REPO_ROOT), "ls-files", "-z"], text=False
    ).split(b"\0")
    banned_exts = {".p12", ".jks", ".pk8", ".pem", ".key", ".sqlite", ".db"}
    home_pat = re.compile(rb"/(?:home|Users)/(?!linuxbrew/)[A-Za-z0-9._-]+/")
    for raw_rel in tracked:
        if not raw_rel:
            continue
        rel = raw_rel.decode("utf-8", errors="replace")
        p = REPO_ROOT / rel
        if p.suffix.lower() in banned_exts or p.name == ".env":
            errors.append(f"Forbidden secret/database artifact tracked in git: {rel}")
        if rel == "scripts/check-contracts.py":
            continue
        if p.is_file():
            data = p.read_bytes()
            if home_pat.search(data):
                errors.append(f"Hardcoded personal home path found in tracked file: {rel}")

    # 6. Schema-to-Zig-to-MCP enum parity (EasingKind, HitVoice, TransitionKind)
    stage_zig = (REPO_ROOT / "src/project/stage.zig").read_text("utf-8")
    schema_v2 = json.loads((REPO_ROOT / "schemas/stage.v0.2.schema.json").read_text("utf-8"))

    def zig_enum_strings(enum_name: str) -> set[str]:
        m = re.search(
            rf"pub const {enum_name} = enum\b.*?pub fn fromString\(.*?\).*?\{{(.*?)\n    \}}",
            stage_zig,
            re.DOTALL,
        )
        if not m:
            errors.append(f"src/project/stage.zig: could not locate {enum_name}.fromString")
            return set()
        return set(re.findall(r'std\.mem\.eql\(u8,\s*s,\s*"([^"]+)"\)', m.group(1)))

    schema_easings = set(schema_v2["properties"]["keyframes"]["items"]["properties"]["easing"]["enum"])
    zig_easings = zig_enum_strings("EasingKind")
    if schema_easings != zig_easings:
        errors.append(f"EasingKind mismatch: schema v0.2 {sorted(schema_easings)} != stage.zig {sorted(zig_easings)}")

    mcp_easing_m = re.search(r'\\"easing\\":\{\\"type\\":\\"string\\",\\"enum\\":\[([^\]]+)\]', domain_text)
    if not mcp_easing_m:
        errors.append("src/agent/domain.zig: could not locate SCHEMA_ACT easing enum")
    else:
        mcp_easings = set(re.findall(r'\\"([^\\"]+)\\"', mcp_easing_m.group(1)))
        if mcp_easings != zig_easings:
            errors.append(f"MCP easing enum mismatch: domain.zig {sorted(mcp_easings)} != stage.zig {sorted(zig_easings)}")

    hit_oneof = schema_v2["properties"]["audio"]["properties"]["stems"]["items"]["properties"]["source"]["oneOf"]
    hit_schema = next((x["properties"]["hit"]["properties"] for x in hit_oneof if "hit" in x.get("required", [])), {})
    schema_voices = set(hit_schema.get("voice", {}).get("enum", []))
    zig_voices = zig_enum_strings("HitVoice")
    if schema_voices != zig_voices:
        errors.append(f"HitVoice mismatch: schema v0.2 {sorted(schema_voices)} != stage.zig {sorted(zig_voices)}")

    schema_transitions = set(
        schema_v2["properties"]["states"]["items"]["properties"]["transition"]["properties"]["type"]["enum"]
    )
    zig_transitions = zig_enum_strings("TransitionKind")
    if schema_transitions != zig_transitions:
        errors.append(
            f"TransitionKind mismatch: schema v0.2 {sorted(schema_transitions)} != stage.zig {sorted(zig_transitions)}"
        )

    if errors:
        for e in errors:
            print(f"CONTRACT ERROR: {e}", file=sys.stderr)
        return 1

    print(f"OK: all Dolly contract & hygiene checks passed (version={version}).")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Dolly mechanical contract checks")
    parser.add_argument("--verify-test-summary", type=Path, help="Verify Zig test summary log has 0 skips")
    parser.add_argument("--min-tests", type=int, default=120, help="Minimum executed tests for --verify-test-summary")
    parser.add_argument(
        "--check-semver-no-downgrade",
        nargs=2,
        metavar=("FORMULA_RB", "CANDIDATE_VERSION"),
        help="Verify candidate SemVer does not downgrade existing Homebrew formula",
    )
    args = parser.parse_args()

    if args.verify_test_summary:
        return verify_test_summary(args.verify_test_summary, args.min_tests)
    if args.check_semver_no_downgrade:
        return check_semver_no_downgrade(
            Path(args.check_semver_no_downgrade[0]),
            args.check_semver_no_downgrade[1],
        )
    return run_contracts()


if __name__ == "__main__":
    raise SystemExit(main())
