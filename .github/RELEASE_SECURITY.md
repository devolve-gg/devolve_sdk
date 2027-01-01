# Release protection checklist

## Before enabling workflows

1. Review workflow changes, ownership, dependencies, public keys and write access. Keep signing material out of the repository and fork jobs.
2. Restrict both signing environments to the branch `master` and tags `v*`. Use the [documented environment secrets](../apps/publisher_cli/README.md#macos-release-signing). Preserve independent backups. Keep repository and organization secrets out of this repository.
3. Protect `master` and require the **Security checks** job. Only maintainers can advance `release` to a tested commit from `master`. Preserve the previous production revision in the deployment record.

## Apply public settings

From a trusted, reviewed checkout as an authenticated repository administrator, run:

```sh
python3 .github/scripts/protect.py --apply
python3 .github/scripts/protect.py
```

The first command creates or updates the named rulesets and security controls. The second checks them without writing. Use `--checks-only` during initial setup to skip credential readiness checks. Always run the full verification before approving a release. Both commands require a public repository and the hardened default workflow. The script preserves the current Actions enablement and allowed-actions policy. If GitHub leaves admin bypass enabled, uncheck **Allow administrators to bypass configured protection rules** on each environment and rerun verification. Resolve any failed checks before releasing.

The policy requires external PR workflow approval, read-only workflow defaults, full action commit pins, vulnerability alerts, secret scanning and push protection. The branch rules require PRs, code owner review and current security checks. The repository admin can bypass the review rule only through a PR so the sole maintainer can merge their own changes. Branch integrity checks remain mandatory. Admins can create release tags. A separate rule prevents updating or deleting them.

The designated reviewer is the sole maintainer, `@nmfisher`. Self-review is allowed for deployments so owner-initiated builds can be approved. When a second trusted reviewer joins, disable self-review and remove the admin PR review bypass in the setup script and GitHub. Approval by the same person is an explicit checkpoint, not independent review.

## CI and release builds

Security checks run on every push and pull request. The workflow compares each branch push with its previous tip and each PR with its merge base. It selects affected Linux tests, including consumers of shared libraries. Docs-only edits build the docs. Changes to dependency manifests, unknown paths, missing history, tags and manual runs select all Linux checks. New commits can cancel superseded test jobs on the same ref when they cover the same checks.

Keep the selection rules in `.github/scripts/ci_changes.py` in sync with local dependencies and integration tests. Routine worker checks cache Cargo downloads and build dependencies, then recompile the host. Manual and tagged builds skip this cache and build the standalone host separately.

For cross-platform testing, manually run **Build and check Devolve** on a feature branch. Manual runs and `v*` tag pushes build all six native CLI packages after the Linux checks pass. Only a release tag or a manual run on `master` can proceed to release approval.

## Review a release

Review the exact commit, workflow changes, dependencies, native build results and public root before approving either environment. Approve the Apple job first. Confirm notarization and inspect the run before approving the update signature. Only distribute the combined `publisher-cli-release` artifact. Treat individual CI artifacts as untrusted.

Fork tests use `pull_request` on hosted runners. Keep signing credentials, persistent runners, privileged triggers and production caches out of those jobs. Never run an unreviewed PR on the root-key Mac. Do not import an external PR's artifacts into a release run.
