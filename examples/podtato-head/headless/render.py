"""Offline Litmus Core pack. Does not connect to Kubernetes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tarfile

import yaml

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
LOCK = next(a for a in json.loads((ROOT / "dependencies.lock.json").read_text(
    encoding="utf-8"))["artifacts"] if a["id"] == "chaos-charts")
CACHE = Path(os.getenv("PCL_CACHE_DIR") or ROOT / ".work/cache/dependencies")
OUTPUT = ROOT / ".work/headless"
FAULTS = set("""
pod-delete container-kill pod-autoscaler pod-cpu-hog pod-cpu-hog-exec
pod-memory-hog pod-memory-hog-exec disk-fill pod-io-stress pod-network-partition
pod-network-latency pod-network-loss pod-network-corruption pod-network-duplication
pod-network-rate-limit pod-dns-error pod-dns-spoof pod-http-latency
pod-http-status-code pod-http-modify-body pod-http-modify-header pod-http-reset-peer
""".split())


def catalog():
    path = CACHE / "downloads" / LOCK["fileName"]
    with path.open("rb") as stream:
        if hashlib.sha256(stream.read()).hexdigest() != LOCK["sha256"]:
            raise ValueError(f"SHA-256 incorrect: {path}")
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:gz") as archive:
            member = LOCK["archiveRoot"] + "/faults/kubernetes/experiments.yaml"
            return archive.extractfile(member).read().decode("utf-8")


def local_catalog():
    documents = []
    for path in sorted((HERE / "experiments").glob("*.yaml")):
        d = yaml.safe_load(path.read_text(encoding="utf-8"))
        definition = d["spec"]["definition"]
        env = definition["env"]
        if (d["apiVersion"] != "litmuschaos.io/v1alpha1"
                or d["kind"] != "ChaosExperiment"
                or d["metadata"]["namespace"] != "litmus"
                or d["metadata"]["name"] != path.stem or path.stem not in FAULTS
                or len({v["name"] for v in env}) != len(env)
                or not all(isinstance(v["value"], str) for v in env)):
            raise ValueError(f"Invalid experiment: {path}")
        documents.append(d)
    return yaml.safe_dump_all(documents, sort_keys=False)


def build(source, labels, service_account):
    experiments = {}
    for d in yaml.safe_load_all(source.replace("litmuschaos.docker.scarf.sh/", "docker.io/")):
        if not d or d["metadata"]["name"] not in FAULTS:
            continue
        name = d["metadata"]["name"]
        if d["kind"] != "ChaosExperiment" or name in experiments:
            raise ValueError(name)
        d["metadata"]["namespace"] = "litmus"
        d["spec"]["definition"]["labels"].update(labels)
        experiments[name] = d
    if experiments.keys() != FAULTS:
        raise ValueError(FAULTS - experiments.keys())

    engines = {}
    used = set()
    for path in sorted((HERE / "engines").glob("*.yaml")):
        d = yaml.safe_load(path.read_text(encoding="utf-8"))
        s = d["spec"]
        app = s["appinfo"]
        name = path.stem
        if (d["kind"] != "ChaosEngine" or d["metadata"]["name"] != name
                or d["metadata"]["namespace"] != "litmus" or s["engineState"] != "stop"
                or app["appns"] != "podtato-head" or app["appkind"] != "deployment"
                or app["applabel"] not in {"app.kubernetes.io/component=podtato-head-" + c
                    for c in ("hat", "entry", "right-arm", "left-arm", "left-leg", "right-leg")}):
            raise ValueError(f"Unsafe engine: {path}")
        s["chaosServiceAccount"] = service_account
        s["components"]["runner"]["runnerLabels"].update(labels)
        fault, = s["experiments"]
        key = fault["name"]
        used.add(key)
        definition = experiments[key]["spec"]["definition"]
        allowed = {v["name"] for v in definition["env"]}
        env = fault["spec"]["components"]["env"]
        values = {v["name"]: v["value"] for v in env}
        modes = {p["mode"] for p in fault["spec"]["probe"]}
        if (values.keys() - allowed or len(env) != len(values)
                or not all(isinstance(v, str) for v in values.values())
                or not 0 < int(values["TOTAL_CHAOS_DURATION"]) <= 120
                or not {"SOT", "Continuous", "EOT"} <= modes):
            raise ValueError(f"Invalid scenario: {path}")
        engines[name] = d
    if used != FAULTS or len(engines) != 29:
        raise ValueError("Incomplete coverage")
    return experiments, engines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--upstream", action="store_true",
                        help="Use locked upstream defaults instead of the local Podtato-Head files")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--service-account", default="podtato-chaos")
    parser.add_argument("--label", action="append", default=[], metavar="KEY=VALUE")
    args = parser.parse_args()
    labels = dict(item.split("=", 1) for item in args.label)
    for key in labels:
        if key in {"app", "name", "chaosUID"} or key.startswith(("app.kubernetes.io/", "chaos-lab/")):
            parser.error(f"Reserved label: {key}")
    experiments, engines = build(catalog() if args.upstream else local_catalog(), labels, args.service_account)
    if not args.check:
        for folder, documents in [("experiments", experiments), ("engines", engines)]:
            out = OUTPUT / folder
            out.mkdir(parents=True, exist_ok=True)
            for name, doc in documents.items():
                (out / (name + ".yaml")).write_text(
                    yaml.safe_dump(doc, allow_unicode=True, sort_keys=False), encoding="utf-8")
    print(f"{len(experiments)} ChaosExperiments, {len(engines)} stopped ChaosEngines")


if __name__ == "__main__":
    main()
