import importlib.util
import io
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("safety", Path(__file__).with_name("release-safety.py"))
safety = importlib.util.module_from_spec(spec)
spec.loader.exec_module(safety)


def release(tag, **flags):
    return dict(tag_name=tag, draft=False, prerelease=False, **flags)


class ReleaseSafetyTests(unittest.TestCase):
    def test_predecessor_is_highest_lower_stable_version_across_pages(self):
        first = [release("v9.0.0")] * 99 + [release("v1.2.0")]
        second = [release("v1.9.0"), release("v2.0.0"), release("other"),
                  dict(tag_name="v1.99.0", draft=True, prerelease=False),
                  dict(tag_name="v1.98.0", draft=False, prerelease=True)]
        with patch.object(safety, "run", side_effect=[json.dumps(first), json.dumps(second)]) as run:
            self.assertEqual(safety.previous_release("example/project", "2.0.0"), "v1.9.0")
            self.assertIn("page=2", run.call_args.args[-1])

    def test_pagination_without_eligible_first_page(self):
        with patch.object(safety, "run", side_effect=[json.dumps([release("v9.0.0")] * 100), json.dumps([release("v1.0.0")])]):
            self.assertEqual(safety.previous_release("example/project", "2.0.0"), "v1.0.0")

    def test_no_predecessor(self):
        with patch.object(safety, "run", return_value=json.dumps([release("v2.0.0")])):
            self.assertEqual(safety.previous_release("example/project", "1.0.0"), "")

    def publish(self, versions, failures=0, current_sha="old"):
        calls = []
        tips = iter(versions)
        def run(*args, **kwargs):
            nonlocal failures
            calls.append(args)
            if args[1] == "show":
                tip = next(tips)
                if tip is None:
                    raise subprocess.CalledProcessError(128, args)
                return f"version \"{tip}\"\nsha256 \"{current_sha}\"\n"
            if args[1] == "push" and failures:
                failures -= 1
                raise subprocess.CalledProcessError(1, args)
            return ""
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "Casks").mkdir()
            candidate = Path(directory, "candidate.rb")
            candidate.write_text("version \"2.0.0\"\nsha256 \"new\"\n")
            with patch.object(safety, "run", side_effect=run):
                result = safety.push_cask(directory, candidate, "2.0.0")
        return result, calls

    def test_older_candidate_never_commits_and_names_versions(self):
        with patch("sys.stdout", new_callable=io.StringIO) as output:
            result, calls = self.publish(["3.0.0"])
        self.assertFalse(result)
        self.assertFalse(any(call[1] == "commit" for call in calls))
        self.assertIn("3.0.0", output.getvalue())
        self.assertIn("2.0.0", output.getvalue())

    def test_same_version_different_sha_publishes(self):
        result, calls = self.publish(["2.0.0"])
        self.assertTrue(result)
        self.assertTrue(any(call[1] == "push" for call in calls))

    def test_same_version_identical_payload_never_commits(self):
        result, calls = self.publish(["2.0.0"], current_sha="new")
        self.assertFalse(result)
        self.assertFalse(any(call[1] == "commit" for call in calls))

    def test_missing_current_cask_has_clear_error(self):
        with self.assertRaisesRegex(RuntimeError, "Cannot read.*Casks/spotmoji.rb.*origin/main"):
            self.publish([None])

    def test_concurrent_newer_publisher_prevents_downgrade_on_retry(self):
        result, calls = self.publish(["1.0.0", "3.0.0"], failures=1)
        self.assertFalse(result)
        self.assertEqual(sum(call[1] == "push" for call in calls), 1)
        self.assertEqual(sum(call[1] == "fetch" for call in calls), 2)

    def test_push_failures_are_bounded(self):
        with self.assertRaises(RuntimeError):
            self.publish(["1.0.0"] * 3, failures=3)

    def test_retry_after_unrelated_change_still_publishes(self):
        result, calls = self.publish(["1.0.0", "1.5.0"], failures=1)
        self.assertTrue(result)
        self.assertEqual(sum(call[1] == "push" for call in calls), 2)


if __name__ == "__main__":
    unittest.main()
