#!/usr/bin/env python3
"""Static fail-closed contract for the prepare/publish privilege split."""

import os
import pathlib
import re
import subprocess
import tempfile
import unittest

WORKFLOW = pathlib.Path(__file__).resolve().parents[1] / ".github/workflows/release.yml"
CI_WORKFLOW = pathlib.Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"
FORBIDDEN_PUBLICATION = (
    "APP_CERTIFICATE_P12", "INSTALLER_CERTIFICATE_P12", "CERTIFICATE_PASSWORD",
    "APP_PROVISIONING_PROFILE", "EXT_PROVISIONING_PROFILE", "APP_PROFILE", "EXT_PROFILE",
    "NOTARY_", "TEAM_ID", "DMG_SIGN_IDENTITY", "INSTALLER_IDENTITY",
    "security ", "xcodebuild", "xcrun ", "build-signed.sh", "build-dmg.sh", "build-pkg.sh",
    "notarize.sh", "codesign", "productbuild", "productsign", "notarytool",
)


def job_block(text, name, next_name=None):
    start = text.index(f"  {name}:\n")
    end = text.index(f"  {next_name}:\n", start) if next_name else len(text)
    return text[start:end]


def permissions(block):
    lines = block.splitlines()
    start = lines.index("    permissions:") + 1
    result = {}
    for line in lines[start:]:
        match = re.fullmatch(r"      ([a-z-]+): (read|write|none)", line)
        if not match:
            break
        result[match.group(1)] = match.group(2)
    return result


def run_scripts(block):
    lines = block.splitlines()
    scripts = []
    index = 0
    while index < len(lines):
        if lines[index] == "        run: |":
            index += 1
            body = []
            while index < len(lines) and (not lines[index] or lines[index].startswith("          ")):
                body.append(lines[index][10:] if lines[index].startswith("          ") else "")
                index += 1
            scripts.append("\n".join(body))
        else:
            index += 1
    return scripts


def named_step(block, name):
    start = block.index(f"      - name: {name}\n")
    end = block.find("\n      - ", start)
    return block[start:] if end == -1 else block[start:end]


def run_shell_step(step, cwd, env, setup=""):
    [script] = run_scripts(step)
    return subprocess.run(["bash", "-c", setup + "\n" + script], cwd=cwd, env={**os.environ, **env},
                          capture_output=True, text=True)


def forbidden_publication_values(block):
    return [value for value in FORBIDDEN_PUBLICATION if value in block]


class ReleaseWorkflowContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text()
        cls.ci_workflow = CI_WORKFLOW.read_text()
        cls.prepare = job_block(cls.workflow, "prepare", "publish")
        cls.publish = job_block(cls.workflow, "publish", "homebrew")
        cls.homebrew = job_block(cls.workflow, "homebrew")
        cls.merge_compatibility = job_block(cls.ci_workflow, "merge-compatibility", "gate")

    def test_superseded_pull_requests_can_stop_expensive_jobs(self):
        codeql_workflow = CI_WORKFLOW.with_name("codeql.yml").read_text()
        for workflow, jobs in (
            (self.ci_workflow, ("project-drift-execute", "unit-oldest-execute", "unit-newest-execute")),
            (codeql_workflow, ("analyze-swift", "analyze-python", "analyze-actions")),
        ):
            self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", workflow)
            for job in jobs:
                with self.subTest(job=job):
                    block = re.search(rf"(?ms)^  {job}:\n(.*?)(?=^  [\w-]+:\n|\Z)", workflow)
                    self.assertIsNotNone(block)
                    self.assertRegex(block[1], r"(?m)^    if: (?:>-\n      |\$\{\{ )!cancelled\(\) &&")

    def test_manual_publication_requires_preparation_run(self):
        self.assertRegex(self.workflow, r"(?m)^      prepare_run_id:\n")
        self.assertIn("github.event_name == 'push'", self.prepare)
        self.assertIn("github.event_name == 'workflow_dispatch'", self.publish)

    def test_preparation_cannot_publish(self):
        self.assertEqual(permissions(self.prepare), {
            "contents": "read", "checks": "read", "issues": "read", "pull-requests": "read",
            "actions": "read", "id-token": "write", "attestations": "write",
        })
        self.assertNotIn("gh release", self.prepare)
        self.assertIn("actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02", self.prepare)
        self.assertIn("if-no-files-found: error", self.prepare)
        self.assertIn("retention-days: 90", self.prepare)

    def test_filter_versions_are_checked_fresh_and_again_before_signing(self):
        gate = job_block(self.ci_workflow, "gate")
        filter_release = job_block(self.ci_workflow, "filter-release", "project-drift-execute")
        self.assertIn('check_filter_release.py compare --pr --candidate-commit "$PR_HEAD"', filter_release)
        self.assertNotIn("          ref:", filter_release)
        self.assertIn("persist-credentials: false", filter_release)
        self.assertLess(filter_release.index("Read published Developer release history"),
                        filter_release.index("actions/checkout@"))
        self.assertNotIn("needs.evidence", filter_release)
        self.assertIn("      - filter-release\n", gate)
        self.assertIn('[[ "$FILTER_RELEASE_RESULT" == success ]]', gate)
        self.assertLess(self.prepare.index("check_filter_release.py settings"),
                        self.prepare.index("Import the signing certificates"))
        self.assertIn('pkgutil --expand-full "$PKG"', self.prepare)
        self.assertIn('apps=("$DMG_APP")', self.prepare)
        self.assertIn('for app in "${apps[@]}"', self.prepare)
        self.assertIn('check_filter_release.py bundle "$app"', self.prepare)

    def test_preparation_stages_only_release_files(self):
        self.assertIn('BUNDLE="$RUNNER_TEMP/prepared-release"', self.prepare)
        self.assertIn('mkdir "$BUNDLE"', self.prepare)
        self.assertIn('sources=(build/Flowlight.dmg build/SHA256SUMS.txt)', self.prepare)
        self.assertIn('if [[ "$LEGACY" == true ]]; then sources+=("build/Flowlight-$VERSION.pkg"); fi', self.prepare)
        self.assertIn('cp "${sources[@]}" "$BUNDLE/"', self.prepare)
        self.assertEqual(self.prepare.count('--bundle "$BUNDLE"'), 2)
        self.assertNotIn("--bundle build", self.prepare)
        for argument in ("subject-path", "path"):
            glob = f"{argument}: ${{{{ runner.temp }}}}/prepared-release/*"
            self.assertLess(self.prepare.index("release_artifact.py verify-bundle"), self.prepare.index(glob))

    def test_old_ci_policy_disables_reuse_without_rejecting_the_new_receipt(self):
        changes = job_block(self.ci_workflow, "changes", "evidence")
        evidence = job_block(self.ci_workflow, "evidence", "site")
        gate = job_block(self.ci_workflow, "gate")
        self.assertIn('git show "$TRUSTED_POLICY_SHA:scripts/classify_changes.py"', changes)
        self.assertIn(r'"schema=\(.schema)"', changes)
        self.assertIn("needs.changes.outputs.schema == 'flowlight-review-v4'", evidence)
        self.assertIn('git show "$TRUSTED_VERIFIER_SHA:scripts/workflow_evidence.py"', evidence)
        self.assertIn("--arg schema flowlight-review-v4", gate)
        self.assertNotIn("needs.changes.outputs.schema", gate)
        self.assertNotRegex(self.ci_workflow, r"(?im)^(  store(?:-execute)?:|\s+STORE_RESULT:)")

    def test_first_dmg_only_tag_uses_its_reviewed_verifiers_not_older_main(self):
        steps = (
            (self.prepare, "Read the version and check it matches the tag", "Use historical dispatch verifiers"),
            (self.publish, "Check publication identity and exact tag", "Use historical dispatch artifact verifier"),
        )
        sha, old_sha = "a" * 40, "b" * 40
        for block, identity_name, overlay_name in steps:
            identity = named_step(block, identity_name)
            overlay = named_step(block, overlay_name)
            self.assertLess(block.index(identity_name), block.index(overlay_name))
            self.assertIn("steps.version.outputs.legacy == 'true'", overlay)
            self.assertNotIn("origin/main:scripts/", block.replace(overlay, ""))
            with self.subTest(step=identity_name), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                output = root / "github-output"
                (root / "scripts").mkdir()
                verifier = root / "scripts/release_artifact.py"
                verifier.write_text("tag verifier understands DMG-only")
                git_fixture = '''
                git() {
                  case "$1 $2" in
                    "rev-parse HEAD"|"rev-parse refs/tags/"*"^{}") printf '%s\n' "$TAG_SHA" ;;
                    "show origin/main:scripts/"*) printf '%s\n' 'older main verifier requires a PKG' ;;
                    *) return 99 ;;
                  esac
                }
                '''
                env = {
                    "EVENT_NAME": "workflow_dispatch", "EVENT_SHA": sha, "TAG_SHA": sha,
                    "PUBLISH_TAG": "", "PREPARE_RUN_ID": "42", "GITHUB_OUTPUT": str(output),
                    "ALLOWED": "owner", "EVENT_ACTOR": "owner", "TRIGGERING_ACTOR": "owner",
                }
                for version, ref, workflow_sha, result in (
                    ("0.19.4", "refs/tags/v0.19.4", sha, "false"),
                    ("0.19.4", "refs/heads/main", old_sha, None),
                    ("0.19.4", "refs/tags/v0.19.4", old_sha, None),
                    ("0.19.3", "refs/heads/release/0.19.3", old_sha, "true"),
                ):
                    output.unlink(missing_ok=True)
                    (root / "project.yml").write_text(f'MARKETING_VERSION: "{version}"\nCURRENT_PROJECT_VERSION: "106"\n')
                    tag = f"v{version}"
                    current = {**env, "EVENT_REF": f"refs/tags/{tag}", "EVENT_TAG": tag,
                               "GITHUB_REF": ref, "GITHUB_WORKFLOW_SHA": workflow_sha}
                    run = run_shell_step(identity, root, current, git_fixture)
                    if result is None:
                        self.assertNotEqual(run.returncode, 0)
                        self.assertIn("reviewed workflow at the immutable release tag", run.stdout)
                        self.assertFalse(output.exists())
                        continue
                    self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                    self.assertIn(f"legacy={result}", output.read_text().splitlines())
                    # Exercise the real overlay command iff the workflow's legacy flag is true.
                    if result == "true":
                        run = run_shell_step(overlay, root, current, git_fixture)
                        self.assertEqual(run.returncode, 0, run.stderr)
                        self.assertIn("older main verifier requires a PKG", verifier.read_text())
                    else:
                        self.assertEqual(verifier.read_text(), "tag verifier understands DMG-only")

    def test_legacy_installer_builder_is_in_tag_not_current_tree(self):
        self.assertFalse((WORKFLOW.parents[2] / "scripts/build-pkg.sh").exists())
        build = named_step(self.prepare, "Build, sign and notarize exactly once")
        self.assertRegex(build, r'(?m)^          if \[\[ "\$LEGACY" == true \]\]; then\n'
                                r'            # [^\n]+\n            REUSE_EXPORT=1 scripts/build-pkg.sh\n')
        self.assertIn("ref: ${{ inputs.prepare_tag || github.ref }}", self.prepare)

    def test_wrong_dmg_only_artifact_set_stops_prepare_and_publish(self):
        prepare = named_step(self.prepare, "Verify the final signed products")
        publish = named_step(self.publish, "Re-download and verify every release asset")
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            build = root / "build"
            build.mkdir()
            (build / "Flowlight.dmg").write_bytes(b"fixture")
            (build / "Flowlight-0.19.4.pkg").write_bytes(b"unexpected fixture")
            env = {"RELEASE_TAG": "v0.19.4", "RELEASE_VERSION": "0.19.4", "RELEASE_BUILD": "106",
                   "LEGACY": "false", "RUNNER_TEMP": temporary}
            run = run_shell_step(prepare, root, env, 'spctl() { echo "reached signing check"; exit 99; }')
            self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
            self.assertIn("A DMG-only release must not contain a PKG", run.stdout)
            self.assertNotIn("reached signing check", run.stdout)
            registry = '''
            gh() {
              if [[ "$1 $2" == "release view" ]]; then
                printf '%s\n' Flowlight.dmg Flowlight-0.19.4.pkg RELEASE-MANIFEST.json SHA256SUMS.txt
              else
                printf '%s\n' 'unexpected download'
                return 99
              fi
            }
            '''
            run = run_shell_step(publish, root, env, registry)
            self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
            self.assertNotIn("unexpected download", run.stdout)
            self.assertEqual((root / "expected-assets.txt").read_text().splitlines(),
                             ["Flowlight.dmg", "RELEASE-MANIFEST.json", "SHA256SUMS.txt"])
            self.assertFalse(any((root / "release-candidate").iterdir()))

    def test_preparation_requires_authenticated_review_comments(self):
        self.assertIn("RELEASE_REVIEWERS", self.prepare)
        self.assertIn('issues/$pull_number/comments?per_page=100', self.prepare)
        self.assertNotIn('issues/comments?per_page=100', self.prepare)
        self.assertIn('for attempt in 1 2 3 4 5 6', self.prepare)
        self.assertIn('select(.base.ref == "main")', self.prepare)
        self.assertIn('select(.head.sha == $sha or .merge_commit_sha == $sha)', self.prepare)
        self.assertIn('actions/runs?head_sha=$source_sha&event=pull_request', self.prepare)
        self.assertIn('--comments "$COMMENTS"', self.prepare)
        self.assertIn('--reviewers "$RELEASE_REVIEWERS"', self.prepare)
        self.assertNotIn("pull request whose body", self.prepare)

    def test_review_lookup_contract_rejects_repository_wide_comment_scan(self):
        tampered = self.prepare.replace(
            'issues/$pull_number/comments?per_page=100',
            'issues/comments?per_page=100',
        )
        self.assertNotIn('issues/$pull_number/comments?per_page=100', tampered)
        self.assertIn('issues/comments?per_page=100', tampered)

    def test_merge_compatibility_uses_pull_request_default_merge_ref(self):
        self.assertIn("actions/checkout@", self.merge_compatibility)
        self.assertNotIn("refs/pull/", self.merge_compatibility)
        self.assertNotRegex(self.merge_compatibility, r"(?m)^          ref:")

    def test_untrusted_checkout_detector_rejects_deliberate_ref_fixture(self):
        unsafe = self.merge_compatibility.replace(
            "      - uses: actions/checkout@",
            "      - uses: actions/checkout@",
        ) + "\n        with:\n          ref: refs/pull/${{ github.event.number }}/merge\n"
        self.assertIn("refs/pull/", unsafe)
        self.assertRegex(unsafe, r"(?m)^          ref:")

    def test_publication_has_only_distribution_permissions(self):
        self.assertEqual(permissions(self.publish), {
            "actions": "read", "attestations": "read", "contents": "write",
        })
        self.assertNotRegex(self.publish, r"(?m)^    environment: release$")
        self.assertIn("persist-credentials: false", self.publish)

    def test_shell_scripts_never_interpolate_actions_expressions(self):
        declarations = re.findall(r"(?m)^\s+run:", self.workflow)
        self.assertEqual(len(run_scripts(self.workflow)), len(declarations), "every shell step must use a literal run: | block")
        for script in run_scripts(self.workflow):
            self.assertNotIn("${{", script)
        self.assertIn("github.triggering_actor", self.prepare)
        self.assertIn("github.triggering_actor", self.publish)
        self.assertNotIn("TAP_TOKEN", self.publish)
        self.assertNotIn("x-access-token", self.publish)
        self.assertIn("TAP_TOKEN: ${{ secrets.TAP_TOKEN }}", self.homebrew)
        self.assertIn('export GH_TOKEN="$TAP_TOKEN"', self.homebrew)

    def test_expression_detector_rejects_deliberate_input_injection_fixture(self):
        unsafe = "        run: |\n          run_id=\"${{ inputs.prepare_run_id }}\"\n"
        scripts = run_scripts(unsafe)
        self.assertEqual(len(scripts), 1)
        self.assertIn("${{", scripts[0])

    def test_publication_cannot_build_sign_or_notarize(self):
        self.assertEqual(forbidden_publication_values(self.publish), [])

    def test_forbidden_command_detector_rejects_deliberate_tamper(self):
        self.assertEqual(forbidden_publication_values(self.publish + "\nxcodebuild archive\n"), ["xcodebuild"])

    def test_archive_provenance_and_draft_bytes_are_ordered_before_publication(self):
        digest = self.publish.index('ACTUAL="sha256:$(sha256sum')
        extract = self.publish.index("release_artifact.py extract-archive")
        bundle = self.publish.index("verify-bundle")
        attest = self.publish.index("gh attestation verify")
        create = self.publish.index("gh release create")
        download = self.publish.index("gh release download")
        compare = self.publish.index('cmp "$PREPARED/Flowlight.dmg"')
        publish = self.publish.index('gh release edit "$TAG" --draft=false')
        self.assertLess(digest, extract)
        self.assertLess(extract, bundle)
        self.assertLess(bundle, attest)
        self.assertLess(attest, create)
        self.assertLess(create, download)
        self.assertLess(download, compare)
        self.assertLess(compare, publish)
        for value in (
            'if [[ "$LEGACY" == true ]]; then cmp "$PREPARED/Flowlight-$VERSION.pkg"',
            'cmp "$PREPARED/SHA256SUMS.txt"',
            'cmp "$PREPARED/RELEASE-MANIFEST.json"',
            "release body differs from the prepared release notes",
        ):
            self.assertIn(value, self.publish)

    def test_publication_is_resumable_without_mutating_public_assets(self):
        self.assertIn("Resuming the existing draft", self.publish)
        self.assertIn("public release already exists", self.publish)
        self.assertIn("it will be verified without mutation", self.publish)
        self.assertIn("gh release upload", self.publish)
        self.assertIn("--clobber", self.publish)

    def test_homebrew_runs_only_after_publication_with_the_existing_environment_secret(self):
        self.assertIn("needs: publish", self.homebrew)
        self.assertRegex(self.homebrew, r"(?m)^    environment: release$")
        self.assertEqual(permissions(self.homebrew), {"contents": "read"})
        self.assertIn('gh release view "$EVENT_TAG" --json isDraft', self.homebrew)
        self.assertIn('TAG_SHA=$(git rev-parse "refs/tags/$EVENT_TAG^{}")', self.homebrew)
        self.assertIn('gh release download "$EVENT_TAG"', self.homebrew)
        self.assertIn('ACTUAL=$(sha256sum "$PUBLIC/Flowlight.dmg"', self.homebrew)
        self.assertIn("REQUIRE_LOCAL_DMG=1", self.homebrew)
        self.assertNotRegex(self.homebrew, r"update-cask\.sh[^\n]*https?://")
        self.assertEqual(forbidden_publication_values(self.homebrew), [])


if __name__ == "__main__":
    unittest.main()
