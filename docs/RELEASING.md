# Cutting a release

The order below is not a preference: it is what the workflow in
`.github/workflows/build.yml` requires. Follow it as written.

1. **Bump on a branch, through a PR.** In `module.prop` set `version=vX.Y.Z` and
   `versionCode` to `major*100 + minor*10 + patch`, then `01` (v1.4.4 → 14401;
   the artifact counter on main advances it by one per uploaded artifact after
   that). Add the CHANGELOG section in the same commit. Open the PR.

2. **Merge the bump PR first, then tag.** The `release` job runs on a `v*` tag
   and builds from the tag's tree, so the version inside the zip is whatever
   `module.prop` says at the tagged commit. Its last step commits `update.json`
   on top of the tag and pushes `HEAD:main`, which only fast-forwards when the
   tag is a descendant of main. Merging the bump before the tag is also safe for
   installed modules: `update.json` on main still advertises the previous
   version until the release job rewrites it, so nobody is offered a zip that
   does not exist yet.

3. **Wait for the test job on the merge commit to conclude success.** Tag a red
   main and the release job's `needs: test` fails anyway.

4. **Tag that exact commit and push the tag.** Lightweight tag, matching the
   earlier releases: `git tag vX.Y.Z <merge-sha> && git push origin vX.Y.Z`.

5. **Let the tag run do the release.** Its `release` job builds
   `dist/scgkeg-vX.Y.Z.zip` with `--zip-url` for that tag, publishes it with
   generated release notes, and commits `update.json` for the new version back
   to main.

6. **Verify, in this order.** The asset URL resolves
   (`https://github.com/geka-instinct/scgkeg/releases/download/vX.Y.Z/scgkeg-vX.Y.Z.zip`);
   the sha256 you quote is computed from the **downloaded asset**, never from a
   local preview build (CI rebuilds from the tag, so the bytes differ); and
   `update.json` on main names the new version, versionCode and zip URL.

7. **If the release job fails after the tag,** delete the tag (and the draft
   release, if one was created), fix the cause, and tag again. `update.json`
   only changes when the release job reaches its last step, so a failed run
   leaves it on the previous version.
