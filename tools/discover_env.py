#!/usr/bin/env python3
"""Découverte des paramètres RÉELS de l'environnement -> apps/podtato-head/chaos/environment.yaml (généré, commité).

Sources (aucune supposition sur les noms) :
  1. rendu Helm du chart vendorisé Podtato-head, pour CHAQUE profil (fragile, résilient) :
     Deployments, conteneurs, ports, labels de sélection, Services, limites de ressources ;
  2. cluster chaos-lab (kubeconfig dédié .kube/config, contexte chaos-lab) :
     nœuds et rôles, runtime de conteneurs, IP du DNS du cluster, cohérence rendu/déployé.

Le générateur tools/gen_podtato_chaos.py ne lit QUE ce fichier : toute expérience est donc paramétrée
à partir de faits vérifiés. Le publisher revérifie ces faits dans le cluster avant chaque publication.

Usage : python tools/discover_env.py            (cluster joignable requis)
"""
import json, os, subprocess, sys
import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTANCE = os.environ.get("PCL_INSTANCE", "pcl")
OUT = os.path.join(ROOT, "examples/podtato-head/chaos/environment.yaml")
KUBE = ["kubectl", "--kubeconfig", os.path.join(ROOT, f".work/instances/{INSTANCE}/kubeconfig"), "--context", INSTANCE]
APP_NS, CHAOS_NS, RELEASE = "podtato-head", "litmus", "podtato-head"
CHART = os.path.join(ROOT, ".work/cache/dependencies/extracted/podtato-head-0.2.7/podtato-head")
PROFILES = ("fragile", "resilient")
# Chemin du socket CRI par runtime : valeur par défaut de chaque runtime, vérifiée sur les nœuds minikube
# (/etc/containerd/config.toml : [grpc] address = "/run/containerd/containerd.sock").
SOCKETS = {"containerd": "/run/containerd/containerd.sock", "cri-o": "/run/crio/crio.sock", "docker": "/run/docker.sock"}


def run(cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True, encoding="utf-8").stdout


def kget(*args):
    return json.loads(run(KUBE + list(args) + ["-o", "json"]))


def render(profile):
    out = run(["helm", "template", RELEASE, CHART, "-n", APP_NS,
               "-f", os.path.join(ROOT, "examples/podtato-head/values/common.yaml"),
               "-f", os.path.join(ROOT, f"examples/podtato-head/profiles/{profile}.yaml")])
    return [d for d in yaml.safe_load_all(out) if d]


def components(docs, profile):
    svcs = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Service"}
    comps = {}
    for d in docs:
        if d["kind"] != "Deployment":
            continue
        sel = d["spec"]["selector"]["matchLabels"]
        comp = sel["app.kubernetes.io/component"].removeprefix(f"{RELEASE}-")
        c = d["spec"]["template"]["spec"]["containers"][0]
        port = next(p for p in c.get("ports", []) if p.get("name") == "http")
        svc = next(s for s in svcs.values() if all(s["spec"].get("selector", {}).get(k) == v for k, v in sel.items()))
        comps[comp] = {
            "deployment": d["metadata"]["name"], "kind": "deployment", "container": c["name"],
            "selector": ",".join(f"{k}={v}" for k, v in sorted(sel.items())),
            "targetLabel": f"app.kubernetes.io/component={sel['app.kubernetes.io/component']}",
            "containerPort": port["containerPort"], "service": svc["metadata"]["name"],
            "servicePort": svc["spec"]["ports"][0]["port"],
            "replicas": {profile: d["spec"].get("replicas", 1)},
            "limits": {profile: (c.get("resources") or {}).get("limits") or {}},
        }
    return comps


def main():
    merged = {}
    for p in PROFILES:
        for name, c in components(render(p), p).items():
            if name not in merged:
                merged[name] = c
            else:
                merged[name]["replicas"].update(c["replicas"])
                merged[name]["limits"].update(c["limits"])
    # --- cohérence rendu Helm / ressources déployées (labels et conteneurs réels)
    live = {d["metadata"]["name"]: d for d in kget("-n", APP_NS, "get", "deployments")["items"]}
    for name, c in merged.items():
        d = live.get(c["deployment"])
        if not d:
            sys.exit(f"ERREUR : Deployment {c['deployment']} rendu par Helm mais absent du cluster")
        live_sel = ",".join(f"{k}={v}" for k, v in sorted(d["spec"]["selector"]["matchLabels"].items()))
        live_ctr = d["spec"]["template"]["spec"]["containers"][0]["name"]
        if live_sel != c["selector"] or live_ctr != c["container"]:
            sys.exit(f"ERREUR : {name} diffère entre rendu Helm et cluster ({live_sel}/{live_ctr})")
    active = next((p for p in PROFILES
                   if all(live[c["deployment"]]["spec"]["replicas"] == c["replicas"][p] for c in merged.values())), "inconnu")
    # --- nœuds, runtime, DNS
    nodes = []
    for n in kget("get", "nodes")["items"]:
        labels = n["metadata"]["labels"]
        cp = "node-role.kubernetes.io/control-plane" in labels
        nodes.append({"name": n["metadata"]["name"], "role": "control-plane" if cp else "worker",
                      "cpu": n["status"]["allocatable"]["cpu"], "memory": n["status"]["allocatable"]["memory"],
                      "runtime": n["status"]["nodeInfo"]["containerRuntimeVersion"]})
    runtimes = {n["runtime"].split(":")[0] for n in nodes}
    if len(runtimes) != 1:
        sys.exit(f"ERREUR : runtimes hétérogènes {runtimes}")
    runtime = runtimes.pop()
    workers = sorted(n["name"] for n in nodes if n["role"] == "worker")
    dns_ip = kget("-n", "kube-system", "get", "service", "kube-dns")["spec"]["clusterIP"]
    env = {
        "generatedBy": "tools/discover_env.py",
        "application": {
            "namespace": APP_NS, "release": RELEASE, "activeProfileAtDiscovery": active,
            "appSelector": "app.kubernetes.io/name=podtato-head",
            "entryURL": f"http://{merged['entry']['service']}.{APP_NS}.svc.cluster.local:{merged['entry']['servicePort']}/",
            "partPath": "parts/{c}/{c}.svg",
            "components": dict(sorted(merged.items())),
        },
        "cluster": {
            "chaosNamespace": CHAOS_NS,
            "containerRuntime": runtime, "socketPath": SOCKETS[runtime],
            "dnsServiceIP": dns_ip,
            "topology": "multinode" if workers else "single-node",
            "workers": workers,
            # nœud cible des expériences d'infrastructure : le dernier worker (jamais le control-plane)
            "targetWorker": workers[-1] if workers else None,
            "nodes": nodes,
        },
    }
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write("# GÉNÉRÉ par tools/discover_env.py (rendu Helm + cluster) - ne pas modifier à la main.\n")
        yaml.safe_dump(env, f, sort_keys=False, allow_unicode=True, width=200)
    print(f"{len(merged)} composants, {len(workers)} worker(s), runtime={runtime}, DNS={dns_ip}, profil actif={active}")


if __name__ == "__main__":
    main()
