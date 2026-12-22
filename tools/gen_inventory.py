#!/usr/bin/env python3
"""Inventaire exhaustif du catalogue vendorisé vendor/chaos-charts/faults/** -> docs/inventory/fault-catalogue.{md,json}.
Le statut de validation vient de reports/validation.json (résultats RÉELS d'exécutions) : rien n'est marqué « testé » sans preuve.
Usage : python3 tools/gen_inventory.py
"""
import glob, json, os, yaml
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAULTS = os.path.join(ROOT, ".work/cache/dependencies/extracted/chaos-charts-3.30.0/hub/faults")
VAL = os.path.join(ROOT, "reports/validation.json")
validated = json.load(open(VAL)) if os.path.exists(VAL) else {}

# Couverture réelle par les expériences Podtato-head (tools/gen_podtato_chaos.py) : source unique de l'applicabilité
# des faults Kubernetes ; les autres catégories exigent une infrastructure absente du laboratoire.
PODTATO = json.load(open(os.path.join(ROOT, "docs/inventory/podtato-experiments.json"), encoding="utf-8"))
COVERAGE = {}
for x in PODTATO["experiments"]:
    for f in x["faults"]:
        COVERAGE.setdefault(f, []).append(x["experiment"])
CAT_RULES = {
 "aws": ("non-applicable", "Nécessite un compte AWS (EC2/EBS/RDS/SSM) : absent du labo"),
 "azure": ("non-applicable", "Nécessite un abonnement Azure : absent du labo"),
 "gcp": ("non-applicable", "Nécessite un projet GCP : absent du labo"),
 "vmware": ("non-applicable", "Nécessite un vCenter : absent du labo"),
 "spring-boot": ("non-applicable", "Nécessite une application Spring Boot avec Chaos Monkey : absente du labo"),
}
OVERRIDES = {"k6-loadgen": ("non-applicable", "image upstream ghcr.io/grafana/k6-operator:latest-runner (tag latest interdit par la politique de vendorisation) "
                                              "+ script k6 en Secret à fournir ; utilisable après épinglage d'une image runner")}
for f, why in PODTATO["faults"]["notApplicable"].items():
    OVERRIDES[f] = ("non-applicable", why)


def compat_of(cat, name):
    if name in COVERAGE:
        return ("applicable", f"{len(COVERAGE[name])} expérience(s) Podtato-head")
    if name in OVERRIDES:
        return OVERRIDES[name]
    return CAT_RULES.get(cat, ("inconnu", "Catégorie non classée"))
HIGH = {"node-drain","node-poweroff","node-restart","node-taint","kubelet-service-kill","docker-service-kill","disk-fill","node-io-stress","node-cpu-hog","node-memory-hog","pod-network-partition"}
MEDIUM_PREFIX = ("pod-network","pod-dns","pod-http","container-kill","pod-cpu","pod-memory","pod-io")

def risk(name, d):
    if name in HIGH: return "élevé"
    if name.startswith(MEDIUM_PREFIX): return "moyen"
    if d.get("scope") == "Cluster": return "élevé"
    return "faible" if name.startswith("pod-delete") else "moyen"

rows = []
for f in sorted(glob.glob(os.path.join(FAULTS, "*", "*", "fault.yaml"))):
    cat = f.split(os.sep)[-3]; name = f.split(os.sep)[-2]
    d = yaml.safe_load(open(f))
    sd = d["spec"]["definition"]
    perms = sorted({f"{'/'.join(r['resources'])}:{','.join(r['verbs'])}" for r in sd.get("permissions", [])})
    privileged = bool((sd.get("securityContext") or {}).get("containerSecurityContext", {}).get("privileged")) or bool(sd.get("hostPID"))
    env = {e["name"]: e.get("value", "") for e in sd.get("env", [])}
    needs_sock = "SOCKET_PATH" in env
    compat, why = compat_of(cat, name)
    v = validated.get(name)
    if v: status = v["status"]
    else: status = {"applicable": "applicable-non-testé", "non-applicable": "non-applicable"}.get(compat, compat)
    installed = os.path.exists(os.path.join(ROOT, ".work/cache/dependencies/extracted/chaos-charts-3.30.0/hub/generated-faults", cat, f"{name}.yaml"))
    prereq = []
    if needs_sock: prereq.append("socket runtime containerd (/run/containerd/containerd.sock)")
    if cat == "kubernetes" and sd.get("scope") == "Cluster": prereq.append("accès aux nœuds (ClusterRole)")
    if compat == "non-applicable": prereq.append(why)
    target = ("nœud" if sd.get("scope") == "Cluster" else "pod/workload") if cat == "kubernetes" else {"aws":"AWS","azure":"Azure","gcp":"GCP","vmware":"VMware","load":"application HTTP","spring-boot":"Spring Boot"}[cat]
    desc = (d.get("description") or {}).get("message", "").strip().replace("\n", " ")
    rows.append(dict(name=name, category=cat, description=desc[:160], scope=sd.get("scope"), target=target,
                     prerequisites=prereq, permissions=perms, privileged=privileged, risk=risk(name, sd),
                     compatibility=compat, compatibility_note=why, validation=status,
                     installed_in_kubernetes=installed, visible_in_chaoscenter=True,
                     experiments=COVERAGE.get(name, []),
                     evidence=(v or {}).get("evidence"), image=sd.get("image"),
                     env=sorted(env)))

os.makedirs(os.path.join(ROOT, "docs/inventory"), exist_ok=True)
json.dump(rows, open(os.path.join(ROOT, "docs/inventory/fault-catalogue.json"), "w"), indent=1, ensure_ascii=False)
from collections import Counter
c = Counter(r["validation"] for r in rows)
out = ["# Inventaire des fautes natives (chaos-charts 3.30.0)", "",
       "Généré par `tools/gen_inventory.py` (`lab.ps1 inventory`) depuis `vendor/chaos-charts`. Statuts de validation issus de `reports/validation.json` (exécutions réelles uniquement).", "",
       "Légende : **testé** = injection exécutée jusqu'à un ChaosResult terminé (voir preuve) ; **applicable-non-testé** = au moins une expérience Podtato-head prête, jamais exécutée ; **non-applicable** = infrastructure ou accès absent du labo (la fault reste installée dans Kubernetes et consultable dans ChaosCenter).", "",
       f"Synthèse : " + ", ".join(f"{k} = {v}" for k, v in sorted(c.items())) + f" — total {len(rows)} faults ; "
       f"{sum(1 for r in rows if r['installed_in_kubernetes'])} définitions installées dans Kubernetes (app Argo CD `litmus`) ; "
       f"{sum(1 for r in rows if r['compatibility'] == 'applicable')} applicables au labo.", "",
       "| Fault | Catégorie | Cible | Risque | Privilèges | Installée (app litmus) | Applicabilité | Expériences Podtato-head | Validation | Prérequis / note |",
       "|---|---|---|---|---|---|---|---|---|---|"]
for r in rows:
    out.append(f"| {r['name']} | {r['category']} | {r['target']} | {r['risk']} | {'privilégié/hostPID' if r['privileged'] else ('cluster-scope' if r['scope']=='Cluster' else 'namespace')} | "
               f"{'oui' if r['installed_in_kubernetes'] else 'non'} | {r['compatibility']} | {', '.join(r['experiments']) or '-'} | {r['validation']} | {'; '.join(r['prerequisites']) or '-'} |")
open(os.path.join(ROOT, "docs/inventory/fault-catalogue.md"), "w").write("\n".join(out) + "\n")
print(f"{len(rows)} fautes ; " + ", ".join(f"{k}={v}" for k, v in sorted(c.items())))
