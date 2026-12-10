#!/usr/bin/env python3
"""Produce the archive for a separately approved manual export, not an IPA.

The protected operator supplies the approval. This helper verifies its binding;
reading approval.json is not proof of authorization.
"""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import subprocess
import sys


SPEC = "project.manual-archive.yml"
PROJECT = "LanyardManualArchive.xcodeproj"
ARCHIVE = "Lanyard.xcarchive"
SHA = r"[0-9a-f]{40}"
PIN = r"[0-9a-f]{64}"
TASK = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
UUID = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
PHONE_APP = Path("LanyardPhone.app")
WATCH_APP = PHONE_APP / "Watch/LanyardWatch.app"
TIME_SENSITIVE = "com.apple.developer.usernotifications.time-sensitive"


class Refused(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refused(reason)


def arguments(argv):
    require(len(argv) == 6, "expected SOURCE TASK CORE_SHA UTC_BUILD HTTPS_ORIGIN VERSION")
    source, task, revision, build, origin, version = argv
    require(re.fullmatch(TASK, task) and re.fullmatch(SHA, revision),
            "invalid approval or revision")
    require(re.fullmatch(r"20[0-9]{10}", build), "invalid UTC build")
    dt.datetime.strptime(build, "%Y%m%d%H%M")
    require(re.fullmatch(r"https://[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*(?::[0-9]{1,5})?/?", origin),
            "invalid install HTTPS origin")
    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version), "invalid marketing version")
    return Path(source).resolve(strict=True), task, revision, build, origin, version


def unique_pairs(pairs):
    fields = dict(pairs)
    require(len(fields) == len(pairs), "duplicate approval field")
    return fields


def private_file(path, limit):
    require(path.is_file() and path.resolve() == path, "private input unavailable")
    st = path.stat()
    require(st.st_uid == os.getuid() and st.st_mode & 0o777 == 0o600 and st.st_size <= limit,
            "private input unavailable")
    return path.read_bytes()


def read_approval(raw, task, revision, build):
    plan = json.loads(raw, object_pairs_hook=unique_pairs)
    require(isinstance(plan, dict) and set(plan) == {"task", "revision", "build", "team", "identity_sha256", "profiles"},
            "unexpected approval fields")
    require((plan["task"], plan["revision"], plan["build"]) == (task, revision, build),
            "approval does not bind this task, Core revision and build")
    require(isinstance(plan["team"], str) and re.fullmatch(r"[A-Z0-9]{10}", plan["team"]), "invalid team pin")
    require(isinstance(plan["identity_sha256"], str) and re.fullmatch(PIN, plan["identity_sha256"]), "invalid identity pin")
    pins = plan["profiles"]
    require(isinstance(pins, dict) and len(pins) == 2 and all(isinstance(v, str) and re.fullmatch(PIN, v) for v in pins.values())
            and len(set(pins.values())) == 2, "expected two distinct profile pins")
    phone = next((b for b in pins if not b.endswith(".watchkitapp")), "")
    require(re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", phone) and set(pins) == {phone, phone + ".watchkitapp"},
            "approval does not pin the exact companion pair")
    return plan, phone


def digest(data):
    return hashlib.sha256(data).hexdigest()


def profile_selection(profile, raw, plan, bundle, *, phone, now):
    require(digest(raw) == plan["profiles"][bundle], "profile does not match its approved pin")
    require(profile.get("TeamIdentifier") == [plan["team"]], "profile team does not match")
    expiry = profile.get("ExpirationDate")
    require(isinstance(expiry, dt.datetime) and expiry.replace(tzinfo=dt.timezone.utc) > now, "profile expired or unreadable")
    prefix = profile.get("ApplicationIdentifierPrefix")
    require(isinstance(prefix, list) and len(prefix) == 1 and isinstance(prefix[0], str)
            and re.fullmatch(r"[A-Z0-9]{10}", prefix[0]), "invalid application identifier prefix")
    ent = profile["Entitlements"]
    require(ent.get("application-identifier") == f"{prefix[0]}.{bundle}"
            and ent.get("com.apple.developer.team-identifier") == plan["team"], "wrong app or team entitlement")
    require("ProvisionedDevices" not in profile and profile.get("ProvisionsAllDevices", False) is False
            and ent.get("beta-reports-active") is True and ent.get("get-task-allow") is False, "expected an App Store distribution profile")
    push = ent.get("aps-environment")
    require(push == "production" or (not phone and "aps-environment" not in ent), "production push not verified")
    require(not phone or ent.get(TIME_SENSITIVE) is True, "phone Time Sensitive is not Boolean true")
    uuid = profile.get("UUID")
    require(isinstance(uuid, str) and re.fullmatch(UUID, uuid), "unverified profile UUID")
    pinned = [c for c in profile.get("DeveloperCertificates", []) if isinstance(c, bytes) and digest(c) == plan["identity_sha256"]]
    require(len(pinned) == 1, "profile lacks the unique approved distribution certificate")
    return uuid.upper(), hashlib.sha1(pinned[0], usedforsecurity=False).hexdigest().upper()


def archive_args(job, plan, phone, origin, version, phone_selection, watch_selection):
    phone_id, cert = phone_selection
    watch_id, watch_cert = watch_selection
    require(phone_id != watch_id and cert == watch_cert, "requires distinct profiles and one shared certificate")
    return ["/usr/bin/xcodebuild", "archive", "-quiet", "-project", PROJECT, "-scheme", "LanyardPhone",
            "-configuration", "Release", "-destination", "generic/platform=iOS",
            "-derivedDataPath", str(job / "DerivedData"), "-archivePath", str(job / ARCHIVE),
            f"PHONE_BUNDLE_ID={phone}", f"LANYARD_BASE_URL={origin}", f"DEVELOPMENT_TEAM={plan['team']}",
            f"MARKETING_VERSION={version}", f"CURRENT_PROJECT_VERSION={plan['build']}",
            f"LANYARD_ARCHIVE_IDENTITY={cert}", f"LANYARD_PHONE_PROFILE={phone_id}", f"LANYARD_WATCH_PROFILE={watch_id}"]


def operator_home():
    return Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()


def command(argv, reason, cwd, *, timeout=30, output=True):
    # A caller's Xcode config, storage, credentials or developer directory must not leak in.
    env = {"HOME": str(operator_home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", "LC_ALL": "C"}
    result = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            stdout=subprocess.PIPE if output else subprocess.DEVNULL, timeout=timeout)
    require(result.returncode == 0, reason)
    return result.stdout


def verify_embedding(job, plan, phone):
    root = job / ARCHIVE / "Products/Applications"
    for relative, bundle in ((PHONE_APP, phone), (WATCH_APP, phone + ".watchkitapp")):
        profile = root / relative / "embedded.mobileprovision"
        require(profile.is_file() and profile.resolve() == profile and digest(profile.read_bytes()) == plan["profiles"][bundle],
                "archive does not embed both approved profiles")


def produce(source, task, revision, build, origin, version):
    require(sys.platform == "darwin", "requires the approved macOS build account")
    job = operator_home() / f"tf-sign-only-{build}"
    require(job.is_dir() and job.resolve() == job and job.stat().st_uid == os.getuid() and job.stat().st_mode & 0o777 == 0o700,
            "requires a private, separate staging directory")
    require({p.name for p in job.iterdir()} == {"approval.json", "Phone.mobileprovision", "Watch.mobileprovision"},
            "archive staging already used or missing its exact three inputs")
    git = ["/usr/bin/git", "-c", "core.fsmonitor=false"]
    require(command(git + ["rev-parse", "--show-toplevel"], "source is not a checkout", source).decode().strip() == str(source)
            and command(git + ["rev-parse", "HEAD"], "source revision unavailable", source).decode().strip() == revision
            and not command(git + ["status", "--porcelain", "--untracked-files=all"], "source state unavailable", source),
            "expected a clean checkout of the exact approved Core revision")
    ios = source / "ios"
    require(not any(os.path.lexists(ios / f) for f in ("Local.xcconfig", SPEC, PROJECT, "TestFlight-Info.plist", "TestFlight-Watch-Info.plist")),
            "requires a fresh archive checkout without local Xcode overrides")
    approval = private_file(job / "approval.json", 4096)
    plan, phone = read_approval(approval, task, revision, build)
    selections = []
    for profile_file, bundle in (("Phone.mobileprovision", phone), ("Watch.mobileprovision", phone + ".watchkitapp")):
        path = job / profile_file
        raw = private_file(path, 2 * 1024 * 1024)
        require(digest(raw) == plan["profiles"][bundle], "profile does not match its approved pin")
        profile = plistlib.loads(command(["/usr/bin/security", "cms", "-D", "-i", str(path)], "profile CMS unreadable", job))
        selections.append(profile_selection(profile, raw, plan, bundle, phone=(bundle == phone), now=dt.datetime.now(dt.timezone.utc)))
    argv = archive_args(job, plan, phone, origin, version, *selections)
    identities = command(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], "local signing identity unavailable", job)
    require(re.findall(rb"^\s*[0-9]+\) ([A-F0-9]{40}) ", identities, re.M).count(selections[0][1].encode()) == 1,
            "approved local distribution identity not unique")

    with (job / "ARCHIVE_ATTEMPTED").open("x") as marker:
        marker.write(revision + "\n")
    spec = Path(__file__).resolve().parent.parent / SPEC
    with (ios / SPEC).open("xb") as staged:
        staged.write(spec.read_bytes())
    command([str(ios / "bin/generate"), "--spec", SPEC], "manual project generation failed", ios, timeout=90, output=False)
    command(argv, "manual archive failed; reconcile the private staging directory", ios, timeout=1800, output=False)
    verify_embedding(job, plan, phone)
    require(private_file(job / "approval.json", 4096) == approval, "approval changed during archive")
    with (job / "CORE_COMMIT").open("x") as receipt:
        receipt.write(revision + "\n")


def main(argv):
    os.umask(0o077)
    try:
        produce(*arguments(argv))
    except Refused as error:
        print(f"Archive refused: {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, TypeError, AttributeError, KeyError, plistlib.InvalidFileException, subprocess.SubprocessError):
        print("Archive refused: could not read or verify an input; reconcile staging before any follow-up", file=sys.stderr)
        return 1
    print("Local archive staged for protected verification. No export or upload performed.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
