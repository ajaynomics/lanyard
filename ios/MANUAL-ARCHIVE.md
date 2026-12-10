# Manual archive for a protected, sign-only release

This opt-in path produces an archive, not an export or upload. It does not
change the normal `project.testflight.yml` or simulator build. Only the
protected release operator may launch it after verifying the owner decision
and green Core revision. A local `approval.json` is not authority to sign.

## Input and output

Use a separate, clean checkout of the approved, merged Core source. The
producer may be reviewed separately from the source it builds: it copies
only its opt-in spec into the fresh source checkout, then checks the build
against the approved source revision. Do not use an existing build folder
or a checkout with `Local.xcconfig` or generated Xcode outputs.

In the build account's separate mode-0700 `~/tf-sign-only-<UTC_BUILD>`
directory, the protected launcher stages:

- Mode-0600 `approval.json`, independently bound to the approved full `task`,
  source `revision`, UTC `build`, `team`, `identity_sha256` (SHA-256 of the
  public leaf certificate's DER), and `profiles` (the exact phone and
  existing companion Watch bundle IDs mapped to their two profile SHA-256s).
- Mode-0600 `Phone.mobileprovision` and `Watch.mobileprovision`, the exact
  approved profiles. They are read to verify each pin and get its UUID.
  Both must already be available to Xcode; this helper does not install a
  profile or add/unlock an identity.

From the reviewed tooling checkout, the protected operator's invocation is:

```sh
python3 -B ios/bin/archive-manual.py SOURCE FULL_TASK_ID FULL_CORE_SHA UTC_BUILD HTTPS_ORIGIN VERSION
```

The launcher binds the source path, install HTTPS origin and marketing
version. The helper checks the protected inputs and uses the same pinned
certificate for both targets. Only the separate Release spec is manual.
Each target gets its own `PROVISIONING_PROFILE_SPECIFIER`; the Watch still
uses the phone's ID plus `.watchkitapp` and is embedded by the existing
scheme. There is no provisioning update or authentication-key flag, no
export and no upload. It refuses to reuse archive staging after an attempt.

After Xcode returns and both embedded profile digests match, the operator's
folder contains `Lanyard.xcarchive` and `CORE_COMMIT` with the source SHA.
The export helper consumes those artifacts and the *original* `approval.json`
unchanged. Do not replace the plan's pins with values learned from the
archive. The export still checks both applications, signed entitlements,
certificate, profiles, and exact Watch identity. This does not pin Watch
binary bytes. The prior valid build stays untouched.

## Verify before using on the build Mac

Offline tests verify the spec and fixed argument list with synthetic profiles
and a simulated archive result. They do not run Xcode or sign anything:

```sh
python3 -B ios/test/archive_manual_test.py
bin/rails test test/native_manual_archive_test.rb  # from the repository root
```

After separate approval to use the Mac, verify that XcodeGen resolves the
new scheme and that both Release targets are Manual, each UUID resolves to
the intended existing profile, and Xcode resolves the shared certificate
selector to the approved existing identity. Verify the build account's
existing access and the exact source without unlocking/importing keys or
regenerating profiles. If a target resolves different settings or the inputs
are unavailable, stop. A later authorized archive and protected export must
prove the phone's Boolean Time Sensitive and production push entitlements,
and unchanged approved Watch identity/profile. No live signing or upload
is authorized by this document.
