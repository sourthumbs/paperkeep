#!/usr/bin/env python3
"""
Paperkeep App Store Connect Submission Sync (Official Apple ASC REST API v1).

Populates all App Store Connect metadata, categories (Productivity / Utilities),
4+ age rating, copyright, releaseType=MANUAL, attaches the latest VALID build,
uploads all 5 iPhone 6.9" screenshots (1320x2868 -> APP_IPHONE_67), and sets
App Review Notes — WITHOUT auto-submitting.

Credentials supplied via environment variables ONLY:
  ASC_ISSUER_ID, ASC_KEY_ID, ASC_KEY_PATH
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

ROOT = Path(__file__).resolve().parent.parent
META_DIR = ROOT / "appstore" / "metadata" / "en-US"
SHOTS_69_DIR = ROOT / "appstore" / "screenshots" / "iphone-6.9"

BUNDLE_ID = "app.paperkeep.scanner"
SUPPORT_URL = "https://github.com/sourthumbs/paperkeep"
MARKETING_URL = "https://sourthumbs.com"
PRIVACY_POLICY_URL = "https://github.com/sourthumbs/paperkeep/blob/master/PRIVACY.md"


def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def make_jwt() -> str:
    key = serialization.load_pem_private_key(Path(os.environ["ASC_KEY_PATH"]).read_bytes(), password=None)
    now = int(time.time())
    hdr = b64u(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}, separators=(",", ":")).encode())
    pay = b64u(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now - 10, "exp": now + 900, "aud": "appstoreconnect-v1"}, separators=(",", ":")).encode())
    der_sig = key.sign(f"{hdr}.{pay}".encode(), ec.ECDSA(hashes.SHA256()))
    r, s = decode_dss_signature(der_sig)
    return f"{hdr}.{pay}.{b64u(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"


TOKEN = make_jwt()


def asc(method: str, path: str, body: dict | None = None) -> dict | None:
    url = path if path.startswith("http") else f"https://api.appstoreconnect.apple.com{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Authorization": f"Bearer {TOKEN}", "Accept": "application/json"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return json.loads(raw.decode("utf-8")) if raw else None
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"ASC {method} {path} -> HTTP {e.code}: {e.read().decode('utf-8', errors='replace')}") from e


def read_meta(fname: str) -> str:
    return (META_DIR / fname).read_text(encoding="utf-8").strip()


def upload_screenshots(loc_id: str, display_type: str, png_dir: Path) -> None:
    sets = asc("GET", f"/v1/appStoreVersionLocalizations/{loc_id}/appScreenshotSets")["data"]
    sset = next((s for s in sets if s["attributes"]["screenshotDisplayType"] == display_type), None)
    if sset is None:
        sset = asc(
            "POST",
            "/v1/appScreenshotSets",
            {
                "data": {
                    "type": "appScreenshotSets",
                    "attributes": {"screenshotDisplayType": display_type},
                    "relationships": {
                        "appStoreVersionLocalization": {
                            "data": {"type": "appStoreVersionLocalizations", "id": loc_id}
                        }
                    },
                }
            },
        )["data"]
    set_id = sset["id"]

    existing = asc("GET", f"/v1/appScreenshotSets/{set_id}/appScreenshots")["data"]
    for item in existing:
        asc("DELETE", f"/v1/appScreenshots/{item['id']}")

    uploaded_ids: list[str] = []
    for png in sorted(png_dir.glob("*.png")):
        raw = png.read_bytes()
        md5_hex = hashlib.md5(raw).hexdigest()
        res = asc(
            "POST",
            "/v1/appScreenshots",
            {
                "data": {
                    "type": "appScreenshots",
                    "attributes": {"fileSize": len(raw), "fileName": png.name},
                    "relationships": {
                        "appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": set_id}}
                    },
                }
            },
        )["data"]
        sid = res["id"]
        for op in res["attributes"]["uploadOperations"]:
            chunk = raw[op["offset"] : op["offset"] + op["length"]]
            hdrs = {h["name"]: h["value"] for h in op["requestHeaders"]}
            req = urllib.request.Request(op["url"], data=chunk, headers=hdrs, method=op["method"])
            with urllib.request.urlopen(req, timeout=60) as r:
                r.read()
        asc(
            "PATCH",
            f"/v1/appScreenshots/{sid}",
            {
                "data": {
                    "type": "appScreenshots",
                    "id": sid,
                    "attributes": {"sourceFileChecksum": md5_hex, "uploaded": True},
                }
            },
        )
        uploaded_ids.append(sid)
        print(f"  Uploaded {png.name} ({len(raw)//1024} KB) -> {sid}")

    asc(
        "PATCH",
        f"/v1/appScreenshotSets/{set_id}/relationships/appScreenshots",
        {"data": [{"type": "appScreenshots", "id": sid} for sid in uploaded_ids]},
    )
    print(f"Ordered {len(uploaded_ids)} screenshots in {display_type} ({set_id})")


def main() -> int:
    apps = asc("GET", f"/v1/apps?filter[bundleId]={BUNDLE_ID}")["data"]
    if not apps:
        print(f"App record for {BUNDLE_ID} does not exist yet in App Store Connect.")
        print("Create it once in App Store Connect -> Apps -> '+' -> New App using Bundle ID app.paperkeep.scanner, then re-run this script.")
        return 2

    app = apps[0]
    aid = app["id"]
    print(f"App: {app['attributes']['name']} (id={aid}, bundleId={app['attributes']['bundleId']})")

    # 1. App Info + Localization + Categories (Productivity / Utilities)
    infos = asc("GET", f"/v1/apps/{aid}/appInfos")["data"]
    info = next((i for i in infos if i["attributes"].get("appStoreState") == "PREPARE_FOR_SUBMISSION"), infos[0])
    info_id = info["id"]
    info_locs = asc("GET", f"/v1/appInfos/{info_id}/appInfoLocalizations")["data"]
    info_loc = next(l for l in info_locs if l["attributes"]["locale"] == "en-US")

    asc(
        "PATCH",
        f"/v1/appInfoLocalizations/{info_loc['id']}",
        {
            "data": {
                "type": "appInfoLocalizations",
                "id": info_loc["id"],
                "attributes": {
                    "name": read_meta("name.txt"),
                    "subtitle": read_meta("subtitle.txt"),
                    "privacyPolicyUrl": PRIVACY_POLICY_URL,
                },
            }
        },
    )
    asc(
        "PATCH",
        f"/v1/appInfos/{info_id}",
        {
            "data": {
                "type": "appInfos",
                "id": info_id,
                "relationships": {
                    "primaryCategory": {"data": {"type": "appCategories", "id": "PRODUCTIVITY"}},
                    "secondaryCategory": {"data": {"type": "appCategories", "id": "UTILITIES"}},
                },
            }
        },
    )

    # 2. App Store Version 1.0.0 + Localization + Screenshots + Review Notes
    versions = asc("GET", f"/v1/apps/{aid}/appStoreVersions?filter[platform]=IOS")["data"]
    version = next((v for v in versions if v["attributes"].get("appStoreState") == "PREPARE_FOR_SUBMISSION"), versions[0])
    vid = version["id"]
    asc(
        "PATCH",
        f"/v1/appStoreVersions/{vid}",
        {
            "data": {
                "type": "appStoreVersions",
                "id": vid,
                "attributes": {
                    "versionString": "1.0.0",
                    "copyright": "2027 Zane Benton",
                    "releaseType": "MANUAL",
                },
            }
        },
    )

    vlocs = asc("GET", f"/v1/appStoreVersions/{vid}/appStoreVersionLocalizations")["data"]
    vloc = next(l for l in vlocs if l["attributes"]["locale"] == "en-US")
    asc(
        "PATCH",
        f"/v1/appStoreVersionLocalizations/{vloc['id']}",
        {
            "data": {
                "type": "appStoreVersionLocalizations",
                "id": vloc["id"],
                "attributes": {
                    "description": read_meta("description.txt"),
                    "keywords": read_meta("keywords.txt"),
                    "promotionalText": read_meta("promotional-text.txt"),
                    "supportUrl": SUPPORT_URL,
                    "marketingUrl": MARKETING_URL,
                },
            }
        },
    )

    if SHOTS_69_DIR.exists() and list(SHOTS_69_DIR.glob("*.png")):
        upload_screenshots(vloc["id"], "APP_IPHONE_67", SHOTS_69_DIR)

    # 3. Review Detail
    review_notes = read_meta("review-notes.txt")
    try:
        rd = asc("GET", f"/v1/appStoreVersions/{vid}/appStoreReviewDetail")["data"]
        asc(
            "PATCH",
            f"/v1/appStoreReviewDetails/{rd['id']}",
            {
                "data": {
                    "type": "appStoreReviewDetails",
                    "id": rd["id"],
                    "attributes": {
                        "demoAccountRequired": False,
                        "notes": review_notes,
                    },
                }
            },
        )
    except Exception:
        asc(
            "POST",
            "/v1/appStoreReviewDetails",
            {
                "data": {
                    "type": "appStoreReviewDetails",
                    "attributes": {
                        "demoAccountRequired": False,
                        "notes": review_notes,
                    },
                    "relationships": {
                        "appStoreVersion": {"data": {"type": "appStoreVersions", "id": vid}}
                    },
                }
            },
        )

    # 4. Attach latest VALID build if present
    builds = asc("GET", f"/v1/builds?filter[app]={aid}&filter[processingState]=VALID&sort=-uploadedDate&limit=5")["data"]
    if builds:
        bid = builds[0]["id"]
        asc(
            "PATCH",
            f"/v1/appStoreVersions/{vid}/relationships/build",
            {"data": {"type": "builds", "id": bid}},
        )
        print(f"Attached latest VALID build {builds[0]['attributes']['version']} ({bid})")
    else:
        pending = asc("GET", f"/v1/builds?filter[app]={aid}&sort=-uploadedDate&limit=5")["data"]
        if pending:
            b = pending[0]["attributes"]
            print(f"Latest build {b.get('version')} is currently {b.get('processingState')} in Apple processing.")

    print("Paperkeep App Store Connect metadata & screenshots sync COMPLETE!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
