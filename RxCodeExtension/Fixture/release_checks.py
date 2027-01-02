#!/usr/bin/env python3
"""Exercise the actual release scripts in a disposable directory with no network or credentials."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[2] / "scripts"
ID = "app.rxlab.extensions.flowcycut"
BLOB = b"offline-release-test"
SHA = hashlib.sha256(BLOB).hexdigest()
META = dict(id=ID, version="1.0.0", pluginApi="2.1", sha256=SHA, cdhashes="test")
ENVELOPE = dict(META, keyId="fc-" + "0" * 32)
ROW = dict(ENVELOPE, releaseId="candidate-1", releaseStatus="candidate",
           signatureVerification={"status": "verified"})
REPORT = dict(sha256=SHA, productionVerification=True, installed=True, nativePicker=True,
              attached=True, playable=True, cancelled=True, restart=True, accountChange=True, disconnect=True)


def stub(command):
    scenario = os.environ["TEST_CASE"]
    args = sys.argv[1:]
    if command == "uname":
        print("arm64")
    elif command == "sw_vers":
        print("26.1" if scenario == "wrong-os" else "26.2.1")
    elif command == "codesign":
        assert 'identifier "app.rxlab.flowcy.code"' in args[args.index("-R") + 1]
        if scenario == "wrong-host":
            sys.exit(1)
    elif command == "plutil":
        assert args[1] == "FlowcyCutAcceptanceVersion"
        print("0" if scenario == "old-host" else "1")
    elif command == "Flowcy":
        assert args[0] == "--flowcycut-acceptance"
        marker = Path(os.environ["TMPDIR"]) / "checkpoint"
        if args[1] == "prepare":
            if scenario == "interrupted":
                sys.exit(1)
            marker.write_text(json.dumps(args[2:]))
            return
        assert args[1] == "resume" and json.loads(marker.read_text()) == args[2:]
        if scenario == "stale":
            return
        report = REPORT.copy()
        if scenario in report:
            report[scenario] = False
        if scenario == "changed":
            (Path(args[2]) / "FlowcyCut.zip").write_bytes(b"changed")
        print("FLOWCYCUT_REPORT " + json.dumps(report))
        if scenario == "duplicate":
            print("FLOWCYCUT_REPORT " + json.dumps(report))
    elif command == "curl":
        url = next(arg for arg in args if arg.startswith("https://"))
        operation = os.environ["TEST_OPERATION"]
        if operation == "verify-recovery" or "/api/v1/extensions" in url:
            assert args[0] == "-q" and "-H" not in args and "-d" not in args and "--upload-file" not in args
        promoted = Path("requests").exists() and "/promote" in Path("requests").read_text()
        with open("requests", "a") as stream:
            print(url, file=stream)
        public = dict(ROW, releaseStatus="published")
        if url.endswith("/admin/extensions/releases"):
            if scenario == "retry":
                print(json.dumps(dict(alreadyPublished=True, release=ROW)))
            else:
                print(json.dumps(dict(alreadyPublished=False, releaseId=ROW["releaseId"],
                                      uploadUrl="https://fixture.invalid/upload")))
        elif url == "https://fixture.invalid/upload":
            assert "--upload-file" in args and "-H" in args
            assert all("Authorization" not in arg for arg in args)
        elif url.endswith("/candidate-1/confirm"):
            print(json.dumps(dict(release=public if scenario == "premature" else ROW)))
        elif url.endswith("/candidate-1/promote"):
            assert json.loads(args[args.index("-d") + 1]) == {"sha256": SHA}
            if scenario == "mismatched":
                public["releaseId"] = "other"
            print(json.dumps(dict(release=public)))
        elif "/download?" in url and "-w" in args:
            assert "-L" not in args
            if operation == "candidate":
                assert "/1.0.0/" in url
                print("302" if scenario == "visible" else "404")
                body = {"error": "Extension release not found"}
            else:
                assert "/0.9.9/" in url
                if promoted and scenario == "restored":
                    print("302")
                else:
                    print("404" if scenario == "missing-old" else "410")
                body = {"releaseStatus": "revoked" if scenario == "revoked" else "yanked"}
            Path(args[args.index("-o") + 1]).write_text(json.dumps(body))
        elif "/download?" in url:
            assert "/1.0.0/" in url
            Path(args[args.index("-o") + 1]).write_bytes(b"different" if scenario == "corrupt" else BLOB)
        elif "pluginApi=2." in url:
            visible = "pluginApi=2.1" in url and scenario != "missing"
            rows = [public] if visible or scenario == "legacy" else []
            if operation == "candidate" and scenario != "listed":
                rows = [dict(public, version="0.9.9")]
            if scenario == "old-listed":
                rows.append(dict(public, version="0.9.9"))
            print(json.dumps(dict(extensions=rows)))
        else:
            raise ValueError(url)
    else:
        raise ValueError(command)


class ReleaseChecks(unittest.TestCase):
    def test_checkout_pins(self):
        sdk, motion = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as temp:
            revision = Path(temp) / "RxCodeExtension" / "motion-revision"
            revision.parent.mkdir()
            for ref, runtime in [(sdk, motion), ("", motion), ("main", motion),
                                 (sdk[:-1], motion), (sdk, "main"), (sdk, "")]:
                with self.subTest(sdk=ref, motion=runtime):
                    revision.write_text(runtime + "\n")
                    result = subprocess.run(
                        ["/bin/bash", SCRIPTS / "rxcode-pins.sh"], cwd=temp,
                        env=dict(os.environ, RXCODE_SDK_REVISION=ref), capture_output=True, text=True)
                    if (ref, runtime) == (sdk, motion):
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(result.stdout, f"sdk={sdk}\nmotion={motion}\n")
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertEqual(result.stdout, "")
                        self.assertIn("RXCODE_SDK_REVISION" if ref != sdk else "motion-revision", result.stderr)

    def run_case(self, scenario, operation, success=False):
        with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for name in ["curl", "plutil", "codesign", "uname", "sw_vers"]:
                (root / name).symlink_to(Path(__file__).resolve())
            executable = root / "Test.app" / "Contents" / "MacOS" / "Flowcy"
            executable.parent.mkdir(parents=True)
            executable.symlink_to(Path(__file__).resolve())
            package = root / "package"
            package.mkdir()
            for name in ["scenes.json", "fixture-0.mp3", "fixture-1.mp3"]:
                if scenario != "no-audio" or name != "fixture-1.mp3":
                    (package / name).write_bytes(BLOB)
            (package / "FlowcyCut.zip").write_bytes(BLOB)
            (package / "metadata.json").write_text(json.dumps(META))
            (package / "signature.json").write_text(json.dumps(ENVELOPE))
            if scenario == "stale":
                (package / "acceptance.json").write_text(json.dumps(REPORT))
            output = root / "output"
            env = dict(PATH=temp + os.pathsep + os.environ["PATH"], TEST_CASE=scenario, TMPDIR=temp,
                       TEST_OPERATION=operation,
                       RELEASE_TAG="v1.0.0", FLOWCY_EXTENSION_TOKEN="fixture",
                       CANDIDATE_ID=ROW["releaseId"], GITHUB_OUTPUT=str(output),
                       ACCEPTED_SHA256="wrong" if scenario == "unapproved" else SHA,
                       RXCODE_RELEASE_APP=str(root / "Test.app"))
            if operation == "accept":
                cmd = [SCRIPTS / "rxcode-accept.sh", package]
            else:
                cmd = [SCRIPTS / "rxcode-publish.sh", package, operation]
                if operation in ["verify-recovery", "promote"] and scenario != "no-report":
                    report = dict(REPORT, sha256="wrong" if scenario == "wrong-archive" else SHA)
                    (package / "acceptance.json").write_text(json.dumps(report))
                if operation == "promote" and scenario in ["fix", "missing-old", "restored"]:
                    env["FLOWCYCUT_WITHDRAWN_VERSION"] = "0.9.9"
                if operation == "verify-recovery":
                    del env["FLOWCY_EXTENSION_TOKEN"]
                    cmd.append({"same": "1.0.0", "downgrade": "1.0.1"}.get(scenario, "0.9.9"))
            result = subprocess.run(cmd, env=env, cwd=root, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode == 0, success, result.stderr)
            if not success:
                self.assertFalse(output.exists())
            if operation == "accept" and success:
                self.assertEqual(output.read_text().strip(), "digest=" + SHA)
            if operation == "candidate" and success:
                self.assertEqual(output.read_text().strip(), "release=candidate-1")
                self.assertEqual(len((package / "requests").read_text().splitlines()), 3 if scenario == "retry" else 5)
            if operation == "verify-recovery" and success:
                self.assertFalse(output.exists())
                self.assertEqual(len((package / "requests").read_text().splitlines()), 5)
            if scenario in ["unapproved", "no-report", "wrong-archive"]:
                self.assertFalse((package / "requests").exists())
            if scenario == "missing-old" and operation == "promote":
                self.assertNotIn("/promote", (package / "requests").read_text())
            if scenario == "fix":
                self.assertEqual((package / "requests").read_text().count("/0.9.9/download"), 2)

    def test_candidate(self):
        self.run_case("upload", "candidate", True)
        self.run_case("retry", "candidate", True)
        self.run_case("premature", "candidate")
        self.run_case("listed", "candidate")
        self.run_case("visible", "candidate")

    def test_acceptance(self):
        self.run_case("complete", "accept", True)
        for scenario in [*REPORT, "wrong-os", "wrong-host", "old-host", "stale", "changed", "interrupted", "duplicate", "no-audio"]:
            self.run_case(scenario, "accept")

    def test_promotion(self):
        self.run_case("complete", "promote", True)
        self.run_case("fix", "promote", True)
        for scenario in ["unapproved", "no-report", "wrong-archive", "mismatched", "corrupt",
                         "missing", "legacy", "missing-old", "restored"]:
            self.run_case(scenario, "promote")

    def test_recovery(self):
        self.run_case("complete", "verify-recovery", True)
        for scenario in ["same", "downgrade", "wrong-archive", "missing-old", "revoked",
                         "old-listed", "corrupt", "missing", "legacy"]:
            self.run_case(scenario, "verify-recovery")


if __name__ == "__main__":
    if Path(sys.argv[0]).name == "release_checks.py":
        unittest.main()
    else:
        stub(Path(sys.argv[0]).name)
