"""Offline Helm regression tests. No real cluster credentials are used."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

import yaml

HERE = Path(__file__).resolve().parent
SCENARIOS = sorted((HERE / "engines").glob("ce-*.yaml"))
LABEL_ONLY = {"pod-autoscaler", "pod-network-partition"}


def render(*args, error=None):
    cmd = ["helm", "template", "demo", ".", "-n", "litmus", *args]
    p = subprocess.run(cmd, cwd=HERE, capture_output=True, text=True, timeout=20)
    if error:
        if not p.returncode or error not in p.stderr:
            raise AssertionError(p.stderr or "Expected rendering failure")
        return
    if p.returncode:
        raise AssertionError(p.stderr)
    return {d["kind"]: d for d in yaml.safe_load_all(p.stdout) if d}


def variables(pair):
    fault = pair["ChaosEngine"]["spec"]["experiments"][0]
    return {v["name"]: v["value"] for v in fault["spec"]["components"]["env"]}


class FakeAPI(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in ("/api/v1", "/apis/discovery.k8s.io/v1"):
            name, kind = ("pods", "Pod") if path == "/api/v1" else ("endpointslices", "EndpointSlice")
            value = dict(kind="APIResourceList", groupVersion=path.split("/", 2)[2],
                         resources=[dict(name=name, kind=kind, namespaced=True, verbs=["get", "list"])])
        elif path == "/apis/discovery.k8s.io/v1/namespaces/podtato-head/endpointslices":
            def group(service, endpoints):
                return {"metadata": {"labels": {"kubernetes.io/service-name": service}},
                        "endpoints": endpoints}

            def pod(name, **status):
                return {"targetRef": {"kind": "Pod", "name": name}, "conditions": status}

            name = self.server.component
            value = dict(kind="EndpointSliceList", apiVersion="discovery.k8s.io/v1", items=[
                group("other", [pod("a", ready=True)]),
                group(name, [pod("b", ready=False), pod("c", ready=True, terminating=True),
                             pod("d"), pod("z", ready=True)]),
                group(name, [pod("chosen", ready=True), pod("chosen", ready=True)])])
        elif path == "/api/v1/namespaces/podtato-head/pods/chosen":
            value = dict(kind="Pod", apiVersion="v1", metadata=dict(name="chosen",
                         labels={"app.kubernetes.io/component": self.server.component}))
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(value).encode())


class HelmTests(unittest.TestCase):
    def test_label_parity(self):
        self.assertEqual(len(SCENARIOS), 29)
        for path in SCENARIOS:
            with self.subTest(scenario=path.stem):
                pair = render("--set", "scenario=" + path.stem)
                src = yaml.safe_load(path.read_text(encoding="utf-8"))
                self.assertEqual(pair["ChaosEngine"], src)
                fault = src["spec"]["experiments"][0]["name"]
                definition = HERE / "experiments" / (fault + ".yaml")
                self.assertEqual(pair["ChaosExperiment"], yaml.safe_load(definition.read_text(encoding="utf-8")))

    def test_named_pods(self):
        with HTTPServer(("127.0.0.1", 0), FakeAPI) as api, tempfile.TemporaryDirectory() as tmp:
            thread = threading.Thread(target=api.serve_forever, daemon=True)
            thread.start()
            config = Path(tmp) / "kubeconfig"
            config.write_text(json.dumps({
                "kind": "Config", "apiVersion": "v1",
                "clusters": [{"name": "fake", "cluster": {"server": "http://127.0.0.1:%s" % api.server_port}}],
                "contexts": [{"name": "mock", "context": {"cluster": "fake", "user": "mock"}}],
                "users": [{"name": "mock", "user": {}}], "current-context": "mock"}), encoding="utf-8")
            config.chmod(0o600)
            live = ["--dry-run=server", "--kubeconfig", str(config), "--kube-context", "mock"]
            try:
                for path in SCENARIOS:
                    with self.subTest(scenario=path.stem):
                        src = yaml.safe_load(path.read_text(encoding="utf-8"))["spec"]
                        api.component = src["appinfo"]["applabel"].split("=")[1]
                        args = ["--set", "scenario=" + path.stem]
                        if src["experiments"][0]["name"] in LABEL_ONLY:
                            for mode in ["explicit", "service"]:
                                render(*args, "--set", "target.mode=" + mode, error="exige target.mode=label")
                            continue
                        named = render(*args, "--set", "target.mode=explicit", "--set-json",
                                       'target.pods=["one","two","one"]')
                        self.assertEqual(variables(named)["TARGET_PODS"], "one,two")
                        service = render(*args, *live, "-f", "scenarios/service.yaml")
                        self.assertEqual(variables(service)["TARGET_PODS"], "chosen")
                render(*live, "-f", "scenarios/service.yaml", "--set", "target.service=unknown",
                       error="Aucun pod Ready")
                api.component = "podtato-head-entry"
                render(*live, "-f", "scenarios/service.yaml", "--set", "target.service=" + api.component,
                       error="ne correspond pas")
            finally:
                api.shutdown()
                thread.join()

    def test_labels(self):
        pair = render("-f", "scenarios/labels.yaml", "-f", "scenarios/label.yaml", "--set", "runnerLabels.team=ops")
        engine = pair["ChaosEngine"]
        self.assertEqual(engine["metadata"]["labels"]["team"], "sre")
        self.assertEqual(engine["spec"]["components"]["runner"]["runnerLabels"]["team"], "ops")
        self.assertEqual(pair["ChaosExperiment"]["spec"]["definition"]["labels"]["workload-type"], "experiment")
        self.assertEqual(list(render("--set", "experiment.create=false")), ["ChaosEngine"])

    def test_rejections(self):
        for value, error in [("target.mode=explicit", "target.pods vide"),
                             ("target.mode=service", "Aucun pod Ready"),
                             ("target.mode=other", "target.mode doit"),
                             ("engine.env.TARGET_PODS=x", "Utiliser target.mode"),
                             ("experiment.defaults.TARGET_PODS=x", "Utiliser target.mode"),
                             ("engine.env.TOTAL_CHAOS_DURATION=121", "Durée hors limites"),
                             ("runnerLabels.chaosUID=x", "réservé"),
                             ("scenario=ce-99-unknown", "inconnu")]:
            with self.subTest(value=value):
                render("--set", value, error=error)


if __name__ == "__main__":
    unittest.main()
