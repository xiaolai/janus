#!/usr/bin/env python3
"""Package, EdDSA-sign, and verify a Sparkle 2.11.0 release archive and appcast.xml."""

from __future__ import annotations

import argparse
import base64
import binascii
from datetime import datetime, timezone
from email.utils import format_datetime
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from xml.sax.saxutils import escape, quoteattr


ACCOUNT = "janus-updates"
RELEASES = "https://github.com/xiaolai/janus/releases"
EXPECTED_BUNDLE_ID = "com.lixiaolai.janus.host"
EXPECTED_FEED_URL = f"{RELEASES}/latest/download/appcast.xml"
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")
POS_INT_RE = re.compile(r"^[1-9]\d*$")


def fail(message: str) -> None:
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


def run_cmd(cmd: list[str], *, capture: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        cmd,
        check=False,
        text=True,
        capture_output=capture,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        fail(f"command failed ({result.returncode}): {' '.join(cmd)}" + (f": {detail}" if detail else ""))
    return result


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def resolve_sparkle_dir(explicit: str | None) -> Path:
    if explicit:
        sparkle_dir = Path(explicit).expanduser().resolve()
    else:
        helper = Path(__file__).resolve().parent / "sparkle-tools.sh"
        if not helper.is_file():
            fail(f"missing sparkle helper script: {helper}")
        out = run_cmd([str(helper)]).stdout.strip()
        if not out:
            fail("sparkle-tools.sh returned empty distribution path")
        sparkle_dir = Path(out).expanduser().resolve()

    for rel in ("bin/sign_update", "bin/generate_keys"):
        tool = sparkle_dir / rel
        if not tool.is_file():
            fail(f"missing Sparkle tool: {tool}")
    return sparkle_dir


def validate_public_ed_key(value: object, generate_keys: Path, account: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail("Info.plist SUPublicEDKey must be a non-empty string")
    plist_key = value.strip()
    try:
        raw = base64.b64decode(plist_key, validate=True)
    except (binascii.Error, ValueError):
        fail("Info.plist SUPublicEDKey is not valid base64")
    if len(raw) != 32:
        fail(f"Info.plist SUPublicEDKey must decode to 32 bytes (got {len(raw)})")

    keychain_key = run_cmd([str(generate_keys), "-p", "--account", account]).stdout.strip()
    if keychain_key != plist_key:
        fail(
            f"SUPublicEDKey mismatch between Info.plist and Keychain account {account!r}"
        )
    return plist_key


def validate_app(app_path: Path, generate_keys: Path, account: str) -> dict[str, str]:
    if not app_path.is_dir():
        fail(f"app bundle does not exist: {app_path}")
    if app_path.name != "JanusHost.app":
        fail(f"expected JanusHost.app bundle, got {app_path.name!r}")

    run_cmd(["codesign", "--verify", "--deep", "--strict", str(app_path)])
    run_cmd(["xcrun", "stapler", "validate", str(app_path)])

    info_path = app_path / "Contents" / "Info.plist"
    if not info_path.is_file():
        fail(f"missing Info.plist: {info_path}")
    with info_path.open("rb") as fh:
        plist = plistlib.load(fh)

    bundle_id = plist.get("CFBundleIdentifier")
    if bundle_id != EXPECTED_BUNDLE_ID:
        fail(f"CFBundleIdentifier must be {EXPECTED_BUNDLE_ID!r}, got {bundle_id!r}")

    feed_url = plist.get("SUFeedURL")
    if feed_url != EXPECTED_FEED_URL:
        fail(f"SUFeedURL must be {EXPECTED_FEED_URL!r}, got {feed_url!r}")

    public_key = validate_public_ed_key(plist.get("SUPublicEDKey"), generate_keys, account)

    for key, expected in (
        ("SURequireSignedFeed", True),
        ("SUVerifyUpdateBeforeExtraction", True),
        ("SUAllowsPackageUpdates", False),
        ("SUEnableSystemProfiling", False),
    ):
        actual = plist.get(key)
        if type(actual) is not bool or actual is not expected:
            fail(f"Info.plist {key} must be boolean {expected!r}, got {actual!r}")

    short_version = plist.get("CFBundleShortVersionString")
    if not isinstance(short_version, str) or not SEMVER_RE.fullmatch(short_version):
        fail(f"CFBundleShortVersionString must be valid semver, got {short_version!r}")

    bundle_version_raw = plist.get("CFBundleVersion")
    if isinstance(bundle_version_raw, bool) or bundle_version_raw is None:
        fail(f"CFBundleVersion must be a positive integer string, got {bundle_version_raw!r}")
    bundle_version = str(bundle_version_raw)
    if not POS_INT_RE.fullmatch(bundle_version):
        fail(f"CFBundleVersion must be a positive integer, got {bundle_version_raw!r}")

    min_system = str(plist.get("LSMinimumSystemVersion", "26.0")).strip() or "26.0"
    return {
        "bundleIdentifier": bundle_id,
        "feedUrl": feed_url,
        "publicEdKey": public_key,
        "shortVersion": short_version,
        "bundleVersion": bundle_version,
        "minimumSystemVersion": min_system,
    }


def render_appcast_xml(
    *,
    meta: dict[str, str],
    enclosure_url: str,
    length: int,
    ed_signature: str,
    archive_sha256: str,
    pub_date: str,
) -> str:
    short_version = escape(meta["shortVersion"])
    bundle_version = escape(meta["bundleVersion"])
    bundle_id = escape(meta["bundleIdentifier"])
    min_sys = escape(meta["minimumSystemVersion"])
    pub_date_esc = escape(pub_date)
    enclosure_attrs = " ".join([
        f"url={quoteattr(enclosure_url)}",
        f'length="{length}"',
        'type="application/octet-stream"',
        f"sparkle:edSignature={quoteattr(ed_signature)}",
        f"sha256={quoteattr(archive_sha256)}",
    ])
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<rss version="2.0" '
        'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        "  <channel>\n"
        "    <title>JanusHost Updates</title>\n"
        f"    <link>{escape(RELEASES)}</link>\n"
        "    <description>Signed Sparkle update feed for JanusHost.</description>\n"
        "    <language>en</language>\n"
        "    <item>\n"
        f"      <title>JanusHost {short_version}</title>\n"
        f"      <pubDate>{pub_date_esc}</pubDate>\n"
        f"      <sparkle:bundleIdentifier>{bundle_id}</sparkle:bundleIdentifier>\n"
        f"      <sparkle:version>{bundle_version}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{short_version}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>{min_sys}</sparkle:minimumSystemVersion>\n"
        f"      <enclosure {enclosure_attrs} />\n"
        "    </item>\n"
        "  </channel>\n"
        "</rss>\n"
    )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Package, sign, and verify JanusHost Sparkle release archive and appcast.xml."
    )
    parser.add_argument("--app", required=True, help="Path to signed and notarized JanusHost.app")
    parser.add_argument("--out-dir", required=True, help="Output directory for zip archive and appcast.xml")
    parser.add_argument("--sparkle-dir", default=None, help="Optional cached Sparkle 2.11.0 distribution root")
    parser.add_argument("--account", default=ACCOUNT, help=f"Keychain account name (default: {ACCOUNT})")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    app_path = Path(args.app).expanduser().resolve()
    out_dir = Path(args.out_dir).expanduser().resolve()
    sparkle_dir = resolve_sparkle_dir(args.sparkle_dir)
    sign_update = sparkle_dir / "bin" / "sign_update"
    generate_keys = sparkle_dir / "bin" / "generate_keys"

    meta = validate_app(app_path, generate_keys, args.account)
    out_dir.mkdir(parents=True, exist_ok=True)

    archive_name = f"JanusHost-{meta['shortVersion']}-macos-arm64.zip"
    archive_path = out_dir / archive_name
    if archive_path.exists():
        archive_path.unlink()

    run_cmd(["ditto", "-c", "-k", "--keepParent", str(app_path), str(archive_path)])
    archive_size = archive_path.stat().st_size
    archive_sha256 = sha256_file(archive_path)

    ed_signature = run_cmd([
        str(sign_update),
        "--account",
        args.account,
        "-p",
        str(archive_path),
    ]).stdout.strip()
    if not ed_signature:
        fail("sign_update produced an empty signature")
    try:
        base64.b64decode(ed_signature, validate=True)
    except (binascii.Error, ValueError):
        fail("sign_update produced invalid base64 signature")

    run_cmd([
        str(sign_update),
        "--account",
        args.account,
        "--verify",
        str(archive_path),
        ed_signature,
    ])

    enclosure_url = f"{RELEASES}/download/v{meta['shortVersion']}/{archive_name}"
    pub_date = format_datetime(datetime.now(timezone.utc), usegmt=True)
    appcast_path = out_dir / "appcast.xml"
    appcast_xml = render_appcast_xml(
        meta=meta,
        enclosure_url=enclosure_url,
        length=archive_size,
        ed_signature=ed_signature,
        archive_sha256=archive_sha256,
        pub_date=pub_date,
    )
    appcast_path.write_text(appcast_xml, encoding="utf-8")

    run_cmd([str(sign_update), "--account", args.account, str(appcast_path)])
    run_cmd([str(sign_update), "--account", args.account, "--verify", str(appcast_path)])
    appcast_sha256 = sha256_file(appcast_path)

    receipt = {
        "account": args.account,
        "appcastPath": str(appcast_path),
        "appcastSha256": appcast_sha256,
        "archiveName": archive_name,
        "archivePath": str(archive_path),
        "archiveSha256": archive_sha256,
        "archiveSize": archive_size,
        "bundleIdentifier": meta["bundleIdentifier"],
        "bundleVersion": meta["bundleVersion"],
        "edSignature": ed_signature,
        "feedUrl": meta["feedUrl"],
        "minimumSystemVersion": meta["minimumSystemVersion"],
        "publicEdKey": meta["publicEdKey"],
        "shortVersion": meta["shortVersion"],
        "url": enclosure_url,
    }
    print(json.dumps(receipt, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
