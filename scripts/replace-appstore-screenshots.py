#!/usr/bin/env python3
"""Replace the screenshots of one display type, per locale, on the editable App Store version.

    python3 scripts/replace-appstore-screenshots.py --display-type APP_IPHONE_65 --prefix iphone --dry-run
    python3 scripts/replace-appstore-screenshots.py --display-type APP_IPHONE_65 --prefix iphone --locale ko

Reads design/appstore/bokki/out2/<locale>/<prefix>-NN.png, uploads each new image to the locale's set
first, and deletes the old screenshots only after every new one finished processing, so a failed run
never leaves a locale empty. The previous set is backed up separately (see docs/release/README.md).

Needs ASC_API_KEY and ASC_API_ISSUER in the environment and the matching .p8 in
~/.appstoreconnect/private_keys/. It reuses the helpers of upload-appstore-screenshots.py.
"""

from __future__ import annotations

import argparse
import importlib.util
from pathlib import Path

HERE = Path(__file__).resolve().parent
OUT = HERE.parent / "design" / "appstore" / "bokki" / "out2"

spec = importlib.util.spec_from_file_location("asc", HERE / "upload-appstore-screenshots.py")
asc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(asc)


def localizations(version_id: str) -> dict[str, str]:
    status, payload = asc.call(
        f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations"
        "?fields%5BappStoreVersionLocalizations%5D=locale&limit=50")
    if status != 200:
        asc.fail("could not list localizations", payload)
    return {item["attributes"]["locale"]: item["id"] for item in payload["data"]}


def find_set(localization_id: str, display_type: str, create: bool) -> str | None:
    status, payload = asc.call(
        f"/v1/appStoreVersionLocalizations/{localization_id}/appScreenshotSets"
        "?fields%5BappScreenshotSets%5D=screenshotDisplayType&limit=50")
    if status != 200:
        asc.fail("could not list screenshot sets", payload)
    for item in payload["data"]:
        if item["attributes"]["screenshotDisplayType"] == display_type:
            return item["id"]
    if not create:
        return None
    status, payload = asc.call("/v1/appScreenshotSets", "POST", {"data": {
        "type": "appScreenshotSets",
        "attributes": {"screenshotDisplayType": display_type},
        "relationships": {"appStoreVersionLocalization": {
            "data": {"type": "appStoreVersionLocalizations", "id": localization_id}}},
    }})
    if status not in (200, 201):
        asc.fail("could not create the screenshot set", payload)
    return payload["data"]["id"]


def existing(set_id: str) -> list[str]:
    status, payload = asc.call(f"/v1/appScreenshotSets/{set_id}/appScreenshots?limit=50")
    if status != 200:
        asc.fail("could not list screenshots", payload)
    return [item["id"] for item in payload["data"]]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--display-type", required=True, help="e.g. APP_IPHONE_65, APP_IPAD_PRO_3GEN_129")
    parser.add_argument("--prefix", default="", help="file prefix in out2/<locale>/, e.g. iphone")
    parser.add_argument("--locale", nargs="*")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--remove-only", action="store_true",
                        help="delete the screenshots of this display type instead of replacing them "
                             "(use it when a larger set already covers the devices)")
    args = parser.parse_args()

    if args.remove_only:
        app_id = asc.find_app()
        version_id = asc.editable_version(app_id, "", create=False)
        by_locale = localizations(version_id)
        for locale in args.locale or sorted(by_locale):
            set_id = find_set(by_locale[locale], args.display_type, create=False)
            old = existing(set_id) if set_id else []
            print(f"== {locale}: {len(old)} screenshots in {args.display_type}")
            if args.dry_run:
                continue
            for screenshot_id in old:
                status, payload = asc.call(f"/v1/appScreenshots/{screenshot_id}", "DELETE")
                if status not in (200, 204):
                    asc.fail(f"could not delete {screenshot_id}", payload)
            if set_id and old:
                asc.call(f"/v1/appScreenshotSets/{set_id}", "DELETE")
        return

    locales = args.locale or sorted(p.name for p in OUT.iterdir() if p.is_dir())
    for locale in locales:
        files = sorted((OUT / locale).glob(f"{args.prefix}-*.png"))
        if not files:
            asc.fail(f"no {args.prefix}-*.png for {locale}")
        asc.validate(files) if args.display_type == "APP_IPHONE_DUO" else None
    print(f"{len(locales)} locales, {len(files)} images each, display type {args.display_type}")
    if args.dry_run:
        return

    app_id = asc.find_app()
    version_id = asc.editable_version(app_id, "", create=False)
    by_locale = localizations(version_id)
    for locale in locales:
        if locale not in by_locale:
            print(f"== {locale}: no localization on this version, skipped")
            continue
        print(f"== {locale}")
        set_id = find_set(by_locale[locale], args.display_type, create=True)
        old = existing(set_id)
        new_files = sorted((OUT / locale).glob(f"{args.prefix}-*.png"))

        def delete_old() -> None:
            for screenshot_id in old:
                status, payload = asc.call(f"/v1/appScreenshots/{screenshot_id}", "DELETE")
                if status not in (200, 204):
                    asc.fail(f"could not delete the old screenshot {screenshot_id}", payload)

        # A set holds at most 10. When old and new cannot coexist, the old ones go first.
        if len(old) + len(new_files) > 10:
            delete_old()
            old = []
        for path in new_files:
            asc.upload(set_id, path)
        delete_old()
        print(f"   replaced {len(old)} old with {len(sorted((OUT / locale).glob(f'{args.prefix}-*.png')))} new")


if __name__ == "__main__":
    main()
