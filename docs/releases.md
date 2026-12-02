# Releasing google

Use `develop` for daily commits and feature pull requests. Push to `develop` as often as needed: it publishes nothing.

```
topic branch ──rebase, fast-forward──▶ develop ──pull request, merge commit──▶ main ──workflow──▶ vMAJOR.MINOR.PATCH
```

To release, open one pull request from this repository's `develop` into `main` and merge it with **Create a merge commit**, which keeps the commit messages that choose the version. The merge publishes one Git tag named `vMAJOR.MINOR.PATCH` and one GitHub Release at the merged commit (`.github/workflows/release.yml`). Consumers pin that tag in KRS.

The commits of the pull request determine the bump. The largest change wins:

| Commit subject | From `v0.3.1` | From `v1.2.0` |
| --- | --- | --- |
| `feat: add Drive exports` or `feat(drive): add exports` | `v0.4.0` | `v1.3.0` |
| `feat!: change the client API`, `fix(sheets)!: change write results` or a `BREAKING CHANGE:` footer | `v0.4.0` | `v2.0.0` |
| Any other subject, including `fix:`, `docs:` and `test:` | `v0.3.2` | `v1.2.1` |

While the major number is 0, a breaking change bumps the minor number, so no release is v1.0.0 by accident. v1.0.0 is cut by changing this rule (`.github/workflows/release.yml` and `cmd/tasks/release.odin`) when the owner declares the API stable.

## Steps

1. Run `task version` on `develop`. It prints the current version, the number of pending commits and the version a release would publish. If that is not the version you intend, fix the commit subjects before going on.
2. Run `task check` on the exact commit you are about to release. **Test google** (`.github/workflows/test.yml`) runs the same check on every pull request.
3. Open the pull request and merge it with a merge commit:

   ```sh
   gh pr create --base main --head develop --title "Release vX.Y.Z: <summary>"
   gh pr merge --merge
   ```

4. Check that the release was published:

   ```sh
   gh run list --limit 1        # Release google, completed successfully
   gh release list --limit 1    # google vX.Y.Z, Latest
   ```

5. Bring the merge commit back into `develop`. The tag sits on that commit, and `task version` only sees tags that `develop` contains; without this step it keeps reporting the previous version.

   ```sh
   git fetch origin --tags
   git switch develop
   git merge --ff-only origin/main
   git push origin develop
   ```

If publication fails, rerun **Release google** in GitHub Actions. A later merge also releases every commit that an earlier failed run left unpublished.

The workflow triggers on `pull_request` for a closed pull request, not on `pull_request_target`. GitHub blocks `pull_request_target` on a public repository, and that event no longer starts the job. The job checks out `main` and publishes the merge commit; it does not run the pull request's code. A merge from this repository supplies the `contents: write` token.

Never tag by hand while the repository has a GitHub remote: the workflow owns the tags. Merging into `main` publishes a version that consumers pin, so do it only when a release was asked for.
