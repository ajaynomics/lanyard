"""Offline tests: no Xcode, keychain, profile installation, signing or network."""
import datetime as dt
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch


script = Path(__file__).resolve().parents[1] / "bin/archive-manual.py"
spec = importlib.util.spec_from_file_location("archive_manual", script)
archive = importlib.util.module_from_spec(spec)
spec.loader.exec_module(archive)

TASK = "01234567-0123-4567-89ab-0123456789ab"
CORE = "a" * 40
BUILD = "202611271510"
PHONE = "org.example.assistant"
WATCH = PHONE + ".watchkitapp"
TEAM = "A123456789"
ORIGIN = "https://example.test"
CERT = b"Synthetic public DER fixture, not a signing certificate"
PHONE_UUID = "01234567-0123-4567-89AB-0123456789AA"
WATCH_UUID = "01234567-0123-4567-89AB-0123456789BB"
NOW = dt.datetime(2026, 11, 27, tzinfo=dt.timezone.utc)


def profile(bundle, uuid):
    ent = {"application-identifier": f"{TEAM}.{bundle}", "com.apple.developer.team-identifier": TEAM,
           "beta-reports-active": True, "get-task-allow": False}
    if bundle == PHONE:
        ent.update({archive.TIME_SENSITIVE: True, "aps-environment": "production"})
    return {"UUID": uuid, "TeamIdentifier": [TEAM], "ApplicationIdentifierPrefix": [TEAM],
            "ExpirationDate": dt.datetime(2100, 1, 1), "DeveloperCertificates": [CERT], "Entitlements": ent}


class ManualArchiveTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.source = self.home / "source"
        (self.source / "ios").mkdir(parents=True)
        self.job = self.home / f"tf-sign-only-{BUILD}"
        self.job.mkdir(mode=0o700)
        self.plan = {"task": TASK, "revision": CORE, "build": BUILD, "team": TEAM,
                     "identity_sha256": archive.digest(CERT), "profiles": {}}
        self.phone = self.stage("Phone.mobileprovision", PHONE, profile(PHONE, PHONE_UUID))
        self.watch = self.stage("Watch.mobileprovision", WATCH, profile(WATCH, WATCH_UUID))
        self.write_plan()
        self.commands = []
        self.override_watch = False

    def write_plan(self):
        path = self.job / "approval.json"
        path.write_text(json.dumps(self.plan))
        path.chmod(0o600)

    def stage(self, name, bundle, document):
        path = self.job / name
        path.write_bytes(plistlib.dumps(document))
        path.chmod(0o600)
        self.plan["profiles"][bundle] = archive.digest(path.read_bytes())
        return path

    def arguments(self):
        return [str(self.source), TASK, CORE, BUILD, ORIGIN, "0.1"]

    def fake_command(self, argv, _reason, cwd, **options):
        self.commands.append((argv, cwd, options))
        if argv[0] == "/usr/bin/git":
            return {"--show-toplevel": str(self.source).encode(), "HEAD": CORE.encode(), "--untracked-files=all": b""}[argv[-1]]
        if argv[:3] == ["/usr/bin/security", "cms", "-D"]:
            return Path(argv[-1]).read_bytes()
        if argv[:2] == ["/usr/bin/security", "find-identity"]:
            selector = archive.profile_selection(profile(PHONE, PHONE_UUID), self.phone.read_bytes(), self.plan, PHONE,
                                                 phone=True, now=NOW)[1]
            return f'  1) {selector} "synthetic"\n'.encode()
        if argv[-2:] == ["--spec", archive.SPEC]:
            return b""
        if argv[:2] == ["/usr/bin/xcodebuild", "archive"]:
            root = self.job / archive.ARCHIVE / "Products/Applications"
            for app, staged in [(archive.PHONE_APP, self.phone), (archive.WATCH_APP, self.watch)]:
                folder = root / app
                folder.mkdir(parents=True)
                data = b"unapproved profile" if self.override_watch and app == archive.WATCH_APP else staged.read_bytes()
                (folder / "embedded.mobileprovision").write_bytes(data)
            return b""
        self.fail("unexpected command")

    def produce(self):
        with patch.object(archive.sys, "platform", "darwin"), patch.object(archive, "operator_home", return_value=self.home), \
             patch.object(archive, "command", side_effect=self.fake_command):
            archive.produce(*archive.arguments(self.arguments()))

    def test_one_fixed_archive_only_command_stages_receipt_for_exact_core(self):
        self.produce()
        self.assertEqual((self.job / "CORE_COMMIT").read_text(), CORE + "\n")
        self.assertTrue((self.job / archive.ARCHIVE).is_dir())
        self.assertEqual((self.source / "ios" / archive.SPEC).read_bytes(), (script.parents[1] / archive.SPEC).read_bytes())
        argv = [argv for argv, _, _ in self.commands if argv[0] == "/usr/bin/xcodebuild"]
        self.assertEqual(len(argv), 1)
        command = argv[0]
        self.assertEqual(command[:12], ["/usr/bin/xcodebuild", "archive", "-quiet", "-project", archive.PROJECT, "-scheme",
                                        "LanyardPhone", "-configuration", "Release", "-destination", "generic/platform=iOS",
                                        "-derivedDataPath"])
        settings = dict(a.split("=", 1) for a in command[15:])
        self.assertEqual(settings, {"PHONE_BUNDLE_ID": PHONE, "LANYARD_BASE_URL": ORIGIN, "DEVELOPMENT_TEAM": TEAM,
                                    "MARKETING_VERSION": "0.1", "CURRENT_PROJECT_VERSION": BUILD,
                                    "LANYARD_ARCHIVE_IDENTITY": archive.profile_selection(profile(PHONE, PHONE_UUID), self.phone.read_bytes(), self.plan,
                                                                                         PHONE, phone=True, now=NOW)[1],
                                    "LANYARD_PHONE_PROFILE": PHONE_UUID, "LANYARD_WATCH_PROFILE": WATCH_UUID})
        self.assertNotIn("-allowProvisioningUpdates", command)
        self.assertNotIn("-exportArchive", command)
        self.assertFalse(any("authenticationKey" in arg for arg in command))
        with self.assertRaisesRegex(archive.Refused, "already used"):
            self.produce()

    def test_swapped_or_substituted_watch_cannot_produce_the_core_receipt(self):
        self.override_watch = True
        with self.assertRaisesRegex(archive.Refused, "embed both"):
            self.produce()
        self.assertFalse((self.job / "CORE_COMMIT").exists())
        with self.assertRaisesRegex(archive.Refused, "already used"):
            self.produce()

    def test_changed_input_refuses_before_archive(self):
        self.watch.write_bytes(self.phone.read_bytes())
        with self.assertRaisesRegex(archive.Refused, "approved pin"):
            self.produce()
        self.assertFalse((self.job / "ARCHIVE_ATTEMPTED").exists())
        self.assertFalse(any(argv[0] == "/usr/bin/xcodebuild" for argv, _, _ in self.commands))

    def test_profile_with_wrong_target_missing_identity_or_string_true_is_refused(self):
        for field, payload, reason in [("TeamIdentifier", ["B123456789"], "profile team"),
                                       ("DeveloperCertificates", [b"another cert"], "unique approved"),
                                       ("Entitlements", dict(profile(PHONE, PHONE_UUID)["Entitlements"], **{archive.TIME_SENSITIVE: "true"}), "Boolean true")]:
            with self.subTest(field=field):
                candidate = profile(PHONE, PHONE_UUID)
                candidate[field] = payload
                staged = self.stage("Phone.mobileprovision", PHONE, candidate)
                with self.assertRaisesRegex(archive.Refused, reason):
                    archive.profile_selection(candidate, staged.read_bytes(), self.plan, PHONE, phone=True, now=NOW)

    def test_unlisted_profile_and_unbound_core_refuse(self):
        encoded = json.dumps(self.plan).encode()
        for inputs in [("f" * 36, CORE, BUILD), (TASK, "b" * 40, BUILD), (TASK, CORE, "202611271511")]:
            with self.assertRaisesRegex(archive.Refused, "approval does not bind"):
                archive.read_approval(encoded, *inputs)
        self.plan["profiles"][PHONE + ".extension"] = "c" * 64
        with self.assertRaisesRegex(archive.Refused, "two distinct profile pins"):
            archive.read_approval(json.dumps(self.plan).encode(), TASK, CORE, BUILD)
        with self.assertRaisesRegex(archive.Refused, "duplicate approval field"):
            archive.read_approval(b'{"task":0,"task":1}', TASK, CORE, BUILD)

    def test_only_fixed_arguments_and_private_settings(self):
        with self.assertRaisesRegex(archive.Refused, "expected SOURCE"):
            archive.arguments(self.arguments() + ["-allowProvisioningUpdates"])
        override = self.arguments()
        override[4] = "https://example.test/$(OTHER_CODE_SIGN_FLAGS)"
        with self.assertRaisesRegex(archive.Refused, "HTTPS origin"):
            archive.arguments(override)
        (self.source / "ios/Local.xcconfig").write_text("CODE_SIGN_STYLE=Automatic\n")
        with self.assertRaisesRegex(archive.Refused, "without local Xcode overrides"):
            self.produce()
        (self.source / "ios/Local.xcconfig").unlink()
        (self.job / "approval.json").chmod(0o644)
        with self.assertRaisesRegex(archive.Refused, "private input"):
            self.produce()

    def test_command_does_not_forward_caller_configuration(self):
        with patch.dict(archive.os.environ, {"XCODE_XCCONFIG_FILE": "injected", "DEVELOPER_DIR": "injected", "HOME": "injected"}), \
             patch.object(archive, "operator_home", return_value=self.home), \
             patch.object(archive.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, b"ok")) as run:
            self.assertEqual(archive.command(["fixture"], "fixture", self.home), b"ok")
        self.assertEqual(set(run.call_args.kwargs["env"]), {"HOME", "PATH", "LC_ALL"})
        self.assertEqual(run.call_args.kwargs["env"]["HOME"], str(self.home))
        self.assertEqual(run.call_args.kwargs["stdin"], subprocess.DEVNULL)


if __name__ == "__main__":
    unittest.main()
