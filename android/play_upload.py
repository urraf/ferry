#!/usr/bin/env python3
"""
Upload Ferry's Play bundle and store listing with the Google Play Developer API (Android Publisher v3,
"edits" workflow). Optional automation: everything here can also be done by hand in Play Console.

Needs only the Python standard library plus ONE of:
  - google-auth   (pip install google-auth)    -> used to sign the service-account JWT
  - cryptography  (pip install cryptography)   -> fallback JWT signer
No `requests`, no google-api-python-client.

Credentials: a service-account JSON key, path in the env var FERRY_PLAY_SERVICE_ACCOUNT. The service
account must be invited in Play Console -> Users and permissions with access to Ferry
(see play-publishing-steps.md). Never commit the key.

Metadata layout (fastlane-style; play-publishing-steps.md explains how it is produced):
  <metadata>/title.txt  short_description.txt  full_description.txt
  <metadata>/changelogs/<versionCode>.txt                (release notes, max 500 chars)
  <metadata>/images/icon.png  featureGraphic.png  phoneScreenshots/*.png

Examples:
  python3 android/play_upload.py --dry-run
  python3 android/play_upload.py --track internal                       # bundle + listing + images, draft release
  python3 android/play_upload.py --track internal --status completed    # roll out to internal testers
  python3 android/play_upload.py --skip-bundle --skip-images            # update listing text only
  python3 android/play_upload.py --track internal --validate-only       # do everything, then validate and discard

Notes:
  - The app must already exist in Play Console, and Google requires the very first bundle of a new app
    to be uploaded in the Console by hand. Use this script for later releases / listing updates.
  - While the app is still a draft (never published), releases can only be created with --status draft.
"""
import argparse
import base64
import glob
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PACKAGE = "app.ferry.android"
SCOPE = "https://www.googleapis.com/auth/androidpublisher"
API = "https://androidpublisher.googleapis.com/androidpublisher/v3/applications"
UPLOAD_API = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications"
ENV_KEY = "FERRY_PLAY_SERVICE_ACCOUNT"

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_AAB = os.path.expanduser("~/Desktop/Ferry-share/play/Ferry-1.1-play.aab")
DEFAULT_METADATA = os.path.expanduser("~/Desktop/Ferry-share/play/listing/en-US")
LIMITS = {"title": 30, "short_description": 80, "full_description": 4000, "release_notes": 500}
IMAGE_TYPES = [("icon", "icon.png"), ("featureGraphic", "featureGraphic.png"), ("phoneScreenshots", "phoneScreenshots/*.png")]


# ----------------------------------------------------------------------------------------------- auth
def _b64(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def _sign_rs256(private_key_pem: str, data: bytes) -> bytes:
    try:
        from google.auth import crypt  # google-auth
        return crypt.RSASigner.from_string(private_key_pem).sign(data)
    except ImportError:
        pass
    try:
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding
    except ImportError:
        sys.exit("error: install google-auth or cryptography (pip install google-auth)")
    key = serialization.load_pem_private_key(private_key_pem.encode(), password=None)
    return key.sign(data, padding.PKCS1v15(), hashes.SHA256())


def signer_backend() -> str:
    try:
        from google.auth import crypt  # noqa: F401
        return "google-auth"
    except ImportError:
        pass
    try:
        import cryptography  # noqa: F401
        return "cryptography"
    except ImportError:
        return "none"


def access_token(key_path: str) -> str:
    """OAuth2 JWT-bearer flow for a service account (RFC 7523), stdlib HTTP."""
    with open(key_path, encoding="utf-8") as f:
        info = json.load(f)
    if info.get("type") != "service_account":
        sys.exit(f"error: {key_path} is not a service-account key")
    token_uri = info.get("token_uri", "https://oauth2.googleapis.com/token")
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT", "kid": info.get("private_key_id", "")}
    claims = {"iss": info["client_email"], "scope": SCOPE, "aud": token_uri, "iat": now, "exp": now + 3600}
    signing_input = f"{_b64(json.dumps(header).encode())}.{_b64(json.dumps(claims).encode())}".encode()
    assertion = signing_input.decode() + "." + _b64(_sign_rs256(info["private_key"], signing_input))
    body = urllib.parse.urlencode({"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
                                   "assertion": assertion}).encode()
    req = urllib.request.Request(token_uri, data=body, headers={"Content-Type": "application/x-www-form-urlencoded"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)["access_token"]


# ----------------------------------------------------------------------------------------------- http
class Client:
    def __init__(self, token: str, package: str):
        self.token, self.package = token, package

    def call(self, method, url, body=None, data=None, content_type=None, timeout=120):
        headers = {"Authorization": f"Bearer {self.token}"}
        if body is not None:
            data = json.dumps(body).encode()
            content_type = "application/json"
        if content_type:
            headers["Content-Type"] = content_type
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            detail = e.read().decode(errors="replace")
            sys.exit(f"error: {method} {url}\n  HTTP {e.code}: {detail}")

    def edit_url(self, edit_id, path=""):
        return f"{API}/{self.package}/edits/{edit_id}{path}"

    def upload_url(self, edit_id, path):
        return f"{UPLOAD_API}/{self.package}/edits/{edit_id}{path}?uploadType=media"


# ----------------------------------------------------------------------------------------------- plan
def read_text(path):
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def build_plan(a):
    md = a.metadata
    plan = {"package": a.package, "track": a.track, "status": a.status, "language": a.language, "steps": []}
    problems = []

    if not a.skip_bundle:
        if not os.path.isfile(a.aab):
            problems.append(f"bundle not found: {a.aab}")
        plan["steps"].append(("upload bundle", a.aab,
                              f"{os.path.getsize(a.aab) / 1e6:.1f} MB" if os.path.isfile(a.aab) else "MISSING"))
        notes = read_text(os.path.join(md, "changelogs", f"{a.version_code}.txt"))
        if notes and len(notes) > LIMITS["release_notes"]:
            problems.append(f"release notes are {len(notes)} chars (max {LIMITS['release_notes']})")
        plan["steps"].append(("set track", a.track,
                              f"release '{a.release_name}', versionCode {a.version_code}, status {a.status}, "
                              f"notes: {len(notes) if notes else 0} chars"))
        plan["release_notes"] = notes

    if not a.skip_listing:
        listing = {k: read_text(os.path.join(md, f"{k}.txt")) for k in ("title", "short_description", "full_description")}
        for k, v in listing.items():
            if v is None:
                problems.append(f"missing {os.path.join(md, k + '.txt')}")
            elif len(v) > LIMITS[k]:
                problems.append(f"{k} is {len(v)} chars (max {LIMITS[k]})")
        plan["listing"] = listing
        plan["steps"].append(("update listing", a.language,
                              ", ".join(f"{k}={len(v) if v else 0} chars" for k, v in listing.items())))

    if not a.skip_images:
        images = {}
        for image_type, pattern in IMAGE_TYPES:
            files = sorted(glob.glob(os.path.join(md, "images", pattern)))
            images[image_type] = files
            if not files:
                problems.append(f"no {image_type} image ({os.path.join(md, 'images', pattern)})")
            plan["steps"].append((f"replace {image_type}", f"{len(files)} file(s)",
                                  ", ".join(os.path.basename(f) for f in files)))
        if len(images.get("phoneScreenshots", [])) > 8:
            problems.append("more than 8 phone screenshots")
        plan["images"] = images

    plan["steps"].append(("validate edit", "", ""))
    plan["steps"].append(("discard edit (validate-only)" if a.validate_only else "commit edit", "",
                          "changesNotSentForReview=true" if a.changes_not_sent_for_review else ""))
    return plan, problems


def print_plan(plan, problems, a):
    key = os.environ.get(ENV_KEY)
    print(f"Ferry Play upload plan (package {plan['package']})")
    print(f"  service account: ${ENV_KEY} = {key or '(not set)'}"
          + ("" if not key else ("  [found]" if os.path.isfile(key) else "  [MISSING FILE]")))
    print(f"  JWT signer:      {signer_backend()}")
    print(f"  metadata:        {a.metadata}")
    print("  steps:")
    print("    1. create edit")
    for i, (what, target, detail) in enumerate(plan["steps"], 2):
        print(f"    {i}. {what:<28} {target}  {detail}".rstrip())
    if problems:
        print("  problems:")
        for p in problems:
            print(f"    - {p}")
    else:
        print("  checks: OK")


# ----------------------------------------------------------------------------------------------- run
def run(plan, a):
    key = os.environ.get(ENV_KEY)
    if not key or not os.path.isfile(key):
        sys.exit(f"error: set {ENV_KEY} to the service-account JSON key path")
    c = Client(access_token(key), a.package)

    edit = c.call("POST", f"{API}/{a.package}/edits", body={})
    eid = edit["id"]
    print(f"edit {eid} created")

    if not a.skip_bundle:
        with open(a.aab, "rb") as f:
            data = f.read()
        res = c.call("POST", c.upload_url(eid, "/bundles"), data=data, content_type="application/octet-stream", timeout=900)
        vc = str(res.get("versionCode", a.version_code))
        print(f"bundle uploaded: versionCode {vc}, sha256 {res.get('sha256', '?')}")
        release = {"name": a.release_name, "versionCodes": [vc], "status": a.status}
        if a.status in ("inProgress", "halted"):
            release["userFraction"] = a.user_fraction
        if plan.get("release_notes"):
            release["releaseNotes"] = [{"language": a.language, "text": plan["release_notes"]}]
        c.call("PUT", c.edit_url(eid, f"/tracks/{urllib.parse.quote(a.track)}"),
               body={"track": a.track, "releases": [release]})
        print(f"track '{a.track}' set: {release['name']} ({release['status']})")

    if not a.skip_listing:
        l = plan["listing"]
        c.call("PUT", c.edit_url(eid, f"/listings/{a.language}"), body={
            "language": a.language, "title": l["title"],
            "shortDescription": l["short_description"], "fullDescription": l["full_description"]})
        print(f"listing {a.language} updated")

    if not a.skip_images:
        for image_type, files in plan["images"].items():
            c.call("DELETE", c.edit_url(eid, f"/listings/{a.language}/{image_type}"))
            for f in files:
                with open(f, "rb") as fh:
                    c.call("POST", c.upload_url(eid, f"/listings/{a.language}/{image_type}"),
                           data=fh.read(), content_type="image/png")
            print(f"{image_type}: {len(files)} uploaded")

    c.call("POST", c.edit_url(eid, ":validate"))
    print("edit validated")
    if a.validate_only:
        c.call("DELETE", c.edit_url(eid))
        print("validate-only: edit discarded, nothing published")
        return
    q = "?changesNotSentForReview=true" if a.changes_not_sent_for_review else ""
    c.call("POST", c.edit_url(eid, ":commit") + q)
    print("edit committed")


def main():
    ap = argparse.ArgumentParser(description="Upload Ferry's AAB and listing via the Play Developer API (v3 edits).")
    ap.add_argument("--package", default=PACKAGE)
    ap.add_argument("--aab", default=DEFAULT_AAB)
    ap.add_argument("--metadata", default=DEFAULT_METADATA, help="fastlane-style listing folder for one language")
    ap.add_argument("--language", default="en-US")
    ap.add_argument("--track", default="internal",
                    help="internal, alpha (closed testing), beta (open testing), production, or a custom closed track name")
    ap.add_argument("--status", default="draft", choices=["draft", "completed", "inProgress", "halted"],
                    help="release status (draft apps only accept 'draft')")
    ap.add_argument("--user-fraction", type=float, default=0.1, help="for --status inProgress (staged rollout)")
    ap.add_argument("--version-code", default="3", help="versionCode used to find changelogs/<code>.txt")
    ap.add_argument("--release-name", default="1.1 (3)")
    ap.add_argument("--skip-bundle", action="store_true")
    ap.add_argument("--skip-listing", action="store_true")
    ap.add_argument("--skip-images", action="store_true")
    ap.add_argument("--validate-only", action="store_true", help="validate the edit, then delete it")
    ap.add_argument("--changes-not-sent-for-review", action="store_true",
                    help="commit without sending for review (needed when Console has 'managed publishing' rules)")
    ap.add_argument("--dry-run", action="store_true", help="print the plan and checks; no network access")
    a = ap.parse_args()

    plan, problems = build_plan(a)
    print_plan(plan, problems, a)
    if a.dry_run:
        print("dry run: nothing sent")
        return 1 if problems else 0
    if problems:
        sys.exit("error: fix the problems above first")
    run(plan, a)
    return 0


if __name__ == "__main__":
    sys.exit(main())
