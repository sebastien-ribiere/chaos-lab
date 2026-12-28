# Litmus Core sans ChaosCenter

Ce pack optionnel reste hors du graphe Argo CD. Les 29 moteurs sont arrêtés dans Git.
Il faut un opérateur Litmus 3.30.0 surveillant `litmus`, ses CRD, un compte de service
existant dans ce namespace et Podtato-Head dans `podtato-head`. Aucun Secret, compte,
droit RBAC ou composant du portail n'est créé. Les fichiers de `../chaos` restent
indépendants. Les neuf fautes d'infrastructure sont exclues de ce pack.

## Rendre un scénario avec Helm

Le [chart](Chart.yaml) lit directement les fichiers `engines/` et `experiments/`.
Le rendu sélectionne un seul moteur et conserve ses sondes. Il reste arrêté par
défaut. Les commandes ci-dessous affichent les ressources sans les appliquer.
Elles s'exécutent depuis la racine du dépôt avec PowerShell 7 et Helm 3.17.3.

```powershell
$pack = 'examples/podtato-head/headless'
helm template demo $pack -n litmus -f "$pack/scenarios/label.yaml" -f "$pack/scenarios/labels.yaml"
```

| Mode | Sélection | Disponibilité |
|---|---|---|
| [label](scenarios/label.yaml) par défaut | Litmus sélectionne à l'exécution selon le composant du scénario. Aucun TARGET_PODS. | 29 scénarios, rendu Argo CD possible |
| [explicit](scenarios/explicit.yaml) | Liste de noms dédupliqués dans TARGET_PODS. Vérifier soi-même que chaque pod appartient à la cible. | 26 scénarios, rendu hors ligne |
| [service](scenarios/service.yaml) | Helm cherche un backend prêt à l'instant du rendu. | 26 scénarios, connexion API obligatoire |

CE-08 (partition réseau) et CE-11/12 (nombre de réplicas) n'acceptent que
`label`. Le moteur CE-01 vise 50 % des pods éligibles de hat, soit un sur deux
si deux réplicas sont présents. Les hypothèses des scénarios supposent le mode
label. Une cible nommée modifie le périmètre et peut disparaître après la première
suppression. Pour les suppressions répétées de CE-05, conserver le mode label.

### Choisir le scénario et la stratégie

```powershell
# Remplacer les deux noms fictifs par des pods du composant hat.
helm template demo $pack -n litmus --set target.mode=explicit --set-string 'target.pods[0]=hat-a,target.pods[1]=hat-b'

# Résoudre le Service du frontal de CE-07 sur une instance dédiée.
$instance = 'chaos-lab'
helm template demo $pack -n litmus --set scenario=ce-07-entrypoint-loss -f "$pack/scenarios/service.yaml" --dry-run=server --kubeconfig ".work/instances/$instance/kubeconfig" --kube-context $instance
```

Le nom du Service est celui du composant sauf surcharge de `target.service`.
L'identité Helm doit pouvoir lister les EndpointSlices et lire les pods dans
`podtato-head`. Le helper trie les noms des références Pod prêtes hors terminaison,
puis vérifie les labels du premier pod. Une incohérence ou une cible absente
interrompt le rendu. Refaire la découverte juste avant le test. Le rendu standard
d'Argo CD n'a pas accès à ces lectures.

### Paramètres

Voir [values.yaml](values.yaml) et [l'exemple de labels](scenarios/labels.yaml).
Les labels spécifiques du moteur, du runner, de l'expérience et du Job priment
sur les labels communs. `target.labels` ajoute des contraintes à la sélection du
composant. `engine.env` et `experiment.defaults` modifient les variables par nom.
Utiliser `engine.serviceAccount` pour le compte existant. `experiment.image` ne
change que l'image du Job. Contrôler les images des helpers séparément.

Si l'expérience existe déjà, ajouter `--set experiment.create=false` pour éviter
de gérer la même ressource depuis deux releases. Le namespace de la release doit
être celui de Litmus. Garder `engine.state=stop` dans Git et déclencher manuellement
après revue. Les scripts Python existants restent indépendants de ces valeurs Helm.

### Vérification hors ligne

```powershell
helm lint $pack --strict
python "$pack/test_helm.py"
```

Les tests comparent les ressources rendues aux sources, puis interrogent une API
simulée sur la boucle locale avec un kubeconfig temporaire. Ils ne testent ni
l'admission sur le cluster ni l'injection réelle.

## Personnaliser une expérience

Les [22 ChaosExperiments du lab](experiments/) sont des ressources complètes, écrites
pour les Deployments Podtato-Head. Aucune génération ni dépendance à ChaosCenter
pour lire et modifier les fichiers. Utiliser les liens du tableau en fin de page.

Exemple pour perdre un seul pod du chapeau sur deux réplicas prêts :

- [pod-delete.yaml](experiments/pod-delete.yaml) définit l'image du Job, ses labels
  sous `spec.definition.labels`, les permissions déclarées et les valeurs par défaut.
  Cette définition est commune aux moteurs CE-01 à CE-07.
- [CE-01](engines/ce-01-single-pod-loss.yaml) choisit `hat` dans `spec.appinfo`.
  Les valeurs dans `spec.experiments[0].spec.components.env` ont priorité. Pour
  CE-01, `CHAOS_INTERVAL=10` remplace la valeur commune de 15 secondes.
  Pour changer un seul test, éditer ce moteur. Pour hériter d'une valeur commune,
  retirer sa surcharge du moteur en conservant la durée explicite contrôlée par le rendu.
- Les labels du runner sont sous `spec.components.runner.runnerLabels` dans le moteur.
  En cas de registre interne, vérifier aussi `LIB_IMAGE`, les images auxiliaires
  et la configuration de l'opérateur. Les permissions déclarées sont adaptées au
  lab et restent à qualifier. Elles ne créent aucun RoleBinding.

## Préparer depuis la racine du dépôt

Pour utiliser directement les deux YAML, prendre les chemins sous `$pack` au lieu
de `.work/headless` dans les commandes ci-dessous. Le rendu facultatif (Python 3.10+
et PyYAML 6) valide les associations et applique les paramètres communs hors ligne.

```powershell
$pack = 'examples/podtato-head/headless'
python "$pack/test_render.py"
python "$pack/render.py" --check
python "$pack/render.py" --service-account podtato-chaos --label team=sre
```

L'option `--upstream` reprend les définitions du catalogue officiel après
`pwsh ./lab.ps1 deps -All` et vérification SHA-256. Elle ignore les personnalisations
de `experiments/`. Les deux modes réécrivent le même répertoire de sortie.
Conserver les modifications dans les sources Git.

Le rendu écrit un fichier par ressource dans `.work/headless/{experiments,engines}`.
Adapter le compte et répéter `--label` selon les règles locales. Ces labels ciblent
le runner et la définition du Job. Contrôler séparément les helpers à l'admission.
Le rendu conserve les noms officiels des expériences. Si elles existent déjà,
comparer leurs images et permissions et les réutiliser sans écraser celles d'Argo CD.
Vérifier l'accès aux images docker.io et aux images auxiliaires du catalogue.

## Exécuter un seul scénario

Depuis la racine, remplacer le nom de l'instance par celui du lab dédié.
Le premier scénario exige deux pods hat prêts. Vérifier la cible, le contexte,
les permissions de la définition et la présence du champ runnerLabels.
Les commandes de création échouent si le nom existe déjà.

```powershell
$instance = 'chaos-lab'
$k = @('--kubeconfig', ".work/instances/$instance/kubeconfig", '--context', $instance)
$name = 'ce-01-single-pod-loss'
$engine = ".work/headless/engines/$name.yaml"
$fault = '.work/headless/experiments/pod-delete.yaml'
kubectl @k explain chaosengine.spec.components.runner.runnerLabels
kubectl @k -n litmus get sa podtato-chaos
kubectl @k -n podtato-head get pods -l app.kubernetes.io/component=podtato-head-hat
kubectl @k create --dry-run=server -f $fault
kubectl @k create --dry-run=server -f $engine
# Seulement si pod-delete est absent
kubectl @k create -f $fault
kubectl @k create -f $engine
kubectl @k -n litmus get chaosengine $name -o yaml
```

Après revue du moteur arrêté, démarrer explicitement hors réconciliation automatique.
Le dry-run ne vérifie pas l'admission des futurs Jobs et helpers.

```powershell
kubectl @k -n litmus patch chaosengine $name --type merge -p '{"spec":{"engineState":"active"}}'
kubectl @k -n litmus get pods -l "chaos-lab/scenario=$name" --show-labels
kubectl @k -n litmus get chaosresult "$name-pod-delete" -o yaml
```

Arrêt demandé à l'opérateur, y compris si un seuil de service est dépassé.

```powershell
kubectl @k -n litmus patch chaosengine $name --type merge -p '{"spec":{"engineState":"stop"}}'
kubectl @k -n podtato-head get deploy,pods,networkpolicies
kubectl @k -n litmus get jobs,pods
```

Attendre la restauration, vérifier les réplicas et les flux, puis archiver le
ChaosResult et les métriques. Les Jobs sont conservés pour diagnostic. Examiner les
ressources de cette exécution avant nettoyage. Ne pas réappliquer un dossier entier.

## Interpréter le résultat

Chaque manifeste contient une hypothèse et le profil attendu. CE-02 exige
`fragile` (un réplica), les autres `resilient` (deux). Ces préconditions sont
à vérifier manuellement. Les sondes SOT, Continuous et EOT vérifient le frontal.
Un HTTP 200 sur / ne prouve ni l'injection ni le bon rendu des parties SVG.
Comparer le trafic avant, pendant et après avec les erreurs, le p95, les événements
et le délai de retour à Ready. Sans preuve de perturbation, conclure « non concluant ».

- CE-01 à 07. Vérifier les UID remplacés et la durée de l'interruption.
- CE-08. Contrôler l'isolation réelle de hat avec le CNI et les règles additives.
- CE-09 et 10. Vérifier pods/exec et les outils dans l'image (shell, md5sum ou dd,
  commandes de nettoyage). Une image minimale peut rendre ces tests inapplicables.
- CE-11 et 12. Vérifier le scope Cluster du catalogue, les droits sur les workloads,
  le HPA et le self-heal Argo. Confirmer le retour à deux réplicas.
- CE-13 à 27. Valider les helpers, containerd et son socket, les ports et le trafic
  HTTP en clair selon la faute. Comparer directement les en-têtes et le SVG pour
  les mutations. Les 3 s de CE-18 doivent dépasser le timeout de la dépendance.
- CE-28 et 29. Utiliser un lab jetable avec quota et marge disque contrôlés.
  Vérifier la libération de l'espace et l'absence de DiskPressure.

## Correspondance des moteurs et des expériences

| Moteur arrêté | ChaosExperiment |
|---|---|
| [ce-01-single-pod-loss](engines/ce-01-single-pod-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-02-single-replica-loss](engines/ce-02-single-replica-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-03-partial-replica-loss](engines/ce-03-partial-replica-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-04-full-replica-loss](engines/ce-04-full-replica-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-05-repeated-pod-loss](engines/ce-05-repeated-pod-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-06-dependency-loss](engines/ce-06-dependency-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-07-entrypoint-loss](engines/ce-07-entrypoint-loss.yaml) | [pod-delete](experiments/pod-delete.yaml) |
| [ce-08-network-isolation](engines/ce-08-network-isolation.yaml) | [pod-network-partition](experiments/pod-network-partition.yaml) |
| [ce-09-cpu-saturation](engines/ce-09-cpu-saturation.yaml) | [pod-cpu-hog-exec](experiments/pod-cpu-hog-exec.yaml) |
| [ce-10-memory-pressure](engines/ce-10-memory-pressure.yaml) | [pod-memory-hog-exec](experiments/pod-memory-hog-exec.yaml) |
| [ce-11-capacity-reduction](engines/ce-11-capacity-reduction.yaml) | [pod-autoscaler](experiments/pod-autoscaler.yaml) |
| [ce-12-capacity-increase](engines/ce-12-capacity-increase.yaml) | [pod-autoscaler](experiments/pod-autoscaler.yaml) |
| [ce-13-slow-dependency](engines/ce-13-slow-dependency.yaml) | [pod-network-latency](experiments/pod-network-latency.yaml) |
| [ce-14-unstable-network](engines/ce-14-unstable-network.yaml) | [pod-network-loss](experiments/pod-network-loss.yaml) |
| [ce-15-bandwidth-reduction](engines/ce-15-bandwidth-reduction.yaml) | [pod-network-rate-limit](experiments/pod-network-rate-limit.yaml) |
| [ce-16-dns-failure](engines/ce-16-dns-failure.yaml) | [pod-dns-error](experiments/pod-dns-error.yaml) |
| [ce-17-http-503](engines/ce-17-http-503.yaml) | [pod-http-status-code](experiments/pod-http-status-code.yaml) |
| [ce-18-http-timeout](engines/ce-18-http-timeout.yaml) | [pod-http-latency](experiments/pod-http-latency.yaml) |
| [ce-19-connection-reset](engines/ce-19-connection-reset.yaml) | [pod-http-reset-peer](experiments/pod-http-reset-peer.yaml) |
| [ce-20-container-kill-hat](engines/ce-20-container-kill-hat.yaml) | [container-kill](experiments/container-kill.yaml) |
| [ce-21-pod-cpu-hog-hat](engines/ce-21-pod-cpu-hog-hat.yaml) | [pod-cpu-hog](experiments/pod-cpu-hog.yaml) |
| [ce-22-pod-memory-hog-left-arm](engines/ce-22-pod-memory-hog-left-arm.yaml) | [pod-memory-hog](experiments/pod-memory-hog.yaml) |
| [ce-23-pod-network-corruption-hat](engines/ce-23-pod-network-corruption-hat.yaml) | [pod-network-corruption](experiments/pod-network-corruption.yaml) |
| [ce-24-pod-network-duplication-hat](engines/ce-24-pod-network-duplication-hat.yaml) | [pod-network-duplication](experiments/pod-network-duplication.yaml) |
| [ce-25-pod-dns-spoof-entry](engines/ce-25-pod-dns-spoof-entry.yaml) | [pod-dns-spoof](experiments/pod-dns-spoof.yaml) |
| [ce-26-pod-http-modify-body-hat](engines/ce-26-pod-http-modify-body-hat.yaml) | [pod-http-modify-body](experiments/pod-http-modify-body.yaml) |
| [ce-27-pod-http-modify-header-hat](engines/ce-27-pod-http-modify-header-hat.yaml) | [pod-http-modify-header](experiments/pod-http-modify-header.yaml) |
| [ce-28-disk-fill-right-leg](engines/ce-28-disk-fill-right-leg.yaml) | [disk-fill](experiments/disk-fill.yaml) |
| [ce-29-pod-io-stress-right-leg](engines/ce-29-pod-io-stress-right-leg.yaml) | [pod-io-stress](experiments/pod-io-stress.yaml) |
