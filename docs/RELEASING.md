# Cutting a release

The order below is not a preference: it is what the workflow in
`.github/workflows/build.yml` requires. Follow it as written.

1. **Bump on a branch, through a PR.** In `module.prop` set `version=vX.Y.Z` and
   `versionCode` to `(major*100 + minor*10 + patch) * 1000 + 01` (v1.4.4 →
   144001, v1.5.1 → 151001; the artifact counter on main advances it by one per
   uploaded artifact after that). Add the CHANGELOG section and
   `release-notes/vX.Y.Z.md` in the same commit. The release title is the tag
   name; the notes file is the exact public body. Open the PR and review the
   tag, title and body before any tag is pushed.

   **The numbering rule that keeps updates arriving:** a release code is
   `version_number * 1000 + counter`, and any non-main build (branch or PR) is
   stamped in that version's 900-999 band. That band is above the version's own
   release and below the next version's first release, so a test build can
   never outrank an official one. Never stamp a branch build by concatenating
   the version with the run number: a code like 150268 outranks every release
   the counter can produce, and a phone left running that build is never
   offered an official update again. The arithmetic is one script,
   `scripts/versioncode.sh` (`release`, `main`, `branch`), with its cases in
   `tests/test_versioncode.sh`; do not recompute a code by hand.

2. **Merge the bump PR first, then tag.** The `release` job runs on a `v*` tag
   and builds from the tag's tree, so the version inside the zip is whatever
   `module.prop` says at the tagged commit. Its last step commits `update.json`
   on top of the tag and pushes `HEAD:main`, which only fast-forwards when the
   tag is a descendant of main. Merging the bump before the tag is also safe for
   installed modules: `update.json` on main still advertises the previous
   version until the release job rewrites it, so nobody is offered a zip that
   does not exist yet.

3. **Tag immediately after the bump merge: no other main run in between.** The
   bump commit carries the release code (`151001` for v1.5.1). If any other
   push to main lands after it, that push's build stamps a *higher* code from
   the same version (`151002`, and it commits the counter that produced it), so
   the tagged release would ship `151001` underneath an artifact already
   published as `151002`. KernelSU only offers an update whose code is higher
   than the installed one, so every phone that took the `151002` artifact would
   never be offered the actual release.

   If a main artifact was built after the bump anyway, the code is raised again
   before tagging: set `versionCode` in `module.prop` above the code that
   artifact received (that is `scripts/versioncode.sh main <version> <counter>`
   for the counter value committed in `.github/artifact-counter`), commit that
   on main, and tag that commit. Never tag a commit whose `versionCode` is at or
   below an artifact already uploaded for the same version.

   **The release job never stamps a code.** The test job stamps an artifact on
   every push, and it runs on a tag as well as on a branch, but that artifact is
   not the one the release publishes: the release job builds the module as
   written and generates `update.json` from the code in the checked-out
   `module.prop`. So for a release the committed `versionCode` has to be the
   release code itself and above every stamped artifact that came before it -
   nothing on the release path will raise it for you.

   **The check that is supposed to catch this only warns.** The release job's
   "Check the release versionCode" step prints `::warning` and carries on in
   three cases, so a tag can still be pushed through it: a non-numeric code; a
   code *below* this version's release code; and a `version=` line that
   `scripts/versioncode.sh release` cannot read, where the step cannot compute
   the code it compares against, warns that it could not, and exits 0 - a
   malformed `version=` line skips the comparison entirely. A code equal to the
   release code is the correct state for a release and warns about nothing: the
   step prints its info line and falls through. A code above it prints a
   different info line and also continues. Until that step fails instead of
   warning, this item is a human check, not a machine one: read the step's log
   in the tag run before the release is announced. When the workflow is next
   touched, make that step exit non-zero in each of those cases rather than
   warn, so the one version mistake that can cost a release is caught by the
   machine.

4. **Wait for the test job on the merge commit to conclude success.** Tag a red
   main and the release job's `needs: test` fails anyway.

5. **Only after reviewing the release metadata, tag that exact commit and push
   the tag.** Lightweight tag, matching the earlier releases:
   `git tag vX.Y.Z <merge-sha> && git push origin vX.Y.Z`. This push starts the
   public release workflow automatically.

6. **Let the tag run publish the reviewed payload.** Its `release` job builds
   `dist/scgkeg-vX.Y.Z.zip` with `--zip-url` for that tag, publishes it with
   title equal to the tag and the exact body in
   `release-notes/vX.Y.Z.md`, and commits `update.json` for the new version back
   to main.

7. **Verify, in this order.** The asset URL resolves
   (`https://github.com/geka-instinct/scgkeg/releases/download/vX.Y.Z/scgkeg-vX.Y.Z.zip`);
   the sha256 you quote is computed from the **downloaded asset**, never from a
   local preview build (CI rebuilds from the tag, so the bytes differ); and
   `update.json` on main names the new version, versionCode and zip URL.

8. **If the release job fails after the tag,** delete the tag and any release
   the action created, fix the cause, and tag again. `update.json`
   only changes when the release job reaches its last step, so a failed run
   leaves it on the previous version.
