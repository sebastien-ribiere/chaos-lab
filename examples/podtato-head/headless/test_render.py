"""Run from this directory without a cluster or download."""
import unittest
from unittest.mock import patch
from pathlib import Path

import yaml
import render


class PackTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = render.local_catalog()

    def test_complete(self):
        experiments, engines = render.build(self.src, {"team": "sre"}, "existing-sa")
        self.assertEqual((len(experiments), len(engines)), (22, 29))
        for name, d in experiments.items():
            self.assertFalse(name.startswith(("node-", "kubelet-", "docker-")))
            self.assertEqual(d["spec"]["definition"]["labels"]["team"], "sre")
            self.assertNotIn("scarf.sh/", str(d))
        for d in engines.values():
            s = d["spec"]
            self.assertEqual(s["engineState"], "stop")
            self.assertEqual(s["components"]["runner"]["runnerLabels"]["team"], "sre")
            self.assertEqual(s["chaosServiceAccount"], "existing-sa")
        for i, key, expected in [(4, "PODS_AFFECTED_PERC", "100"), (11, "REPLICA_COUNT", "1"),
                                 (12, "REPLICA_COUNT", "4"), (17, "STATUS_CODE", "503")]:
            scenario = sorted(engines)[i - 1]
            exp = engines[scenario]["spec"]["experiments"][0]
            self.assertIn({"name": key, "value": expected}, exp["spec"]["components"]["env"])

    def test_custom_defaults(self):
        docs = list(yaml.safe_load_all(self.src))
        fault = next(d for d in docs if d["metadata"]["name"] == "pod-delete")
        definition = fault["spec"]["definition"]
        definition["image"] = "registry.example.org/litmus/runner:test"
        definition["labels"]["team"] = "lab"
        experiments, engines = render.build(yaml.safe_dump_all(docs), {}, "existing-sa")
        self.assertEqual(experiments["pod-delete"]["spec"]["definition"], definition)
        self.assertEqual(sum(d["spec"]["experiments"][0]["name"] == "pod-delete"
                             for d in engines.values()), 7)
        docs.remove(fault)
        with self.assertRaises(ValueError):
            render.build(yaml.safe_dump_all(docs), {}, "existing-sa")

    def test_checksum(self):
        with patch.object(Path, "open", unittest.mock.mock_open(read_data=b"bad")), \
                self.assertRaisesRegex(ValueError, "SHA-256"):
            render.catalog()

    def test_unsafe(self):
        original = Path.read_text
        for field in ("active", "broad"):
            def modified(path, **kw):
                d = yaml.safe_load(original(path, **kw))
                if field == "active":
                    d["spec"]["engineState"] = "active"
                else:
                    d["spec"]["appinfo"]["applabel"] = "app.kubernetes.io/name=podtato-head"
                return yaml.safe_dump(d)
            with patch.object(Path, "read_text", modified), self.assertRaisesRegex(ValueError, "Unsafe"):
                render.build(self.src, {}, "sa")


if __name__ == "__main__":
    unittest.main()
