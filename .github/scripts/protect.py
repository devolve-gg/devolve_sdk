"""Local owner-only setup. Never run this with an Actions token or on a PR."""

import argparse
import base64
import json
import os
import re
import subprocess
import sys

REPO = "devolve-gg/devolve_sdk"
OWNER = "nmfisher"
APPLE = {
    "MACOS_SIGNING_P12",
    "MACOS_SIGNING_P12_PASSWORD",
    "MACOS_SIGNING_IDENTITY",
    "NOTARY_API_KEY",
    "NOTARY_KEY_ID",
    "NOTARY_ISSUER_ID",
}


def api(path="", method="GET", body=None):
    command = ["gh", "api", "--method", method, "repos/" + REPO + path]
    if body is not None:
        command += ["--input", "-"]
    result = subprocess.run(
        command,
        input=json.dumps(body) if body is not None else None,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    return json.loads(result.stdout) if result.stdout.strip() else None


def require(condition, message):
    if not condition:
        sys.exit(message)


def ruleset(name, target, ref, rules, bypass=None):
    return dict(
        name=name,
        target=target,
        enforcement="active",
        rules=rules,
        conditions={"ref_name": {"include": [ref], "exclude": []}},
        bypass_actors=[]
        if not bypass
        else [dict(actor_type="RepositoryRole", actor_id=5, bypass_mode=bypass)],
    )


def desired_rules():
    # Admin PR bypass permits the sole maintainer to merge their own reviewed work.
    return [
        ruleset(
            "SDK pull requests",
            "branch",
            "refs/heads/master",
            [
                dict(
                    type="pull_request",
                    parameters=dict(
                        required_approving_review_count=1,
                        require_code_owner_review=True,
                        dismiss_stale_reviews_on_push=True,
                        require_last_push_approval=False,
                        required_review_thread_resolution=True,
                    ),
                )
            ],
            "pull_request",
        ),
        ruleset(
            "SDK branch integrity",
            "branch",
            "refs/heads/master",
            [
                dict(type="deletion"),
                dict(type="non_fast_forward"),
                dict(
                    type="required_status_checks",
                    parameters=dict(
                        strict_required_status_checks_policy=True,
                        required_status_checks=[
                            dict(context="Security checks", integration_id=15368)
                        ],
                    ),
                ),
            ],
        ),
        ruleset(
            "SDK production branch", "branch", "refs/heads/release",
            [dict(type="creation"), dict(type="update")], "always"
        ),
        ruleset(
            "SDK production history", "branch", "refs/heads/release",
            [dict(type="deletion"), dict(type="non_fast_forward")]
        ),
        ruleset(
            "CLI release tags", "tag", "refs/tags/v*", [dict(type="creation")], "always"
        ),
        ruleset(
            "Immutable CLI tags",
            "tag",
            "refs/tags/v*",
            [dict(type="deletion"), dict(type="update")],
        ),
    ]


def matches(expected, actual):
    """GitHub may include additional default fields in returned rule parameters."""
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            k in actual and matches(v, actual[k]) for k, v in expected.items()
        )
    if isinstance(expected, list):
        return (
            isinstance(actual, list)
            and len(expected) == len(actual)
            and all(any(matches(e, a) for a in actual) for e in expected)
        )
    return expected == actual


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--apply", action="store_true", help="Set protections on the public repository"
    )
    parser.add_argument(
        "--checks-only", action="store_true",
        help="Verify repository controls before provisioning signing credentials",
    )
    args = parser.parse_args()
    apply = args.apply
    require(not os.getenv("GITHUB_ACTIONS"), "Run locally from a reviewed checkout.")
    repo = api()
    require(
        repo["permissions"]["admin"] and repo["default_branch"] == "master",
        "Expected administrator access and master as the default branch.",
    )
    require(
        repo["visibility"] == "public",
        "Public-only protections unavailable. Visibility unchanged.",
    )
    workflow = base64.b64decode(
        api("/contents/.github/workflows/check.yml?ref=master")["content"]
    ).decode()
    refs = re.findall(r"uses:\s+(\S+)", workflow)
    require(
        all(re.fullmatch(r"[^@]+@[a-f0-9]{40}", ref) for ref in refs)
        and "environment: cli-apple" in workflow
        and "name: Security checks" in workflow,
        "Land the hardened workflow before enforcing full SHA pins and required checks.",
    )
    owner = api("/collaborators/" + OWNER + "/permission")
    require(owner["permission"] == "admin", "Check the designated reviewer.")
    actor = owner["user"]["id"]
    environments = ["cli-apple", "cli-release"]
    for name in environments:
        refs = api("/environments/" + name + "/deployment-branch-policies")[
            "branch_policies"
        ]
        require(
            {(r["type"], r["name"]) for r in refs}
            == {("tag", "v*"), ("branch", "master")},
            "Check the deployment refs for " + name,
        )
    if apply:
        for name in environments:
            api(
                "/environments/" + name,
                "PUT",
                dict(
                    reviewers=[dict(type="User", id=actor)],
                    prevent_self_review=False,
                    can_admins_bypass=False,
                    deployment_branch_policy=dict(
                        protected_branches=False, custom_branch_policies=True
                    ),
                ),
            )
        policy = api("/actions/permissions")
        api(
            "/actions/permissions",
            "PUT",
            dict(
                enabled=policy["enabled"],
                allowed_actions=policy.get("allowed_actions", "all"),
                sha_pinning_required=True,
            ),
        )
        api(
            "/actions/permissions/workflow",
            "PUT",
            dict(
                default_workflow_permissions="read",
                can_approve_pull_request_reviews=False,
            ),
        )
        api(
            "/actions/permissions/fork-pr-contributor-approval",
            "PUT",
            dict(approval_policy="all_external_contributors"),
        )
        api("/vulnerability-alerts", "PUT")
        api(
            "",
            "PATCH",
            dict(
                security_and_analysis={
                    field: {"status": "enabled"}
                    for field in ("secret_scanning", "secret_scanning_push_protection")
                }
            ),
        )
        existing = {
            r["name"]: r for r in api("/rulesets?includes_parents=false&per_page=100")
        }
        for rule in desired_rules():
            previous = existing.get(rule["name"])
            if previous:
                api("/rulesets/" + str(previous["id"]), "PUT", rule)
            else:
                api("/rulesets", "POST", rule)

    failures = []

    def check(ok, label):
        print(("OK   " if ok else "FAIL ") + label)
        if not ok:
            failures.append(label)

    for name in environments:
        env = api("/environments/" + name)
        check(
            env.get("can_admins_bypass") is False
            and env["deployment_branch_policy"]["custom_branch_policies"]
            and any(
                rule["type"] == "required_reviewers"
                and any(r["reviewer"]["id"] == actor for r in rule["reviewers"])
                for rule in env["protection_rules"]
            ),
            name + " reviewer and no admin bypass",
        )
        names = {
            s["name"] for s in api("/environments/" + name + "/secrets")["secrets"]
        }
        expected = (
            {"APPLE_" + key for key in APPLE}
            if name == "cli-apple"
            else {"DEVOLVE_UPDATE_PRIVATE_KEY"}
        )
        if args.checks_only:
            print("SKIP " + name + " credentials (signing readiness not checked)")
        else:
            check(expected <= names, name + " credentials present")
    check(
        api("/actions/organization-secrets")["total_count"] == 0,
        "No inherited organization secrets",
    )
    names = {s["name"] for s in api("/actions/secrets?per_page=100")["secrets"]}
    check(
        not names.intersection(
            APPLE | {"APPLE_" + k for k in APPLE} | {"DEVOLVE_UPDATE_PRIVATE_KEY"}
        ),
        "No repository-level signing credentials",
    )
    check(
        api("/actions/permissions").get("sha_pinning_required"),
        "Immutable action references",
    )
    policy = api("/actions/permissions/workflow")
    check(
        policy["default_workflow_permissions"] == "read"
        and not policy["can_approve_pull_request_reviews"],
        "Read-only workflow defaults",
    )
    check(
        api("/actions/permissions/fork-pr-contributor-approval")["approval_policy"]
        == "all_external_contributors",
        "External contributor approvals",
    )
    api("/vulnerability-alerts")
    for field in ("secret_scanning", "secret_scanning_push_protection"):
        check(api()["security_and_analysis"][field]["status"] == "enabled", field)
    active = {
        r["name"]: r
        for r in api("/rulesets?includes_parents=false&per_page=100")
        if r["enforcement"] == "active"
    }
    for rule in desired_rules():
        current = active.get(rule["name"])
        details = api("/rulesets/" + str(current["id"])) if current else {}
        check(
            details.get("target") == rule["target"]
            and details.get("conditions") == rule["conditions"]
            and matches(rule["rules"], details["rules"])
            and details.get("bypass_actors", []) == rule["bypass_actors"],
            rule["name"],
        )
    if failures:
        sys.exit("Resolve all failed checks before releasing.")


if __name__ == "__main__":
    main()
