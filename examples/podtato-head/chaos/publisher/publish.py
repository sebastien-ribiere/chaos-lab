#!/usr/bin/env python3
"""Réconciliation déclarative et idempotente des expériences Podtato-head dans ChaosCenter (Litmus 3.30.0).

Source de vérité : les WorkflowTemplate `chaos-lab/managed-by=podtato-chaos-publisher` du namespace litmus
(générés dans Git par tools/gen_podtato_chaos.py, synchronisés par Argo CD). Exécuté en hook PostSync.

Étapes : 1. ChaosCenter disponible  2. Chaos Infrastructure connectée  3. Podtato-head disponible
         4. faits d'environnement revérifiés (sélecteurs, conteneurs, nœuds)  5. identifiants projet/infra
         6. probes (addProbe/updateProbe)  7. expériences (saveChaosExperiment, identifiant logique stable)
         8. présence  9. paramétrage (relu depuis ChaosCenter)  10. rapport (ConfigMap rattachée au Job + journal).

Garanties : API GraphQL officielle uniquement (jamais MongoDB) ; aucun appel à runChaosExperiment (aucune injection) ;
pas de doublon (ID = nom logique) ; une expérience en cours n'est jamais modifiée ni supprimée ; seules les
expériences GÉRÉES (tag managed-by-gitops) absentes de Git sont supprimées, jamais celles créées dans l'UI ;
aucun credential dans Git (Secret litmus-lab-credentials créé par `lab.ps1 install`).
"""
import hashlib, json, os, re, subprocess, sys, time, urllib.request
import yaml

NS, APP_NS = "litmus", "podtato-head"
AUTH, GQL = "http://litmus-auth-server-service:9003", "http://litmus-server-service:9002/query"
REFERER = "http://litmus-frontend-service.litmus.svc.cluster.local:9091/"
MANAGED_TAG = "managed-by-gitops"
LEGACY_TAGS = {"gitops", "podtato-head"}      # tags des publications antérieures (même propriétaire)
RUNNING = {"Running", "Queued", "Pending"}
PLACEHOLDER = re.compile(r"<[A-Za-z_ -]+>|PLACEHOLDER|CHANGEME|TODO|\$\{")
REPORT = {"steps": [], "experiments": {}, "probes": {}, "orphans": [], "errors": []}


def log(msg):
    print(f"[{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}] {msg}", flush=True)


def step(n, msg):
    REPORT["steps"].append(f"{n}. {msg}")
    log(f"ÉTAPE {n} : {msg}")


def kubectl(*args, check=True):
    r = subprocess.run(["kubectl", *args], capture_output=True, text=True)
    if check and r.returncode:
        raise RuntimeError(f"kubectl {' '.join(args)} : {r.stderr.strip()}")
    return r.stdout


def kjson(*args):
    return json.loads(kubectl(*args, "-o", "json"))


def http(url, body, tok=None, timeout=30):
    h = {"Content-Type": "application/json", "Referer": REFERER}
    if tok:
        h["Authorization"] = f"Bearer {tok}"
    req = urllib.request.Request(url, json.dumps(body).encode(), h)
    return json.load(urllib.request.urlopen(req, timeout=timeout))


class CC:
    def __init__(self):
        self.tok = None

    def login(self):
        self.tok = http(f"{AUTH}/login", {"username": os.environ["LITMUS_USERNAME"],
                                          "password": os.environ["LITMUS_PASSWORD"]})["accessToken"]

    def q(self, query, **variables):
        r = http(GQL, {"query": query, "variables": variables}, self.tok, timeout=60)
        if r.get("errors"):
            raise RuntimeError(json.dumps(r["errors"], ensure_ascii=False))
        return r["data"]


def wait(what, fn, tries=120, delay=5):
    last = None
    for _ in range(tries):
        try:
            v = fn()
            if v:
                return v
        except Exception as e:      # service pas encore prêt
            last = e
        time.sleep(delay)
    raise RuntimeError(f"délai dépassé : {what} ({last})")


# ------------------------------------------------------------------------------------- conversion
def to_chaoscenter(wt):
    """WorkflowTemplate (Git) -> manifest Workflow ChaosCenter : probes inline -> probeRef, engine en YAML."""
    md = wt["metadata"]
    eid = md["labels"]["chaos-lab/experiment"]
    spec = json.loads(json.dumps(wt["spec"]))
    for t in spec["templates"]:
        arts = (t.get("inputs") or {}).get("artifacts") or []
        if not arts or "kind: ChaosEngine" not in arts[0].get("raw", {}).get("data", ""):
            continue
        eng = yaml.safe_load(arts[0]["raw"]["data"])
        ex = eng["spec"]["experiments"][0]["spec"]
        refs = [{"name": p["name"], "mode": p["mode"]} for p in ex.pop("probe", [])]
        # ChaosCenter : annotations d'un engine de workflow = uniquement probeRef ; texte en YAML (pas de '}}')
        eng["metadata"]["annotations"] = {"probeRef": json.dumps(refs)}
        arts[0]["raw"]["data"] = yaml.safe_dump(eng, sort_keys=False, allow_unicode=True, width=200)
    ann = md.get("annotations", {})
    wf = {"apiVersion": "argoproj.io/v1alpha1", "kind": "Workflow",
          "metadata": {"name": md["name"], "namespace": NS,
                       "labels": {"subject": f"{APP_NS}_{eid}", "app.kubernetes.io/part-of": "podtato-head",
                                  "chaos-lab/experiment": eid},
                       "annotations": {k: ann[k] for k in ("chaos-lab/hypothesis", "chaos-lab/risk",
                                                           "chaos-lab/requires-confirmation", "chaos-lab/max-duration") if k in ann}},
          "spec": spec}
    return wf


def expected_engines(manifest):
    out = []
    for t in manifest["spec"]["templates"]:
        arts = (t.get("inputs") or {}).get("artifacts") or []
        if arts and "kind: ChaosEngine" in arts[0].get("raw", {}).get("data", ""):
            out.append(yaml.safe_load(arts[0]["raw"]["data"]))
    return out


def engine_digest(eng):
    s = eng["spec"]
    return {"fault": s["experiments"][0]["name"], "appinfo": s.get("appinfo"), "sa": s.get("chaosServiceAccount"),
            "env": s["experiments"][0]["spec"]["components"]["env"],
            "probeRef": eng["metadata"].get("annotations", {}).get("probeRef")}


def description(wt):
    a = wt["metadata"]["annotations"]
    return (f"{a['chaos-lab/title']}. Hypothèse : {a['chaos-lab/hypothesis']} | Cible : {a['chaos-lab/target-workload']} | "
            f"Intensité : {a['chaos-lab/intensity']} | Durée : {a['chaos-lab/duration']} | Risque : {a['chaos-lab/risk']}"
            + (" | CONFIRMATION REQUISE : paramètre confirmNodeChaos=yes" if a.get("chaos-lab/requires-confirmation") == "true" else ""))


def ascii_tag(s):
    return re.sub(r"[^a-z0-9-]", "", s.lower().replace("é", "e").replace("è", "e").replace("œ", "oe"))


def tags_for(wt):
    a = wt["metadata"]["annotations"]
    base = json.loads(a["chaos-lab/tags"]) + [f"risk-{a['chaos-lab/risk']}"]
    return sorted({ascii_tag(t) for t in base} | {MANAGED_TAG, "podtato-head"})


# ------------------------------------------------------------------------------------- vérifications environnement
def check_env(wt):
    v = json.loads(wt["metadata"]["annotations"].get("chaos-lab/verify", "{}"))
    problems = []
    for spec in v.get("pods", []):
        ns, sel, ctr = spec.split("|")
        pods = kjson("-n", ns, "get", "pods", "-l", sel)["items"]
        if not pods:
            problems.append(f"aucun pod pour {ns}/{sel}")
        elif ctr and not all(any(c["name"] == ctr for c in p["spec"]["containers"]) for p in pods):
            problems.append(f"conteneur {ctr} absent des pods {sel}")
    for node in v.get("nodes", []):
        n = kubectl("get", "node", node, "-o", "json", check=False)
        if not n:
            problems.append(f"nœud {node} absent (topologie mononœud ?)")
        elif "node-role.kubernetes.io/control-plane" in json.loads(n)["metadata"]["labels"]:
            problems.append(f"nœud {node} = control-plane (interdit)")
    return problems


def main():
    cc = CC()
    step(1, "attente de ChaosCenter (auth + GraphQL)")
    wait("login ChaosCenter", lambda: cc.login() or cc.tok)

    step(5, "résolution des identifiants internes (projet, infrastructure)")
    pid = wait("ConfigMap litmus-chaos-lab-ids", lambda: kubectl("get", "cm", "litmus-chaos-lab-ids", "-n", NS,
                                                                  "-o", "jsonpath={.data.PROJECT_ID}", check=False))
    infra = wait("Secret subscriber-secret", lambda: kubectl("get", "secret", "subscriber-secret", "-n", NS,
                                                              "-o", "jsonpath={.data.INFRA_ID}", check=False))
    import base64
    infra = base64.b64decode(infra).decode()
    REPORT.update(projectID=pid, infraID=infra)

    step(2, "attente de la connexion de la Chaos Infrastructure")
    def infra_ok():
        for i in cc.q("query($p:ID!){listInfras(projectID:$p){infras{infraID isActive isInfraConfirmed}}}", p=pid)["listInfras"]["infras"]:
            if i["infraID"] == infra and i["isActive"] and i["isInfraConfirmed"]:
                return True
    wait("infrastructure active et confirmée", infra_ok, tries=120)

    step(3, "vérification de la disponibilité de Podtato-head")
    kubectl("-n", APP_NS, "wait", "--for=condition=Available", "deploy", "-l", "app.kubernetes.io/name=podtato-head", "--timeout=600s")

    templates = kjson("-n", NS, "get", "workflowtemplates.argoproj.io", "-l", "chaos-lab/managed-by=podtato-chaos-publisher")["items"]
    step(4, f"vérification des paramètres réels de l'environnement ({len(templates)} expériences déclarées)")
    publishable = []
    for wt in templates:
        problems = check_env(wt)
        name = wt["metadata"]["name"]
        if problems:
            REPORT["experiments"][name] = {"status": "incompatible-environnement", "detail": problems}
            log(f"  {name} : NON publiée ({'; '.join(problems)})")
        else:
            publishable.append(wt)

    step(6, "création / mise à jour des probes")
    probes = {k: yaml.safe_load(v) for k, v in kjson("-n", NS, "get", "cm", "podtato-probes")["data"].items()}
    existing = {p["name"]: p for p in cc.q("query($p:ID!){listProbes(projectID:$p){name kubernetesHTTPProperties{url interval retry attempt probeTimeout stopOnFailure}}}", p=pid)["listProbes"]}
    for name, p in sorted(probes.items()):
        rp, inp = p["runProperties"], p["httpProbe/inputs"]
        props = {"probeTimeout": rp["probeTimeout"], "interval": rp["interval"], "retry": rp["retry"], "attempt": rp["attempt"],
                 "stopOnFailure": rp["stopOnFailure"], "url": inp["url"], "insecureSkipVerify": inp["insecureSkipVerify"],
                 "method": {"get": {"criteria": inp["method"]["get"]["criteria"], "responseCode": inp["method"]["get"]["responseCode"]}}}
        req = {"name": name, "description": p.get("description") or name, "type": "httpProbe", "infrastructureType": "Kubernetes",
               "tags": ["podtato-head", MANAGED_TAG], "kubernetesHTTPProperties": props}
        cur = (existing.get(name) or {}).get("kubernetesHTTPProperties")
        want = {k: props[k] for k in ("url", "interval", "retry", "attempt", "probeTimeout", "stopOnFailure")}
        if cur and {k: cur.get(k) for k in want} == want:
            REPORT["probes"][name] = "inchangée"
            continue
        if cur:
            cc.q("mutation($p:ID!,$r:ProbeRequest!){updateProbe(request:$r,projectID:$p)}", p=pid, r=req)
            REPORT["probes"][name] = "mise à jour"
        else:
            cc.q("mutation($p:ID!,$r:ProbeRequest!){addProbe(request:$r,projectID:$p){name}}", p=pid, r=req)
            REPORT["probes"][name] = "créée"
        log(f"  probe {name} : {REPORT['probes'][name]}")

    step(7, "création / mise à jour des expériences")
    LIST = ("query($p:ID!){listExperiment(projectID:$p,request:{pagination:{page:0,limit:1000}}){experiments{experimentID name "
            "isRemoved tags infra{infraID} recentExperimentRunDetails{phase}}}}")
    current = {x["experimentID"]: x for x in cc.q(LIST, p=pid)["listExperiment"]["experiments"]}
    wanted = {}
    for wt in publishable:
        name = wt["metadata"]["name"]
        wf = to_chaoscenter(wt)
        manifest = json.dumps(wf, sort_keys=True, ensure_ascii=False)
        desc, tags = description(wt), tags_for(wt)
        sha = hashlib.sha256((manifest + desc + infra + json.dumps(tags)).encode()).hexdigest()[:16]
        wanted[name] = {"wf": wf, "sha": sha}
        cur = current.get(name)
        phases = {r["phase"] for r in (cur or {}).get("recentExperimentRunDetails") or []}
        if cur and not cur["isRemoved"] and f"sha-{sha}" in cur["tags"] and (cur.get("infra") or {}).get("infraID") == infra:
            REPORT["experiments"][name] = {"status": "inchangée", "sha": sha}
            continue
        if cur and phases & RUNNING:
            REPORT["experiments"][name] = {"status": "ignorée-en-cours-d-execution", "sha": sha}
            log(f"  {name} : en cours d'exécution, mise à jour reportée")
            continue
        cc.q("mutation($p:ID!,$r:SaveChaosExperimentRequest!){saveChaosExperiment(projectID:$p,request:$r)}", p=pid,
             r={"id": name, "name": name, "description": desc, "manifest": manifest, "infraID": infra, "tags": tags + [f"sha-{sha}"]})
        REPORT["experiments"][name] = {"status": "mise-à-jour" if cur and not cur["isRemoved"] else "créée", "sha": sha}
        log(f"  {name} : {REPORT['experiments'][name]['status']} (sha {sha})")
    # expériences GÉRÉES par ce publisher et disparues de Git (jamais celles créées dans l'UI)
    declared = {wt["metadata"]["name"] for wt in templates}
    for eid, x in current.items():
        managed = MANAGED_TAG in x["tags"] or (LEGACY_TAGS <= set(x["tags"]) and eid.startswith("podtato-"))
        if x["isRemoved"] or not managed or eid in declared:
            continue
        phases = {r["phase"] for r in x.get("recentExperimentRunDetails") or []}
        if phases & RUNNING:
            REPORT["orphans"].append({"experiment": eid, "action": "conservée (en cours d'exécution)"})
            continue
        cc.q("mutation($p:ID!,$e:String!){deleteChaosExperiment(projectID:$p,experimentID:$e)}", p=pid, e=eid)
        REPORT["orphans"].append({"experiment": eid, "action": "supprimée (gérée, absente de Git)"})
        log(f"  {eid} : supprimée (absente de Git)")

    step(8, "vérification de la présence dans ChaosCenter")
    after = {x["experimentID"]: x for x in cc.q(LIST, p=pid)["listExperiment"]["experiments"]}
    for name, w in wanted.items():
        x = after.get(name)
        ok = bool(x) and not x["isRemoved"] and f"sha-{w['sha']}" in x["tags"] and (x.get("infra") or {}).get("infraID") == infra
        if REPORT["experiments"][name]["status"] == "ignorée-en-cours-d-execution":
            ok = bool(x) and not x["isRemoved"]
        REPORT["experiments"][name]["present"] = ok
        if not ok:
            REPORT["errors"].append(f"{name} : absente ou non associée à l'infrastructure {infra}")
    REPORT["duplicates"] = [n for n in wanted if sum(1 for x in after.values() if x["name"] == n and not x["isRemoved"]) > 1]
    if REPORT["duplicates"]:
        REPORT["errors"].append(f"doublons : {REPORT['duplicates']}")

    step(9, "vérification du paramétrage (manifest relu depuis ChaosCenter)")
    for name, w in wanted.items():
        stored = cc.q("query($p:ID!,$e:String!){getExperiment(projectID:$p,experimentID:$e){experimentDetails{experimentManifest}}}",
                      p=pid, e=name)["getExperiment"]["experimentDetails"]["experimentManifest"]
        got = [engine_digest(e) for e in expected_engines(json.loads(stored))]
        exp = [engine_digest(e) for e in expected_engines(w["wf"])]
        issues = []
        if got != exp:
            issues.append("paramètres des faults différents de Git")
        for d in got:
            if d["fault"] not in ("node-drain", "node-taint", "kubelet-service-kill", "node-cpu-hog", "node-memory-hog", "node-io-stress") \
                    and not all(d["appinfo"].get(k) for k in ("appns", "applabel", "appkind")):
                issues.append(f"{d['fault']} : appinfo incomplet")
            for ev in d["env"]:
                if ev.get("value") in (None, "") or PLACEHOLDER.search(str(ev["value"])):
                    issues.append(f"{d['fault']} : {ev['name']} vide ou placeholder")
            if not d["probeRef"] or not json.loads(d["probeRef"]):
                issues.append(f"{d['fault']} : aucune probe")
        REPORT["experiments"][name]["parametrage"] = "conforme" if not issues else issues
        if issues:
            REPORT["errors"].append(f"{name} : {issues}")

    step(10, "rapport de réconciliation")
    statuses = {}
    for v in REPORT["experiments"].values():
        statuses[v["status"]] = statuses.get(v["status"], 0) + 1
    hub_faults = kubectl("-n", NS, "get", "cm", "litmus-fault-catalog", "-o", "jsonpath={.data.FAULTS_TOTAL}", check=False)
    installed = len(kjson("-n", NS, "get", "chaosexperiments.litmuschaos.io")["items"])
    REPORT["summary"] = {"declared": len(templates), "publishable": len(publishable), "statuses": statuses,
                         "present": sum(1 for v in REPORT["experiments"].values() if v.get("present")),
                         "parametrage-conforme": sum(1 for v in REPORT["experiments"].values() if v.get("parametrage") == "conforme"),
                         "probes": len(probes), "orphansRemoved": sum(1 for o in REPORT["orphans"] if o["action"].startswith("supprimée")),
                         "duplicates": len(REPORT["duplicates"]), "faultsUpstream": hub_faults,
                         "faultDefinitionsInstalled": installed, "errors": len(REPORT["errors"])}
    log("RAPPORT " + json.dumps(REPORT["summary"], ensure_ascii=False))
    for e in REPORT["errors"]:
        log(f"  ERREUR {e}")
    # rapport rattaché au Job (visible dans l'arbre Argo CD, supprimé avec le Job au prochain hook)
    job = os.environ.get("JOB_NAME", "podtato-chaos-publisher")
    uid = kubectl("-n", NS, "get", "job", job, "-o", "jsonpath={.metadata.uid}", check=False)
    cm = {"apiVersion": "v1", "kind": "ConfigMap",
          "metadata": {"name": "podtato-chaos-publish-report", "namespace": NS,
                       "labels": {"app.kubernetes.io/part-of": "podtato-head", "chaos-lab/role": "reconciliation-report"},
                       **({"ownerReferences": [{"apiVersion": "batch/v1", "kind": "Job", "name": job, "uid": uid}]} if uid else {})},
          "data": {"summary.json": json.dumps(REPORT["summary"], indent=1, ensure_ascii=False),
                   "report.json": json.dumps(REPORT, indent=1, ensure_ascii=False),
                   "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}}
    subprocess.run(["kubectl", "apply", "-f", "-"], input=json.dumps(cm), text=True, check=True, capture_output=True)
    sys.exit(1 if REPORT["errors"] else 0)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log(f"ERREUR FATALE : {e}")
        sys.exit(1)
