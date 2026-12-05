"""Exercise notification retirement without AWS access (Linux/WSL)."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


@unittest.skipIf(os.name == "nt", "Run shell integration tests under Linux/WSL")
class NotificationCleanupTests(unittest.TestCase):
    def run_helper(self, configuration, mode=None, fail_read=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("remove-s3-fargate-dispatch.sh", "load-aws-env.sh"):
                (root / name).write_text((ROOT / "dev_setup" / name).read_text())
            (root / "input.json").write_text(json.dumps(configuration) if configuration is not None else "")
            aws = root / "aws"
            aws.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
root = pathlib.Path(os.environ["FAKE_ROOT"])
assert not os.environ.get("AWS_PROFILE"), "Ambient CI credentials must be preserved"
with (root / "calls").open("a") as log:
    log.write(sys.argv[2] + "\\n")
if sys.argv[2] == "get-bucket-notification-configuration":
    if os.environ.get("FAIL_READ"):
        sys.exit(1)
    print((root / "input.json").read_text())
elif sys.argv[2] == "put-bucket-notification-configuration":
    argument = sys.argv[sys.argv.index("--notification-configuration") + 1]
    (root / "written.json").write_text(pathlib.Path(argument.removeprefix("file://")).read_text())
else:
    sys.exit(2)
''')
            aws.chmod(0o755)
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                       FAKE_ROOT=str(root), AWS_ENV_FILE=str(root / "missing.env"),
                       AWS_ACCESS_KEY_ID="fake-test-only", AWS_PROFILE="must-be-cleared",
                       S3_BUCKET_NAME="test-bucket", FAIL_READ="1" if fail_read else "")
            result = subprocess.run(["bash", str(root / "remove-s3-fargate-dispatch.sh"),
                                     *([mode] if mode else [])], env=env, capture_output=True, text=True)
            calls = (root / "calls").read_text().splitlines()
            written = root / "written.json"
            return result, calls, json.loads(written.read_text()) if written.exists() else None

    def test_default_fails_closed_without_writing_when_legacy_present(self):
        result, calls, written = self.run_helper({"QueueConfigurations": [{"Id": "mopa-raster-fargate-dispatch"}]})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("administrator SSO", result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertIsNone(written)

    def test_apply_preserves_all_other_notification_types(self):
        keep = {"Id": "another-queue"}
        config = {"QueueConfigurations": [{"Id": "mopa-raster-fargate-dispatch"}, keep],
                  "TopicConfigurations": [{"Id": "topic"}],
                  "LambdaFunctionConfigurations": [{"Id": "lambda"}], "EventBridgeConfiguration": {}}
        result, calls, written = self.run_helper(config, "--apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 2)
        self.assertEqual(written, {**config, "QueueConfigurations": [keep]})

    def test_apply_removes_empty_queue_collection(self):
        result, _, written = self.run_helper({"QueueConfigurations": [{"Id": "mopa-raster-fargate-dispatch"}]}, "--apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(written, {})

    def test_check_and_repeated_apply_do_not_write_when_absent(self):
        for mode in ("--check", "--apply"):
            result, calls, written = self.run_helper({"EventBridgeConfiguration": {}}, mode)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(calls), 1)
            self.assertIsNone(written)

    def test_read_failure_never_writes(self):
        result, calls, written = self.run_helper({}, "--apply", fail_read=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertIsNone(written)

    def test_successful_empty_cli_response_means_no_notifications(self):
        for mode in ("--check", "--apply"):
            result, calls, written = self.run_helper(None, mode)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(calls), 1)
            self.assertIsNone(written)


if __name__ == "__main__":
    unittest.main()
