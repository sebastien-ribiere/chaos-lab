#!/usr/bin/env python3
"""Génère les scénarios de résilience PROPRES à Podtato-head (apps/podtato-head/chaos/**, fichiers commités).

Entrées (aucun nom supposé) :
  - apps/podtato-head/chaos/environment.yaml  (tools/discover_env.py : rendu Helm + cluster) ;
  - vendor/chaos-charts/faults/kubernetes/*/fault.yaml (catalogue canonique : permissions, paramètres connus).
Sorties :
  - experiments/<catégorie>/podtato-<id>.yaml : expériences ChaosCenter = WorkflowTemplate Argo Workflows (natif),
    publiées par le publisher (Job PostSync) via l'API GraphQL ; aucune n'est exécutée par la synchronisation ;
  - engines/<id>.yaml : ChaosEngine déclaratifs en engineState=stop (configuration de chaque fault) ;
  - probes/, rbac/, kustomization.yaml ; docs/inventory/podtato-experiments.{md,json}.
Les DÉFINITIONS de faults (ChaosExperiment) ne sont PAS dupliquées ici : elles appartiennent à l'application
`litmus` (apps/litmus/faults, tools/gen_litmus_catalog.py) et sont résolues par nom dans le namespace litmus.

Usage : python tools/gen_podtato_chaos.py
"""
import json, os, shutil, sys
import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CH = os.path.join(ROOT, "examples/podtato-head/chaos")
HUB = os.path.join(ROOT, ".work/cache/dependencies/extracted/chaos-charts-3.30.0/hub/faults/kubernetes")
ENV = yaml.safe_load(open(os.path.join(CH, "environment.yaml"), encoding="utf-8"))
APP, CL = ENV["application"], ENV["cluster"]
NS_APP, NS_INFRA = APP["namespace"], CL["chaosNamespace"]
COMP = APP["components"]
ENTRY_URL = APP["entryURL"]
PARTS = [c for c in COMP if c != "entry"]
RUNTIME = {"CONTAINER_RUNTIME": CL["containerRuntime"], "SOCKET_PATH": CL["socketPath"]}
WORKER = CL["targetWorker"]
CHECKER, K8S, TOOLS = "litmuschaos/litmus-checker:3.30.0", "litmuschaos/k8s:3.30.0", "alpine/k8s:1.34.1"
MANAGED = {"app.kubernetes.io/part-of": "podtato-head", "chaos-lab/managed-by": "podtato-chaos-publisher"}

# --------------------------------------------------------------------------------------------- probes
RECOVERY_TIMEOUT = 120   # s : délai de récupération accepté après injection (EOT : 24 tentatives x 5 s)


def http_probe(name, mode, url, interval, attempts, stop=False, desc=""):
    return {"name": name, "type": "httpProbe", "mode": mode, "description": desc,
            "runProperties": {"probeTimeout": "5s", "interval": interval, "retry": attempts, "attempt": attempts,
                              "stopOnFailure": stop},
            "httpProbe/inputs": {"url": url, "insecureSkipVerify": False,
                                 "method": {"get": {"criteria": "==", "responseCode": "200"}}}}


def part_url(c):
    return ENTRY_URL + APP["partPath"].format(c=c)


PROBES = {
    "podtato-entry-sot": http_probe("podtato-entry-sot", "SOT", ENTRY_URL, "2s", 3, stop=True,
                                    desc="Pré-condition : l'entrée répond 200 AVANT injection, sinon l'expérience s'arrête sans injecter"),
    "podtato-entry-continuous": http_probe("podtato-entry-continuous", "Continuous", ENTRY_URL, "5s", 2,
                                           desc="Disponibilité de l'entrée PENDANT l'injection"),
    "podtato-entry-eot": http_probe("podtato-entry-eot", "EOT", ENTRY_URL, "5s", RECOVERY_TIMEOUT // 5,
                                    desc=f"Récupération de l'entrée sous {RECOVERY_TIMEOUT} s APRÈS injection"),
}
for c in PARTS:
    PROBES[f"podtato-{c}-eot"] = http_probe(f"podtato-{c}-eot", "EOT", part_url(c), "5s", RECOVERY_TIMEOUT // 5,
                                            desc=f"Récupération du microservice {c} (via l'entrée) sous {RECOVERY_TIMEOUT} s")


def probes_for(targets, during=True):
    p = ["podtato-entry-sot"] + (["podtato-entry-continuous"] if during else []) + ["podtato-entry-eot"]
    return p + [f"podtato-{c}-eot" for c in targets if c in PARTS]

# --------------------------------------------------------------------------------------------- catalogue
E = []          # expériences unitaires (1 fault)
STD, LONG = 30, 60


def exp(id, fault, cat, title, hyp, *, target=None, env=None, probes=None, risk="faible", dur=STD, intensity="",
        interval="-", affected="1 pod", selection="aléatoire parmi les pods sélectionnés", prereq=None, node=False,
        multi=False, during=True, success=None, cleanup=None, tags=()):
    target_list = [] if node or multi else [target]
    E.append(dict(id=id, fault=fault, cat=cat, title=title, hyp=hyp, target=target, node=node, multi=multi,
                  env={"TOTAL_CHAOS_DURATION": str(dur), **(env or {})}, probes=probes or probes_for(target_list, during),
                  risk=risk, dur=dur, intensity=intensity, interval=interval, affected=affected, selection=selection,
                  prereq=prereq or [], success=success, cleanup=cleanup, tags=list(tags), confirm=node))


def ctr(c):        # paramètres conteneur + runtime (faults avec helper/runtime)
    return {"TARGET_CONTAINER": COMP[c]["container"], **RUNTIME}


PCT1 = "50"        # 2 réplicas (résilient) -> 1 pod ; 1 réplica (fragile) -> 1 pod (arrondi supérieur Litmus)

# ---- workloads
exp("pod-delete-hat", "pod-delete", "workloads", "Suppression d'un pod (hat)",
    "La suppression d'un pod `hat` n'interrompt pas l'entrée ; le pod est recréé et `hat` répond sous 120 s.",
    target="hat", env={"CHAOS_INTERVAL": "10", "FORCE": "false", "PODS_AFFECTED_PERC": PCT1, "SEQUENCE": "parallel"},
    intensity="suppression gracieuse (FORCE=false)", interval="10 s", affected="1 pod (50 % des réplicas)",
    tags=["pod", "application"])
exp("pod-delete-left-leg", "pod-delete", "workloads", "Suppression d'un pod (left-leg)",
    "La suppression d'un pod `left-leg` est absorbée ; `left-leg` répond de nouveau sous 120 s.",
    target="left-leg", env={"CHAOS_INTERVAL": "10", "FORCE": "false", "PODS_AFFECTED_PERC": PCT1, "SEQUENCE": "parallel"},
    intensity="suppression gracieuse", interval="10 s", affected="1 pod (50 % des réplicas)", tags=["pod", "application"])
exp("pod-delete-multi", "pod-delete", "workloads", "Suppression de plusieurs pods (tous microservices)",
    "La suppression simultanée de 25 % des pods Podtato-head (tous composants) laisse l'entrée disponible en profil résilient.",
    multi=True, env={"CHAOS_INTERVAL": "15", "FORCE": "false", "PODS_AFFECTED_PERC": "25", "SEQUENCE": "parallel"},
    probes=probes_for(PARTS), risk="moyen", intensity="suppression gracieuse", interval="15 s",
    affected="25 % des pods Podtato-head (3 pods sur 12 en résilient)", selection="aléatoire parmi tous les composants",
    tags=["pod", "application", "multi-pods"])
exp("microservice-failure-right-arm", "pod-delete", "workloads", "Défaillance d'un microservice (right-arm)",
    "La perte de TOUS les pods `right-arm` dégrade l'affichage (bras absent) sans rendre l'entrée indisponible ; retour sous 120 s.",
    target="right-arm", env={"CHAOS_INTERVAL": "10", "FORCE": "false", "PODS_AFFECTED_PERC": "100", "SEQUENCE": "parallel"},
    risk="moyen", intensity="tous les réplicas supprimés", interval="10 s", affected="100 % des pods right-arm",
    selection="tous les pods du microservice", tags=["microservice", "application"])
exp("entry-failure", "pod-delete", "workloads", "Défaillance du point d'entrée (entry)",
    "La perte de tous les pods `entry` rend l'application indisponible pendant l'injection ; elle se rétablit seule sous 120 s.",
    target="entry", env={"CHAOS_INTERVAL": "10", "FORCE": "false", "PODS_AFFECTED_PERC": "100", "SEQUENCE": "parallel"},
    during=False, risk="moyen", intensity="tous les réplicas de l'entrée supprimés", interval="10 s",
    affected="100 % des pods entry", selection="tous les pods du point d'entrée",
    success="SOT puis EOT entry == 200 (indisponibilité attendue pendant l'injection : pas de probe continue)",
    tags=["entry", "application"])
exp("container-kill-hat", "container-kill", "workloads", "Arrêt d'un conteneur (hat)",
    "Le kill (SIGKILL) du conteneur `hat` est absorbé par le redémarrage kubelet ; `hat` répond sous 120 s.",
    target="hat", env={"CHAOS_INTERVAL": "10", "SIGNAL": "SIGKILL", "PODS_AFFECTED_PERC": PCT1, **ctr("hat")},
    intensity="SIGKILL", interval="10 s", affected="1 conteneur", risk="moyen", tags=["conteneur", "application"])
exp("pod-cpu-hog-hat", "pod-cpu-hog", "workloads", "Saturation CPU (hat)",
    "Une saturation CPU du conteneur `hat` (bornée par sa limite de 200m en résilient) n'interrompt pas l'entrée.",
    target="hat", env={"CPU_CORES": "1", "CPU_LOAD": "100", "PODS_AFFECTED_PERC": PCT1, **ctr("hat")}, dur=LONG, risk="moyen",
    intensity="1 cœur à 100 % (borné par limits.cpu=200m en résilient)", affected="1 conteneur", tags=["cpu", "stress"])
exp("pod-memory-hog-left-arm", "pod-memory-hog", "workloads", "Saturation mémoire (left-arm)",
    "Une consommation de 64 Mi (50 % de la limite 128Mi) dans `left-arm` n'entraîne ni OOMKill ni indisponibilité.",
    target="left-arm", env={"MEMORY_CONSUMPTION": "64", "NUMBER_OF_WORKERS": "1", "PODS_AFFECTED_PERC": PCT1, **ctr("left-arm")},
    dur=LONG, risk="moyen", intensity="64 Mi (50 % de limits.memory=128Mi)", affected="1 conteneur", tags=["memoire", "stress"])
exp("pod-io-stress-right-leg", "pod-io-stress", "workloads", "Stress IO (right-leg)",
    "Un stress d'écriture de 1 Go dans `right-leg` ne dégrade pas la disponibilité (service sans état disque).",
    target="right-leg", env={"FILESYSTEM_UTILIZATION_BYTES": "1", "NUMBER_OF_WORKERS": "1", "PODS_AFFECTED_PERC": PCT1, **ctr("right-leg")},
    risk="moyen", intensity="1 Go écrit, 1 worker stress-ng", affected="1 conteneur", tags=["io", "stress"])
exp("disk-fill-right-leg", "disk-fill", "workloads", "Remplissage disque éphémère (right-leg)",
    "Le remplissage de 256 Mi du stockage éphémère de `right-leg` n'entraîne pas d'éviction (pas de limite ephemeral-storage).",
    target="right-leg", env={"EPHEMERAL_STORAGE_MEBIBYTES": "256", "DATA_BLOCK_SIZE": "256", "PODS_AFFECTED_PERC": PCT1, **ctr("right-leg")},
    risk="moyen", intensity="256 Mi écrits dans le stockage éphémère", affected="1 conteneur",
    cleanup="fichier de remplissage supprimé par le helper en fin d'injection ; éviction éventuelle -> pod recréé",
    tags=["disque", "stockage"])
exp("pod-autoscaler-hat", "pod-autoscaler", "workloads", "Montée en charge des réplicas (hat)",
    "Le cluster sait planifier 4 réplicas de `hat` ; Argo CD (selfHeal) ramène ensuite spec.replicas à la valeur Git.",
    target="hat", env={"REPLICA_COUNT": "4"}, risk="faible", intensity="4 réplicas demandés", affected="Deployment hat",
    selection="Deployment ciblé par label",
    prereq=["Argo CD selfHeal réconcilie spec.replicas (valeur Git) : le verdict peut être Fail si la réconciliation précède la vérification"],
    cleanup="la fault restaure le nombre de réplicas ; Argo CD réconcilie la valeur Git", tags=["capacite", "gitops"])

# ---- network (tc netem/tbf via helper, toxiproxy pour HTTP)
NET = {"NETWORK_INTERFACE": "eth0"}
exp("pod-network-latency-hat", "pod-network-latency", "network", "Latence réseau (hat)",
    "Une latence de 200 ms sur `hat` ralentit l'affichage sans rendre l'entrée indisponible.",
    target="hat", env={"NETWORK_LATENCY": "200", "JITTER": "0", "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("hat")}, dur=LONG,
    risk="moyen", intensity="200 ms, gigue 0", affected="1 pod", tags=["latence", "tc"])
exp("pod-network-loss-hat", "pod-network-loss", "network", "Perte de paquets (hat)",
    "10 % de perte de paquets sur `hat` sont absorbés par les retransmissions TCP.",
    target="hat", env={"NETWORK_PACKET_LOSS_PERCENTAGE": "10", "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("hat")}, dur=LONG,
    risk="moyen", intensity="10 % de perte", affected="1 pod", tags=["perte", "tc"])
exp("pod-network-duplication-hat", "pod-network-duplication", "network", "Duplication de paquets (hat)",
    "10 % de paquets dupliqués vers `hat` n'ont pas d'impact fonctionnel.",
    target="hat", env={"NETWORK_PACKET_DUPLICATION_PERCENTAGE": "10", "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("hat")}, dur=LONG,
    risk="faible", intensity="10 % de duplication", affected="1 pod", tags=["duplication", "tc"])
exp("pod-network-corruption-hat", "pod-network-corruption", "network", "Corruption de paquets (hat)",
    "5 % de paquets corrompus vers `hat` sont absorbés par les sommes de contrôle et retransmissions TCP.",
    target="hat", env={"NETWORK_PACKET_CORRUPTION_PERCENTAGE": "5", "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("hat")}, dur=LONG,
    risk="moyen", intensity="5 % de corruption", affected="1 pod", tags=["corruption", "tc"])
exp("pod-network-rate-limit-hat", "pod-network-rate-limit", "network", "Limitation de bande passante (hat)",
    "Un débit limité à 1 mbit/s sur `hat` ralentit le chargement de l'image sans erreur.",
    target="hat", env={"NETWORK_BANDWIDTH": "1mbit", "BURST": "32kb", "LIMIT": "2mb", "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("hat")},
    dur=LONG, risk="faible", intensity="1 mbit/s (burst 32kb, file 2mb)", affected="1 pod", tags=["debit", "tc"])
exp("pod-network-partition-hat", "pod-network-partition", "network", "Isolation réseau (hat)",
    "L'isolation réseau de `hat` (NetworkPolicy temporaire, appliquée par Calico) rend le chapeau indisponible ; il revient sous 120 s après levée.",
    target="hat", env={"POLICY_TYPES": "all",
                       "POD_SELECTOR": "{'app.kubernetes.io/component':'" + COMP["hat"]["targetLabel"].split("=")[1] + "'}",
                       "NAMESPACE_SELECTOR": "{'kubernetes.io/metadata.name':'" + NS_APP + "'}"},
    risk="moyen", intensity="tout le trafic entrant/sortant de hat bloqué", affected="tous les pods hat",
    selection="pods hat (POD_SELECTOR)", cleanup="NetworkPolicy temporaire supprimée en fin d'injection", tags=["isolation", "networkpolicy"])
exp("pod-dns-error-entry", "pod-dns-error", "network", "Erreur DNS (entry -> hat)",
    "Les échecs de résolution de `podtato-head-hat` côté entrée font disparaître le chapeau ; tout revient sous 120 s.",
    target="entry", env={"TARGET_HOSTNAMES": json.dumps([COMP["hat"]["service"]]), "MATCH_SCHEME": "substring",
                         "PODS_AFFECTED_PERC": PCT1, **ctr("entry")},
    probes=probes_for(["hat"]), risk="moyen", intensity=f"NXDOMAIN pour {COMP['hat']['service']}", affected="1 pod entry",
    tags=["dns"])
exp("pod-dns-spoof-entry", "pod-dns-spoof", "network", "Usurpation DNS (entry : hat -> right-arm)",
    "Résoudre `hat` vers `right-arm` côté entrée produit un affichage incorrect, pas une indisponibilité de l'entrée.",
    target="entry", env={"SPOOF_MAP": json.dumps({COMP["hat"]["service"]: COMP["right-arm"]["service"]}),
                         "PODS_AFFECTED_PERC": PCT1, **ctr("entry")},
    probes=probes_for(["hat"]), risk="moyen", intensity=f"{COMP['hat']['service']} -> {COMP['right-arm']['service']}",
    affected="1 pod entry", tags=["dns"])
exp("dns-latency-entry", "pod-network-latency", "network", "Latence DNS (entry)",
    "200 ms de latence vers le DNS du cluster ralentissent les appels de l'entrée vers les microservices, sans erreur.",
    target="entry", env={"NETWORK_LATENCY": "200", "JITTER": "0", "DESTINATION_IPS": CL["dnsServiceIP"], "PODS_AFFECTED_PERC": PCT1,
                         **NET, **ctr("entry")},
    probes=probes_for(PARTS), risk="moyen", intensity=f"200 ms vers {CL['dnsServiceIP']} (kube-dns) uniquement",
    affected="1 pod entry", prereq=["pas de fault native de latence DNS en 3.30.0 : latence tc ciblée sur l'IP du service DNS"],
    tags=["dns", "latence", "tc"])
exp("inter-service-latency-entry-hat", "pod-network-latency", "network", "Dégradation entre microservices (entry -> hat)",
    "200 ms de latence sur le seul flux entry -> hat ralentissent uniquement le chapeau.",
    target="entry", env={"NETWORK_LATENCY": "200", "JITTER": "0",
                         "DESTINATION_HOSTS": f"{COMP['hat']['service']}.{NS_APP}.svc.cluster.local",
                         "PODS_AFFECTED_PERC": PCT1, **NET, **ctr("entry")}, dur=LONG,
    probes=probes_for(["hat"]), risk="moyen", intensity="200 ms sur le flux entry -> hat", affected="1 pod entry",
    tags=["latence", "inter-services", "tc"])
HTTP = lambda c: {"TARGET_SERVICE_PORT": str(COMP[c]["containerPort"]), "PROXY_PORT": "20000", "TOXICITY": "100",
                  "PODS_AFFECTED_PERC": PCT1, **NET, **ctr(c)}
exp("pod-http-latency-hat", "pod-http-latency", "network", "Latence HTTP (hat)",
    "200 ms de latence HTTP ajoutée par `hat` ralentissent l'affichage sans erreur.",
    target="hat", env={"LATENCY": "200", **HTTP("hat")}, dur=LONG, risk="faible", intensity="+200 ms par réponse HTTP",
    affected="1 pod", tags=["http", "latence", "toxiproxy"])
exp("pod-http-status-code-hat", "pod-http-status-code", "network", "Erreurs HTTP 500 (hat)",
    "Des réponses 500 de `hat` font disparaître le chapeau sans rendre l'entrée indisponible.",
    target="hat", env={"STATUS_CODE": "500", "MODIFY_RESPONSE_BODY": "true", "CONTENT_TYPE": "text/plain", **HTTP("hat")},
    risk="moyen", intensity="100 % des réponses en 500", affected="1 pod", tags=["http", "erreurs", "toxiproxy"])
exp("pod-http-modify-header-hat", "pod-http-modify-header", "network", "Modification d'en-têtes HTTP (hat)",
    "L'ajout d'un en-tête de réponse par `hat` est transparent pour l'utilisateur.",
    target="hat", env={"HEADERS_MAP": json.dumps({"X-Chaos-Lab": "injected"}), "HEADER_MODE": "response", **HTTP("hat")},
    risk="faible", intensity="en-tête X-Chaos-Lab ajouté aux réponses", affected="1 pod", tags=["http", "toxiproxy"])
exp("pod-http-modify-body-hat", "pod-http-modify-body", "network", "Modification du corps HTTP (hat)",
    "Un corps de réponse altéré par `hat` (SVG vide) dégrade l'affichage sans erreur de l'entrée.",
    target="hat", env={"RESPONSE_BODY": '<svg xmlns="http://www.w3.org/2000/svg"/>', "CONTENT_TYPE": "image/svg+xml", **HTTP("hat")},
    risk="faible", intensity="corps remplacé par un SVG vide", affected="1 pod", tags=["http", "toxiproxy"])
exp("pod-http-reset-peer-hat", "pod-http-reset-peer", "network", "Réinitialisation des connexions HTTP (hat)",
    "Des connexions TCP réinitialisées par `hat` font disparaître le chapeau ; tout revient sous 120 s.",
    target="hat", env={"RESET_TIMEOUT": "0", **HTTP("hat")}, risk="moyen", intensity="RST immédiat sur 100 % des connexions",
    affected="1 pod", tags=["http", "toxiproxy"])

# ---- infrastructure (worker uniquement, confirmation explicite)
NODE_PRE = [f"topologie multi-nœuds : cible = worker {WORKER} (jamais le control-plane)",
            "confirmation explicite : paramètre de workflow confirmNodeChaos=yes (AGENTS.md)",
            "les pods de TOUS les namespaces présents sur le nœud sont exposés (y compris plateforme)"]
exp("node-drain-worker", "node-drain", "infrastructure", f"Drain d'un worker ({WORKER})",
    f"Le drain de {WORKER} reprogramme les pods ailleurs ; l'entrée reste disponible en profil résilient.",
    node=True, env={"TARGET_NODE": WORKER}, dur=LONG, risk="élevé", intensity="cordon + éviction de tous les pods",
    affected=f"1 nœud ({WORKER})", selection="nœud nommé", prereq=NODE_PRE, cleanup="uncordon en fin d'injection (ou `lab.ps1 abort`)",
    tags=["noeud", "drain"])
exp("node-taint-worker", "node-taint", "infrastructure", f"Indisponibilité d'un worker par taint NoExecute ({WORKER})",
    f"Un taint NoExecute sur {WORKER} évince ses pods ; l'application reste disponible sur les autres nœuds.",
    node=True, env={"TARGET_NODE": WORKER, "TAINTS": "chaos-lab/unavailable=true:NoExecute"}, dur=LONG, risk="élevé",
    intensity="taint NoExecute", affected=f"1 nœud ({WORKER})", selection="nœud nommé", prereq=NODE_PRE,
    cleanup="taint retiré en fin d'injection", tags=["noeud", "indisponibilite"])
exp("kubelet-service-kill-worker", "kubelet-service-kill", "infrastructure", f"Arrêt du kubelet d'un worker ({WORKER})",
    f"L'arrêt du kubelet de {WORKER} rend le nœud NotReady ; l'application reste disponible et le nœud revient Ready.",
    node=True, env={"TARGET_NODE": WORKER}, dur=LONG, risk="élevé", intensity="systemctl stop kubelet (helper privilégié)",
    affected=f"1 nœud ({WORKER})", selection="nœud nommé",
    prereq=NODE_PRE + ["nœud minikube = conteneur Docker avec systemd : helper privilégié + hostPID"],
    cleanup="kubelet redémarré par le helper en fin d'injection", tags=["noeud", "indisponibilite", "kubelet"])
exp("node-cpu-hog-worker", "node-cpu-hog", "infrastructure", f"Saturation CPU d'un worker ({WORKER})",
    f"2 cœurs saturés sur {WORKER} n'interrompent pas l'application.", node=True,
    env={"TARGET_NODES": WORKER, "NODE_CPU_CORE": "2", "CPU_LOAD": "100"}, dur=LONG, risk="élevé",
    intensity="2 cœurs à 100 %", affected=f"1 nœud ({WORKER})", selection="nœud nommé", prereq=NODE_PRE, tags=["noeud", "cpu"])
exp("node-memory-hog-worker", "node-memory-hog", "infrastructure", f"Saturation mémoire d'un worker ({WORKER})",
    f"2 Gi consommés sur {WORKER} n'interrompent pas l'application.", node=True,
    env={"TARGET_NODES": WORKER, "MEMORY_CONSUMPTION_MEBIBYTES": "2048", "NUMBER_OF_WORKERS": "1"}, dur=LONG, risk="élevé",
    intensity="2048 Mi", affected=f"1 nœud ({WORKER})", selection="nœud nommé", prereq=NODE_PRE, tags=["noeud", "memoire"])
exp("node-io-stress-worker", "node-io-stress", "infrastructure", f"Pression disque d'un worker ({WORKER})",
    f"Un stress d'écriture de 2 Go sur {WORKER} n'interrompt pas l'application.", node=True,
    env={"TARGET_NODES": WORKER, "FILESYSTEM_UTILIZATION_BYTES": "2", "NUMBER_OF_WORKERS": "1", "CPU": "1", "VM_WORKERS": "1"},
    dur=LONG, risk="élevé", intensity="2 Go écrits, 1 worker", affected=f"1 nœud ({WORKER})", selection="nœud nommé",
    prereq=NODE_PRE, cleanup="fichiers temporaires supprimés en fin d'injection", tags=["noeud", "disque", "io"])

# Faults Kubernetes natives NON exploitées, avec la raison (contrôle d'exhaustivité ci-dessous)
NOT_APPLICABLE = {
    "docker-service-kill": "runtime containerd : le service docker n'existe pas dans les nœuds",
    "node-restart": "nécessite un accès SSH au nœud (clé privée en Secret) : aucun credential dans le labo ; redémarrerait le conteneur-nœud minikube",
    "node-poweroff": "nécessite un accès SSH ; éteindrait définitivement un conteneur-nœud minikube (non récupérable sans `minikube start`)",
    "pod-cpu-hog-exec": "exécute md5sum dans le conteneur cible : images Podtato-head sans shell (vérifié : exec sh -> not found)",
    "pod-memory-hog-exec": "exécute dd dans le conteneur cible : images Podtato-head sans shell",
}

# ---- scénarios composés : étapes = groupes parallèles de (id d'expérience, composant cible de substitution ou None)
COMPOSED = [
    ("chain-delete-then-cpu", "Enchaînement suppression de pod puis saturation CPU (hat)",
     "Deux fautes successives sur `hat` ne cumulent pas leurs effets : `hat` récupère entre les deux.",
     [[("pod-delete-hat", None)], [("pod-cpu-hog-hat", None)]], [], ["enchainement"]),
    ("sequential-microservice-deletion", "Suppression successive de plusieurs microservices",
     "La perte successive de `hat`, `left-leg` puis de tout `right-arm` est récupérée étape par étape.",
     [[("pod-delete-hat", None)], [("pod-delete-left-leg", None)], [("microservice-failure-right-arm", None)]], [], ["sequentiel"]),
    ("network-then-pod-delete", "Dégradation réseau puis suppression de pod (hat)",
     "Un pod `hat` déjà ralenti (200 ms) puis supprimé est remplacé par un pod sain.",
     [[("pod-network-latency-hat", None)], [("pod-delete-hat", None)]], [], ["reseau", "enchainement"]),
    ("cpu-memory-simultaneous", "Saturation CPU et mémoire simultanées (hat)",
     "Une saturation CPU et une consommation de 64 Mi simultanées sur `hat` n'entraînent pas d'OOMKill.",
     [[("pod-cpu-hog-hat", None), ("pod-memory-hog-left-arm", "hat")]], [], ["parallele", "stress"]),
    ("parallel-delete-and-latency", "Suppression de pod (left-leg) et latence (hat) en parallèle",
     "Une suppression de pod et une latence réseau simultanées restent absorbées en profil résilient.",
     [[("pod-delete-left-leg", None), ("pod-network-latency-hat", None)]], [], ["parallele"]),
    ("multi-service-failure", "Défaillance simultanée de plusieurs microservices (hat + left-leg)",
     "La perte simultanée d'un pod `hat` et d'un pod `left-leg` est absorbée par le profil résilient (2 réplicas + PDB).",
     [[("pod-delete-hat", None), ("pod-delete-left-leg", None)]], [], ["parallele"]),
    ("cascade-failure", "Défaillance en cascade",
     "Kill du conteneur `hat`, puis stress CPU `hat` + mémoire `left-arm`, puis perte d'un pod `left-leg` : tout est récupéré.",
     [[("container-kill-hat", None)], [("pod-cpu-hog-hat", None), ("pod-memory-hog-left-arm", None)], [("pod-delete-left-leg", None)]],
     ["verify"], ["cascade"]),
    ("progressive-degradation", "Dégradation progressive (latence, perte, limitation, isolation)",
     "L'application se dégrade par paliers croissants sur `hat` puis se rétablit totalement.",
     [[("pod-network-latency-hat", None)], [("pod-network-loss-hat", None)], [("pod-network-rate-limit-hat", None)],
      [("pod-network-partition-hat", None)]], ["verify"], ["progressif", "reseau"]),
    ("recovery-validation", "Validation de la récupération après plusieurs injections",
     "Après trois injections successives (pod, réseau, conteneur), tous les microservices répondent et tous les Deployments sont disponibles sous 120 s.",
     [[("pod-delete-hat", None)], [("pod-network-loss-hat", None)], [("container-kill-hat", None)]], ["verify"], ["recuperation"]),
    ("resilience-benchmark", "Banc de comparaison des profils fragile et résilient",
     "Même batterie (suppression multi-pods, latence, perte d'un microservice) jouée sur chaque profil : le résilient obtient un meilleur score de résilience.",
     [[("pod-delete-multi", None)], [("pod-network-latency-hat", None)], [("microservice-failure-right-arm", None)]],
     ["profile", "verify"], ["comparaison", "profils"]),
]
EXP = {e["id"]: e for e in E}

# --------------------------------------------------------------------------------------------- rendu
class Lit(str):
    pass


yaml.add_representer(Lit, lambda d, v: d.represent_scalar("tag:yaml.org,2002:str", v, style="|"))


def variant(e, comp):
    """Expérience e reciblée sur le composant comp (étape de scénario composé)."""
    if not comp or comp == e["target"]:
        return e
    v = json.loads(json.dumps(e))
    v["target"] = comp
    if "TARGET_CONTAINER" in v["env"]:
        v["env"]["TARGET_CONTAINER"] = COMP[comp]["container"]
    v["probes"] = probes_for([comp])
    v["id"] = f"{e['fault']}-{comp}"
    return v


def appinfo(e):
    if e["node"]:
        return {"appns": "", "applabel": "", "appkind": ""}
    label = APP["appSelector"] if (e["multi"] or e["fault"] == "pod-network-partition") else COMP[e["target"]]["targetLabel"]
    return {"appns": NS_APP, "applabel": label, "appkind": COMP["entry"]["kind"]}


def engine_cr(e, workflow=False, ctx=None):
    spec = {"engineState": "active" if workflow else "stop",
            "chaosServiceAccount": "podtato-chaos-node" if e["node"] else "podtato-chaos",
            "jobCleanUpPolicy": "delete" if workflow else "retain", "monitoring": False, "appinfo": appinfo(e),
            "experiments": [{"name": e["fault"], "spec": {"components": {"env": [{"name": k, "value": v} for k, v in e["env"].items()]},
                                                         # 'description' : hors schéma du CRD ChaosEngine (réservée à ChaosCenter)
                                                         "probe": [{k: v for k, v in PROBES[p].items() if k != "description"} for p in e["probes"]]}}]}
    md = {"namespace": NS_INFRA, "labels": {"context": f"{NS_APP}_{ctx or e['id']}", "app.kubernetes.io/part-of": "podtato-head",
                                             "chaos-lab/experiment": e["id"]}}
    if workflow:   # ChaosCenter : generateName obligatoire, annotations = uniquement probeRef (ajoutée à la publication)
        md["generateName"] = f"{e['id']}-"
    else:
        md["name"] = e["id"]
        md["annotations"] = {"chaos-lab/hypothesis": e["hyp"], "chaos-lab/max-duration": f"{e['dur']}s",
                             "chaos-lab/usage": "définition déclarative (stop) ; exécution via ChaosCenter (expérience podtato-" + e["id"] + ")"}
    return {"apiVersion": "litmuschaos.io/v1alpha1", "kind": "ChaosEngine", "metadata": md, "spec": spec}


def chaos_template(e, idx, ctx):
    tname = f"run-chaos-{idx}"
    data = yaml.safe_dump(engine_cr(e, workflow=True, ctx=ctx), sort_keys=False, allow_unicode=True, width=200)
    assert "}}" not in data, f"{e['id']} : '}}}}' interdit dans un engine ChaosCenter"
    return tname, {"name": tname,
                   "inputs": {"artifacts": [{"name": tname, "path": "/tmp/chaosengine.yaml", "raw": {"data": Lit(data)}}]},
                   "metadata": {"labels": {"weight": "10"}},
                   "container": {"image": CHECKER, "args": ["-file=/tmp/chaosengine.yaml", "-saveName=/tmp/engine-name"]}}


SH_PROFILE = ("echo \"Profil Podtato-head actif (répliques / limites par Deployment) :\"; "
              f"kubectl -n {NS_APP} get deploy -l {APP['appSelector']} "
              "-o custom-columns=DEPLOYMENT:.metadata.name,REPLICAS:.spec.replicas,LIMITS:.spec.template.spec.containers[0].resources.limits")
SH_VERIFY = (f"set -e; kubectl -n {NS_APP} rollout status deploy -l {APP['appSelector']} --timeout={RECOVERY_TIMEOUT}s; "
             f"for u in {' '.join([ENTRY_URL] + [part_url(c) for c in PARTS])}; do "
             f"ok=0; for i in $(seq 1 {RECOVERY_TIMEOUT // 5}); do "
             "c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 $u || true); [ \"$c\" = 200 ] && { ok=1; break; }; sleep 5; done; "
             "[ $ok = 1 ] && echo \"OK  $u\" || { echo \"KO  $u\"; exit 1; }; done; echo 'Récupération complète validée.'")


def workflow_template(wid, meta, groups, extras=()):
    """WorkflowTemplate = définition déclarative d'une expérience ChaosCenter (publiée en Workflow)."""
    templates, steps, i, used = [], [], 0, []
    node = any(EXP[x]["node"] for g in groups for x, _ in g)
    if node:
        steps.append([{"name": "guard-confirmation", "template": "guard"}])
        templates.append({"name": "guard", "container": {"image": "busybox:1.37", "command": ["sh", "-c"], "args": [
            "if [ \"{{workflow.parameters.confirmNodeChaos}}\" != \"yes\" ]; then echo 'Expérience NŒUD : renseigner le paramètre "
            "confirmNodeChaos=yes pour confirmer (AGENTS.md)'; exit 1; fi"]}})
    if "profile" in extras:
        steps.append([{"name": "record-profile", "template": "record-profile"}])
        templates.append({"name": "record-profile", "container": {"image": TOOLS, "command": ["sh", "-c"], "args": [SH_PROFILE]}})
    for g in groups:
        step = []
        for eid, comp in g:
            i += 1
            e = variant(EXP[eid], comp)
            used.append(e)
            tname, tpl = chaos_template(e, i, wid)
            templates.append(tpl)
            step.append({"name": tname, "template": tname})
        steps.append(step)
    if "verify" in extras:
        steps.append([{"name": "verify-recovery", "template": "verify-recovery"}])
        templates.append({"name": "verify-recovery", "container": {"image": TOOLS, "command": ["sh", "-c"], "args": [SH_VERIFY]}})
    templates.insert(0, {"name": "argowf-chaos", "steps": steps})
    templates.append({"name": "cleanup-chaos-resources", "container": {"image": K8S, "command": ["sh", "-c"], "args": [
        f"kubectl delete chaosengine -l context={NS_APP}_{wid} -n {{{{workflow.parameters.adminModeNamespace}}}} --ignore-not-found"]}})
    params = [{"name": "adminModeNamespace", "value": NS_INFRA}, {"name": "appNamespace", "value": NS_APP}]
    if node:
        params.append({"name": "confirmNodeChaos", "value": "no"})
    dur = sum(max(variant(EXP[x], c)["dur"] for x, c in g) for g in groups)
    deadline = dur + 180 * len(groups) + (RECOVERY_TIMEOUT * 2 if "verify" in extras else 0) + 120
    ann = {f"chaos-lab/{k}": (v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)) for k, v in meta.items()}
    ann["chaos-lab/max-duration"] = f"{deadline}s"
    ann["chaos-lab/requires-confirmation"] = str(node).lower()
    # faits à revérifier dans le cluster avant publication (publisher)
    verify = {"pods": sorted({f"{NS_APP}|{appinfo(e)['applabel']}|{e['env'].get('TARGET_CONTAINER', '')}" for e in used if not e["node"]}),
              "nodes": sorted({e["env"].get("TARGET_NODE") or e["env"].get("TARGET_NODES") for e in used if e["node"]})}
    ann["chaos-lab/verify"] = json.dumps(verify)
    # valeurs de labels Kubernetes : ASCII uniquement (le libellé accentué reste dans l'annotation chaos-lab/risk)
    labels = {**MANAGED, "chaos-lab/experiment": wid, "chaos-lab/category": meta["category"],
              "chaos-lab/risk": meta["risk"].replace("é", "e")}
    return {"apiVersion": "argoproj.io/v1alpha1", "kind": "WorkflowTemplate",
            "metadata": {"name": f"podtato-{wid}", "namespace": NS_INFRA, "labels": labels, "annotations": ann},
            "spec": {"entrypoint": "argowf-chaos", "onExit": "cleanup-chaos-resources", "serviceAccountName": "argo-chaos",
                     "securityContext": {"runAsUser": 1000, "runAsNonRoot": True}, "activeDeadlineSeconds": deadline,
                     "arguments": {"parameters": params}, "templates": templates}}, used, deadline


RISK_RANK = {"faible": 0, "moyen": 1, "élevé": 2}


def meta_single(e):
    c = COMP.get(e["target"]) if e["target"] else None
    return {
        "title": e["title"], "description": e["hyp"], "hypothesis": e["hyp"], "category": e["cat"],
        "tags": ["podtato-head", e["cat"], e["fault"], *e["tags"]], "faults": [e["fault"]],
        "infrastructure": "chaos-lab-infra (ChaosCenter, namespace litmus)",
        "target-namespace": "" if e["node"] else NS_APP,
        "target-workload": (f"node/{WORKER}" if e["node"] else ("deployments " + APP["appSelector"] if e["multi"] else f"deployment/{c['deployment']}")),
        "target-kind": "node" if e["node"] else "deployment",
        "target-selector": appinfo(e)["applabel"] or f"kubernetes.io/hostname={WORKER}",
        "target-container": e["env"].get("TARGET_CONTAINER", "-"),
        "service-account": "podtato-chaos-node" if e["node"] else "podtato-chaos",
        "container-runtime": RUNTIME["CONTAINER_RUNTIME"] if "CONTAINER_RUNTIME" in e["env"] else "-",
        "socket-path": RUNTIME["SOCKET_PATH"] if "SOCKET_PATH" in e["env"] else "-",
        "duration": f"{e['dur']}s", "intensity": e["intensity"], "interval": e["interval"], "affected": e["affected"],
        "selection": e["selection"], "probes": e["probes"],
        "success-criteria": e["success"] or "toutes les probes Pass : SOT entry == 200, entry == 200 pendant l'injection, EOT (entry et microservice ciblé) == 200 sous 120 s",
        "stop-conditions": "SOT en échec -> arrêt sans injection (stopOnFailure) ; activeDeadlineSeconds du workflow ; Stop dans ChaosCenter ou `lab.ps1 abort`",
        "cleanup": e["cleanup"] or "revert de la fault par le runner/helper ; engines du workflow supprimés (onExit) ; jobCleanUpPolicy=delete",
        "risk": e["risk"], "prerequisites": e["prereq"] or ["aucun"],
    }


def write(path, obj, header="# GÉNÉRÉ par tools/gen_podtato_chaos.py - ne pas modifier à la main.\n", multi=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(header)
        (yaml.dump_all if multi else yaml.dump)(obj, f, sort_keys=False, width=200, allow_unicode=True)


def main():
    if not WORKER and any(e["node"] for e in E):
        print("Topologie mononœud : expériences d'infrastructure non générées (aucun worker).", file=sys.stderr)
    # exhaustivité : toute fault Kubernetes native est exploitée OU justifiée
    natives = sorted(d for d in os.listdir(HUB) if os.path.isfile(os.path.join(HUB, d, "fault.yaml")))
    used_faults = {e["fault"] for e in E}
    missing = [f for f in natives if f not in used_faults and f not in NOT_APPLICABLE]
    unknown = [f for f in used_faults | set(NOT_APPLICABLE) if f not in natives]
    if missing or unknown:
        sys.exit(f"ERREUR exhaustivité : non couvertes={missing} inconnues={unknown}")

    for d in ("faults", "engines", "workflows", "experiments"):
        shutil.rmtree(os.path.join(CH, d), ignore_errors=True)
    resources, catalog = [], []
    singles = [e for e in E if WORKER or not e["node"]]
    for e in singles:
        write(f"{CH}/engines/{e['id']}.yaml", engine_cr(e))
        resources.append(f"engines/{e['id']}.yaml")
        meta = meta_single(e)
        wt, _, deadline = workflow_template(e["id"], meta, [[(e["id"], None)]])
        rel = f"experiments/{e['cat']}/podtato-{e['id']}.yaml"
        write(f"{CH}/{rel}", wt)
        resources.append(rel)
        catalog.append({"experiment": f"podtato-{e['id']}", "kind": "unitaire", **meta, "max-duration": f"{deadline}s",
                        "env": e["env"], "requires-confirmation": e["confirm"]})
    for wid, title, hyp, groups, extras, tags in COMPOSED:
        flat = [variant(EXP[x], c) for g in groups for x, c in g]
        if not WORKER and any(v["node"] for v in flat):
            continue
        risk = max((v["risk"] for v in flat), key=RISK_RANK.get)
        meta = {"title": title, "description": hyp, "hypothesis": hyp, "category": "composed",
                "tags": ["podtato-head", "composed", *tags], "faults": sorted({v["fault"] for v in flat}),
                "infrastructure": "chaos-lab-infra (ChaosCenter, namespace litmus)", "target-namespace": NS_APP,
                "target-workload": ", ".join(sorted({f"deployment/{COMP[v['target']]['deployment']}" if v["target"] else "deployments " + APP["appSelector"] for v in flat})),
                "target-kind": "deployment", "target-selector": "; ".join(sorted({appinfo(v)["applabel"] for v in flat})),
                "target-container": ", ".join(sorted({v["env"].get("TARGET_CONTAINER", "-") for v in flat})),
                "service-account": "argo-chaos (workflow) ; podtato-chaos (faults)",
                "container-runtime": RUNTIME["CONTAINER_RUNTIME"], "socket-path": RUNTIME["SOCKET_PATH"],
                "steps": [" + ".join(variant(EXP[x], c)["id"] for x, c in g) for g in groups] + (["verify-recovery"] if "verify" in extras else []),
                "duration": f"{sum(max(variant(EXP[x], c)['dur'] for x, c in g) for g in groups)}s d'injection cumulée",
                "intensity": "voir chaque étape (valeurs des expériences unitaires)", "interval": "étapes successives",
                "affected": "voir chaque étape", "selection": "voir chaque étape",
                "probes": sorted({p for v in flat for p in v["probes"]}),
                "success-criteria": "probes de chaque étape Pass" + (" ; étape verify-recovery : Deployments disponibles et tous les microservices == 200 sous 120 s" if "verify" in extras else ""),
                "stop-conditions": "échec d'une étape -> arrêt du workflow (les étapes suivantes ne s'exécutent pas) ; activeDeadlineSeconds ; Stop ChaosCenter / `lab.ps1 abort`",
                "cleanup": "revert par chaque fault ; engines du contexte supprimés (onExit cleanup-chaos-resources)",
                "risk": risk, "prerequisites": ["profil résilient recommandé" if "comparaison" not in tags else
                                                "exécuter une fois par profil (`lab.ps1 profile fragile|resilient`) puis comparer les scores dans ChaosCenter"]}
        wt, used, deadline = workflow_template(wid, meta, groups, extras)
        rel = f"experiments/composed/podtato-{wid}.yaml"
        write(f"{CH}/{rel}", wt)
        resources.append(rel)
        catalog.append({"experiment": f"podtato-{wid}", "kind": "composé", **meta, "max-duration": f"{deadline}s",
                        "requires-confirmation": False})

    # ---- RBAC propres aux scénarios : union des permissions déclarées par les faults utilisées (moindre privilège)
    def perms(node):
        acc = {}
        for e in singles:
            if e["node"] != node:
                continue
            d = yaml.safe_load(open(os.path.join(HUB, e["fault"], "fault.yaml"), encoding="utf-8"))
            for r in d["spec"]["definition"]["permissions"]:
                for g in r["apiGroups"]:
                    for res in r["resources"]:
                        acc.setdefault((g, res), set()).update(r["verbs"])
        return [{"apiGroups": [g], "resources": [res], "verbs": sorted(v)} for (g, res), v in sorted(acc.items())]
    rbac = []
    lab = {"app.kubernetes.io/part-of": "podtato-head"}
    for sa, rules, cluster in (("podtato-chaos", perms(False), False), ("podtato-chaos-node", perms(True), True)):
        if not rules:
            continue
        rbac.append({"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": sa, "namespace": NS_INFRA, "labels": lab}})
        if cluster:
            rbac += [{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": sa, "labels": lab}, "rules": rules},
                     {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": sa, "labels": lab},
                      "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": sa},
                      "subjects": [{"kind": "ServiceAccount", "name": sa, "namespace": NS_INFRA}]}]
        else:
            for ns in (NS_INFRA, NS_APP):
                rbac += [{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": sa, "namespace": ns, "labels": lab}, "rules": rules},
                         {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": sa, "namespace": ns, "labels": lab},
                          "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": sa},
                          "subjects": [{"kind": "ServiceAccount", "name": sa, "namespace": NS_INFRA}]}]
    write(f"{CH}/rbac/rbac.yaml", rbac, header="# GÉNÉRÉ par tools/gen_podtato_chaos.py : union des permissions déclarées par les faults utilisées (moindre privilège, jamais cluster-admin).\n", multi=True)

    # ---- probes : source déclarative des probes ChaosCenter (lue par le publisher : addProbe/updateProbe)
    write(f"{CH}/probes/podtato-probes.yaml", {"apiVersion": "v1", "kind": "ConfigMap",
          "metadata": {"name": "podtato-probes", "namespace": NS_INFRA, "labels": {**lab, "chaos-lab/role": "probe-definitions"}},
          "data": {k: yaml.safe_dump(v, sort_keys=False, allow_unicode=True) for k, v in PROBES.items()}})

    # ---- kustomization
    write(f"{CH}/kustomization.yaml", {
        "apiVersion": "kustomize.config.k8s.io/v1beta1", "kind": "Kustomization",
        "resources": ["rbac/rbac.yaml", "probes/podtato-probes.yaml", "publisher/publisher.yaml"] + sorted(resources),
        "commonAnnotations": {"argocd.argoproj.io/sync-wave": "10",   # après l'application métier
                              "argocd.argoproj.io/sync-options": "SkipDryRunOnMissingResource=true"},
        "generatorOptions": {"disableNameSuffixHash": True},
        "configMapGenerator": [{"name": "podtato-chaos-publisher-script", "namespace": NS_INFRA, "files": ["publisher/publish.py"],
                                "options": {"labels": lab}}]})

    # ---- inventaire documentaire
    os.makedirs(os.path.join(ROOT, "docs/inventory"), exist_ok=True)
    inv = {"environment": {"runtime": RUNTIME, "targetWorker": WORKER, "dnsServiceIP": CL["dnsServiceIP"],
                           "topology": CL["topology"]},
           "faults": {"used": sorted(used_faults), "notApplicable": NOT_APPLICABLE}, "experiments": catalog}
    json.dump(inv, open(os.path.join(ROOT, "docs/inventory/podtato-experiments.json"), "w", encoding="utf-8"), indent=1, ensure_ascii=False)
    rows = ["# Catalogue des expériences Podtato-head (généré)", "",
            "Généré par `tools/gen_podtato_chaos.py` depuis `examples/podtato-head/chaos/environment.yaml` (faits découverts par `tools/discover_env.py`). "
            "Détail complet (tous les paramètres) : `podtato-experiments.json` et annotations `chaos-lab/*` des WorkflowTemplate.", "",
            f"{len(catalog)} expériences : " + ", ".join(f"{c} = {sum(1 for x in catalog if x['category'] == c)}" for c in ("workloads", "network", "infrastructure", "composed")) + ".", "",
            "| Expérience | Catégorie | Fault(s) | Cible | Intensité | Durée | Risque | Confirmation |", "|---|---|---|---|---|---|---|---|"]
    for x in catalog:
        rows.append(f"| {x['experiment']} | {x['category']} | {', '.join(x['faults'])} | {x['target-workload']} | {x['intensity']} | {x['duration']} | {x['risk']} | {'oui' if x['requires-confirmation'] else 'non'} |")
    rows += ["", "## Faults Kubernetes natives non exploitées", "", "| Fault | Raison |", "|---|---|"]
    rows += [f"| {k} | {v} |" for k, v in sorted(NOT_APPLICABLE.items())]
    open(os.path.join(ROOT, "docs/inventory/podtato-experiments.md"), "w", encoding="utf-8", newline="\n").write("\n".join(rows) + "\n")
    print(f"{len(catalog)} expériences ({len(singles)} unitaires, {len(catalog) - len(singles)} composées) ; "
          f"{len(used_faults)} faults exploitées, {len(NOT_APPLICABLE)} non applicables sur {len(natives)} faults Kubernetes natives")


if __name__ == "__main__":
    main()
