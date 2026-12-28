# Litmus Core sans ChaosCenter

Ce pack optionnel reste hors du graphe Argo CD. Les 29 moteurs sont arrêtés dans Git.
Il faut un opérateur Litmus 3.30.0 surveillant `litmus`, ses CRD, un compte de service
existant dans ce namespace et Podtato-Head dans `podtato-head`. Aucun Secret, compte,
droit RBAC ou composant du portail n'est créé. Les fichiers de `../chaos` restent
indépendants. Les neuf fautes d'infrastructure sont exclues de ce pack.

## Préparer depuis la racine du dépôt

PowerShell 7, Python 3.10+ avec PyYAML 6 et kubectl. Sur un poste connecté,
préparer le cache une fois. Le rendu suivant fonctionne hors ligne avec le tarball
chaos-charts dans le cache du lab. Le SHA-256 est contrôlé avant lecture.

```powershell
pwsh ./lab.ps1 deps -All
$pack = 'examples/podtato-head/headless'
python "$pack/test_render.py"
python "$pack/render.py" --check
python "$pack/render.py" --service-account podtato-chaos --label team=sre
```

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
| [ce-01-single-pod-loss](engines/ce-01-single-pod-loss.yaml) | `pod-delete` |
| [ce-02-single-replica-loss](engines/ce-02-single-replica-loss.yaml) | `pod-delete` |
| [ce-03-partial-replica-loss](engines/ce-03-partial-replica-loss.yaml) | `pod-delete` |
| [ce-04-full-replica-loss](engines/ce-04-full-replica-loss.yaml) | `pod-delete` |
| [ce-05-repeated-pod-loss](engines/ce-05-repeated-pod-loss.yaml) | `pod-delete` |
| [ce-06-dependency-loss](engines/ce-06-dependency-loss.yaml) | `pod-delete` |
| [ce-07-entrypoint-loss](engines/ce-07-entrypoint-loss.yaml) | `pod-delete` |
| [ce-08-network-isolation](engines/ce-08-network-isolation.yaml) | `pod-network-partition` |
| [ce-09-cpu-saturation](engines/ce-09-cpu-saturation.yaml) | `pod-cpu-hog-exec` |
| [ce-10-memory-pressure](engines/ce-10-memory-pressure.yaml) | `pod-memory-hog-exec` |
| [ce-11-capacity-reduction](engines/ce-11-capacity-reduction.yaml) | `pod-autoscaler` |
| [ce-12-capacity-increase](engines/ce-12-capacity-increase.yaml) | `pod-autoscaler` |
| [ce-13-slow-dependency](engines/ce-13-slow-dependency.yaml) | `pod-network-latency` |
| [ce-14-unstable-network](engines/ce-14-unstable-network.yaml) | `pod-network-loss` |
| [ce-15-bandwidth-reduction](engines/ce-15-bandwidth-reduction.yaml) | `pod-network-rate-limit` |
| [ce-16-dns-failure](engines/ce-16-dns-failure.yaml) | `pod-dns-error` |
| [ce-17-http-503](engines/ce-17-http-503.yaml) | `pod-http-status-code` |
| [ce-18-http-timeout](engines/ce-18-http-timeout.yaml) | `pod-http-latency` |
| [ce-19-connection-reset](engines/ce-19-connection-reset.yaml) | `pod-http-reset-peer` |
| [ce-20-container-kill-hat](engines/ce-20-container-kill-hat.yaml) | `container-kill` |
| [ce-21-pod-cpu-hog-hat](engines/ce-21-pod-cpu-hog-hat.yaml) | `pod-cpu-hog` |
| [ce-22-pod-memory-hog-left-arm](engines/ce-22-pod-memory-hog-left-arm.yaml) | `pod-memory-hog` |
| [ce-23-pod-network-corruption-hat](engines/ce-23-pod-network-corruption-hat.yaml) | `pod-network-corruption` |
| [ce-24-pod-network-duplication-hat](engines/ce-24-pod-network-duplication-hat.yaml) | `pod-network-duplication` |
| [ce-25-pod-dns-spoof-entry](engines/ce-25-pod-dns-spoof-entry.yaml) | `pod-dns-spoof` |
| [ce-26-pod-http-modify-body-hat](engines/ce-26-pod-http-modify-body-hat.yaml) | `pod-http-modify-body` |
| [ce-27-pod-http-modify-header-hat](engines/ce-27-pod-http-modify-header-hat.yaml) | `pod-http-modify-header` |
| [ce-28-disk-fill-right-leg](engines/ce-28-disk-fill-right-leg.yaml) | `disk-fill` |
| [ce-29-pod-io-stress-right-leg](engines/ce-29-pod-io-stress-right-leg.yaml) | `pod-io-stress` |
