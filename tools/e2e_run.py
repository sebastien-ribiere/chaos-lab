#!/usr/bin/env python3
"""Exécution de bout en bout d'une expérience publiée dans ChaosCenter, avec collecte de PREUVES.

Déclenche l'expérience exactement comme le bouton « Run » de ChaosCenter (mutation runChaosExperiment, aucun
paramètre modifié), suit le Workflow et les ChaosResult, mesure la disponibilité vue par le générateur de trafic
(loadgen), vérifie le nettoyage, puis écrit reports/evidence/<profil>-<expérience>-<horodatage>.json
(consommé par tools/record_validation.py -> reports/validation.json -> inventaire).

Prérequis : port-forward du portail ChaosCenter (`lab.ps1 portal -Instance <id> [-PortOffset <n>]`) ;
magasin local .work/instances/<id>/secrets/litmus.secrets.json.
Usage : python tools/e2e_run.py <experimentID> [--base http://127.0.0.1:<port>] [--timeout 900] [--out-dir <dir>]
Le port par défaut suit lab.config.json (Ports.Litmus) + PCL_LITMUS_PORT / PCL_PORT_OFFSET, comme lab.ps1.
La preuve est écrite dans .work/instances/<id>/reports/evidence/ (non suivi) avec l'empreinte exacte des sources ;
sa promotion vers reports/evidence/ (suivi) reste une action humaine explicite.
AVERTISSEMENT : réalise une INJECTION RÉELLE. Ne pas lancer d'expérience nœud sans confirmation explicite.
"""
import argparse, hashlib, json, os, subprocess, sys, time, urllib.request
from datetime import datetime, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTANCE = os.environ.get("PCL_INSTANCE", "pcl")
KUBE = ["kubectl", "--kubeconfig", os.path.join(ROOT, f".work/instances/{INSTANCE}/kubeconfig"), "--context", INSTANCE]
NS, APP_NS = "litmus", "podtato-head"
REF = "http://litmus-frontend-service.litmus.svc.cluster.local:9091/"


def default_litmus_port():
    """Même résolution que lab.ps1 : lab.config.json, puis PCL_LITMUS_PORT, puis PCL_PORT_OFFSET."""
    port = 9091
    cfg = os.path.join(ROOT, "lab.config.json")
    if os.path.exists(cfg):
        port = int(json.load(open(cfg, encoding="utf-8-sig")).get("Ports", {}).get("Litmus", port))
    if os.environ.get("PCL_LITMUS_PORT"):
        port = int(os.environ["PCL_LITMUS_PORT"])
    return port + int(os.environ.get("PCL_PORT_OFFSET", "0") or 0)


def git_src(*a):
    env = {k_: v for k_, v in os.environ.items() if not k_.upper().startswith("GIT_")}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    return subprocess.run(["git", "-C", ROOT] + list(a), capture_output=True, env=env).stdout


def source_fingerprint():
    """head + SHA-256(git status --porcelain=v1 -uall) + manifeste canonique (même format que Get-SourceFingerprint)."""
    head = git_src("rev-parse", "--verify", "HEAD").decode().strip() or "no-head"
    status = git_src("status", "--porcelain=v1", "-uall")
    paths = sorted({p for p in git_src("ls-files", "-co", "--exclude-standard", "-z").decode("utf-8").split("\x00") if p})
    lines = []
    for p in paths:
        f = os.path.join(ROOT, p)
        if os.path.isfile(f):
            lines.append(f"{hashlib.sha256(open(f, 'rb').read()).hexdigest()}  {p}\n")
    return {"head": head, "statusSha256": hashlib.sha256(status).hexdigest(),
            "manifestSha256": hashlib.sha256("".join(lines).encode("utf-8")).hexdigest(), "fileCount": len(lines)}


def environment_description():
    nodes = kj("get", "nodes").get("items", [])
    info = [n.get("status", {}).get("nodeInfo", {}) for n in nodes]
    return {"instance": INSTANCE, "nodes": len(nodes),
            "kubeletVersions": sorted({i.get("kubeletVersion") for i in info}),
            "containerRuntimes": sorted({i.get("containerRuntimeVersion") for i in info}),
            "host": sys.platform}


def k(*a):
    return subprocess.run(KUBE + list(a), capture_output=True, text=True, encoding="utf-8").stdout


def kj(*a):
    out = k(*a, "-o", "json")
    return json.loads(out) if out.strip() else {"items": []}


def post(base, path, body, tok=None):
    h = {"Content-Type": "application/json", "Referer": REF}
    if tok:
        h["Authorization"] = "Bearer " + tok
    return json.load(urllib.request.urlopen(urllib.request.Request(base + path, json.dumps(body).encode(), h), timeout=60))


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("experiment")
    ap.add_argument("--base", default=f"http://127.0.0.1:{default_litmus_port()}")
    ap.add_argument("--out-dir", default=os.path.join(ROOT, ".work", "instances", INSTANCE, "reports", "evidence"))
    ap.add_argument("--timeout", type=int, default=900)
    a = ap.parse_args()
    if "-worker" in a.experiment or "node-" in a.experiment:
        sys.exit("Expérience NŒUD : non lancée par cet outil (confirmation explicite requise, AGENTS.md).")
    pw = json.load(open(os.path.join(ROOT, f".work/instances/{INSTANCE}/secrets/litmus.secrets.json"), encoding="utf-8-sig"))["litmus-lab-credentials"]["LITMUS_PASSWORD"]
    tok = post(a.base, "/auth/login", {"username": "admin", "password": pw})["accessToken"]
    gql = lambda q, **v: post(a.base, "/api/query", {"query": q, "variables": v}, tok)
    pid = k("-n", NS, "get", "cm", "litmus-chaos-lab-ids", "-o", "jsonpath={.data.PROJECT_ID}")
    replicas = {d["metadata"]["name"]: d["spec"]["replicas"] for d in kj("-n", APP_NS, "get", "deploy", "-l", "app.kubernetes.io/name=podtato-head")["items"]}
    profile = "resilient" if min(replicas.values()) >= 2 else "fragile"
    eid = a.experiment.removeprefix("podtato-")

    fingerprint = source_fingerprint()
    start = datetime.now(timezone.utc)
    r = gql("mutation($e:String!,$p:ID!){runChaosExperiment(experimentID:$e,projectID:$p){notifyID}}", e=a.experiment, p=pid)
    if r.get("errors"):
        sys.exit(f"runChaosExperiment : {r['errors']}")
    print(f"[{start:%H:%M:%S}] {a.experiment} déclenchée (notifyID {r['data']['runChaosExperiment']['notifyID']}), profil {profile}")

    wf, timeline, seen_runtime = None, [], set()
    deadline = time.time() + a.timeout
    while time.time() < deadline:
        items = [w for w in kj("-n", NS, "get", "workflows.argoproj.io", "-l", f"subject={APP_NS}_{eid}")["items"]
                 if ts(w["metadata"]["creationTimestamp"]) >= start.replace(microsecond=0)]
        wf = items[-1] if items else None
        for p in kj("-n", NS, "get", "pods")["items"]:
            n = p["metadata"]["name"]
            if any(s in n for s in ("runner", "helper", eid)) and n not in seen_runtime:
                seen_runtime.add(n)
                timeline.append(f"{datetime.now(timezone.utc):%H:%M:%S} pod d'exécution apparu : {n}")
        phase = (wf or {}).get("status", {}).get("phase")
        if phase in ("Succeeded", "Failed", "Error"):
            break
        time.sleep(5)
    end = datetime.now(timezone.utc)
    print(f"[{end:%H:%M:%S}] workflow {(wf or {}).get('metadata', {}).get('name')} : {phase}")

    results = []
    for c in kj("-n", NS, "get", "chaosresults.litmuschaos.io")["items"]:
        if ts(c["metadata"]["creationTimestamp"]) < start.replace(microsecond=0) and \
           ts(c["metadata"].get("managedFields", [{}])[-1].get("time", c["metadata"]["creationTimestamp"])) < start:
            continue
        st = c.get("status", {})
        results.append({"name": c["metadata"]["name"], "fault": c["spec"]["experiment"],
                        "phase": st.get("experimentStatus", {}).get("phase"), "verdict": st.get("experimentStatus", {}).get("verdict"),
                        "probeSuccessPercentage": st.get("experimentStatus", {}).get("probeSuccessPercentage"),
                        "failStep": st.get("experimentStatus", {}).get("failStep"),
                        "probes": [{"name": p.get("name"), "mode": p.get("mode"), "status": p.get("status")} for p in st.get("probeStatuses", [])]})
    # ChaosCenter : statut du run et score de résilience
    time.sleep(10)
    runs = gql("query($p:ID!,$e:[ID]){listExperimentRun(projectID:$p,request:{experimentIDs:$e,pagination:{page:0,limit:5}}){experimentRuns{experimentRunID phase resiliencyScore updatedAt}}}",
               p=pid, e=[a.experiment])
    run = ((runs.get("data") or {}).get("listExperimentRun") or {}).get("experimentRuns", [{}])
    run = run[0] if run else {}
    # disponibilité vue par le générateur de trafic pendant la fenêtre d'exécution
    since = int((datetime.now(timezone.utc) - start).total_seconds()) + 5
    codes = {}
    for line in k("-n", APP_NS, "logs", "deploy/loadgen", f"--since={since}s").splitlines():
        if "code=" in line:
            c = line.split("code=")[1].split()[0]
            codes[c] = codes.get(c, 0) + 1
    # nettoyage (laisser 30 s au onExit / jobCleanUpPolicy)
    time.sleep(30)
    leftovers = {
        "pods": [p["metadata"]["name"] for p in kj("-n", NS, "get", "pods")["items"] if any(s in p["metadata"]["name"] for s in ("runner", "helper"))],
        # les engines statiques `engineState: stop` gérés par Argo CD (annotation de tracking) ne sont pas des restes d'exécution
        "engines": [e["metadata"]["name"] for e in kj("-n", NS, "get", "chaosengines.litmuschaos.io", "-l", f"context={APP_NS}_{eid}")["items"]
                    if "argocd.argoproj.io/tracking-id" not in (e["metadata"].get("annotations") or {})],
        "networkpolicies": [n["metadata"]["name"] for n in kj("-n", APP_NS, "get", "networkpolicy")["items"] if "partition" in n["metadata"]["name"]],
        "notReadyDeployments": [d["metadata"]["name"] for d in kj("-n", APP_NS, "get", "deploy")["items"]
                                if (d["status"].get("readyReplicas") or 0) < d["spec"]["replicas"]],
    }
    fingerprint_end = source_fingerprint()
    ev = {"experiment": a.experiment, "profile": profile, "environment": environment_description(),
          "sourceFingerprint": fingerprint, "sourceFingerprintUnchanged": fingerprint == fingerprint_end,
          "trigger": "runChaosExperiment (équivalent du bouton Run de ChaosCenter, aucun paramètre modifié)",
          "start": start.isoformat(), "end": end.isoformat(), "durationSeconds": int((end - start).total_seconds()),
          "workflow": {"name": (wf or {}).get("metadata", {}).get("name"), "phase": phase,
                       "nodes": sorted({f"{n.get('displayName')}={n.get('phase')}" for n in ((wf or {}).get("status", {}).get("nodes") or {}).values()})},
          "chaosCenterRun": run, "chaosResults": results, "loadgenHttpCodes": codes,
          "runtimeTimeline": timeline, "leftoversAfter30s": leftovers,
          "cleanupOK": not any(leftovers[x] for x in ("pods", "engines", "networkpolicies"))}
    os.makedirs(a.out_dir, exist_ok=True)
    out = os.path.join(a.out_dir, f"{profile}-{a.experiment}-{start:%Y%m%dT%H%M%S}.json")
    json.dump(ev, open(out, "w", encoding="utf-8"), indent=1, ensure_ascii=False)
    print(json.dumps({k_: ev[k_] for k_ in ("workflow", "chaosCenterRun", "loadgenHttpCodes", "leftoversAfter30s", "cleanupOK")}, ensure_ascii=False, indent=1))
    for c in results:
        print(f"  ChaosResult {c['name']} : {c['phase']} / {c['verdict']} probes={c['probeSuccessPercentage']}% {c['probes']}")
    print(f"preuve : {out}")
    if fingerprint != fingerprint_end:
        sys.exit("Sources modifiées pendant l'exécution : preuve non attribuable (sourceFingerprintUnchanged=false).")


if __name__ == "__main__":
    main()
