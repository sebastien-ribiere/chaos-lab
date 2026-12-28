# Litmus Core sans ChaosCenter

**Fiche terrain • Kubernetes / PowerShell • LitmusChaos 3.30.0**

> Cette procédure concerne un cluster de test externe autorisé. Elle ne modifie aucun module du lab. Utiliser une console dédiée avec un kubeconfig et un contexte explicitement fournis. Pour une instance du lab, utiliser son kubeconfig isolé et son nom d’instance. Les fichiers générés doivent rester hors Git public.

~~~powershell
$cfg = Read-Host 'Chemin absolu du kubeconfig dedie'
$ctx = Read-Host 'Contexte explicitement autorise'
if (-not $ctx -or -not [IO.Path]::IsPathRooted($cfg) -or -not (Test-Path -LiteralPath $cfg -PathType Leaf)) { throw 'Configuration invalide' }
kubectl --kubeconfig $cfg --context $ctx config view --minify -o 'jsonpath={.clusters[0].name}'
~~~

Vérifier le cluster affiché. Répéter ce bloc dans chaque console avant les lectures. N’utiliser que des configurations de confiance.

Objectif : établir jusqu’où le SI permet d’aller sur une expérience Podtato-Head. Aucune commande ne nécessite Helm local, le CLI Argo CD ou Internet. Les images doivent déjà être accessibles depuis le cluster. Les deux modèles figurent en annexe. Conserver les preuves dans le SI.

## 0 — Qui écrit réellement dans Kubernetes ?

| Geste habituel | Identité qui écrit et décision |
|---|---|
| Je modifie Git puis je clique sur Sync dans Argo CD | Argo CD applique avec son identité de destination. Vérifier le projet puis suivre les étapes 1 à 8. |
| Je pousse le commit et le cluster change seul | Identifier le réconciliateur et sa politique. Ne pas publier de moteur actif dans un chemin automatiquement synchronisé. Demander une application de test à synchronisation manuelle ou une exécution ponctuelle encadrée. |
| Je lance kubectl apply, Argo CD me sert à observer | Le contexte kubectl écrit. Les permissions de lecture ne suffisent pas. Recontrôler à l’étape 1. Si refus confirmé, préparer les fichiers et faire exécuter les étapes d’écriture par l’équipe habilitée. |
| Un pipeline ou un collègue applique le rendu | Identifier le compte, le namespace, la procédure d’arrêt et la personne disponible pendant le test. Même règle de non-rejeu. |

Un commit seul ne déploie rien sans acteur de synchronisation. Une application Argo qui référence déjà des Secrets ou ServiceAccounts refusés peut échouer indépendamment du test. Ne pas relancer tout le chart pour tester deux objets. Si aucun chemin isolé n’est autorisé, remettre les deux manifests à la plateforme.

**Arrêt immédiat** en cas de doute sur le contexte, de production non autorisée, de changement concurrent, de cible ambiguë ou de procédure d’arrêt indisponible. Ne pas emprunter l’identité d’un ServiceAccount. Aucun changement de RBAC, de politique, de MongoDB ou de portail dans cette procédure.

## 1 — Établir le périmètre en lecture seule

Exécuter les blocs dans la même console PowerShell. Utiliser le namespace Podtato-Head indiqué par son application Argo CD. Les commandes de lecture peuvent retourner Forbidden. Conserver le message et l’identité concernée.

~~~powershell
$ns = Read-Host 'Namespace surveille par Litmus'
if (-not $ns) { throw 'Namespace vide' }
$appns = Read-Host 'Namespace reel de Podtato-Head'
if (-not $appns) { throw 'Namespace vide' }
kubectl --kubeconfig $cfg --context $ctx config view --minify -o 'jsonpath={.clusters[0].name}'
kubectl --kubeconfig $cfg --context $ctx api-resources --api-group=litmuschaos.io
kubectl --kubeconfig $cfg --context $ctx get deployments -n $ns
kubectl --kubeconfig $cfg --context $ctx get pods -n $ns -o 'custom-columns=NAME:.metadata.name,SA:.spec.serviceAccountName,IMAGES:.spec.containers[*].image'
kubectl --kubeconfig $cfg --context $ctx get chaosengines,chaosexperiments,chaosresults -n $ns
kubectl --kubeconfig $cfg --context $ctx get deployments -n $appns --show-labels
kubectl --kubeconfig $cfg --context $ctx get pods -n $appns --show-labels
kubectl --kubeconfig $cfg --context $ctx get services -n $appns
$op = Read-Host 'Deployment du chaos-operator, pas le monitor'
kubectl --kubeconfig $cfg --context $ctx get deployment $op -n $ns -o yaml |
  Select-String 'WATCH_NAMESPACE|OPERATOR_MODE|RUNNER_IMAGE|serviceAccountName:|image:' -Context 0,4
kubectl --kubeconfig $cfg --context $ctx logs -n $ns deployment/$op --tail=60
foreach ($r in 'chaosexperiments.litmuschaos.io','chaosengines.litmuschaos.io') {
  foreach ($v in 'get','create','patch','update','delete') {
    Write-Host "$v $r"
    kubectl --kubeconfig $cfg --context $ctx auth can-i $v $r -n $ns
  }
}
kubectl --kubeconfig $cfg --context $ctx auth can-i list chaosresults.litmuschaos.io -n $ns
~~~

Attendu : API v1alpha1 disponible pour les trois types, opérateur prêt, namespace du moteur surveillé. Si WATCH_NAMESPACE est fourni par fieldRef metadata.namespace, il s’agit du namespace du pod opérateur. Si vide, indirect ou absent, confirmer le périmètre réel avec la plateforme. Running seul ne prouve aucune réconciliation. En cas de version différente, vérifier la compatibilité des modèles avant écriture.

Les deux objets Litmus et le compte d’expérience seront dans $ns. Le champ appns désigne la cible. Si les namespaces diffèrent, confirmer que cette configuration Litmus et les autorisations du compte d’expérience couvrent la cible. Ne pas déplacer le moteur dans le namespace applicatif pour tenter de résoudre un refus. Si les deux namespaces coïncident, conserver les deux variables.

**Si tes droits sont refusés et que tu appliques toi-même**, poursuivre les lectures et la préparation hors dépôt. Passer par l’équipe habilitée pour les écritures. Un dry-run serveur sous ton identité ne teste pas celle du déployeur.

## 2 — Vérifier le chemin de livraison et préparer l’arrêt

Dans l’IHM Argo CD, relever l’application, le projet, le dépôt, la révision, le chemin, la destination et les options de synchronisation. Vérifier dans le projet Argo CD les destinations et les autorisations des deux kinds du groupe litmuschaos.io, notamment namespaceResourceWhitelist et namespaceResourceBlacklist. Si tu ne peux pas les voir, demander confirmation. Ces règles concernent le chemin Argo. L’admission Kubernetes reste indépendante.

Pour le test actif, utiliser un chemin dédié sans auto-sync, self-heal, synchronisation planifiée ou autre acteur susceptible de rejouer le manifeste. Ne pas modifier les réglages partagés sans validation. Préparer à l’avance le rendu stop et nommer la personne habilitée à l’appliquer immédiatement. Si une revue Git prend plusieurs minutes et qu’aucun arrêt direct approuvé n’existe, rester au test passif.

**Message prêt à transmettre à la plateforme**

> Pour le POC Podtato-Head, pouvez-vous confirmer le namespace observé par le chaos-operator, l’identité habilitée à créer et modifier ChaosExperiment et ChaosEngine, ainsi que le ServiceAccount autorisé pour le runner dans le namespace Litmus ? Merci de vérifier ses droits sur les Jobs, les résultats Litmus et la cible dans le namespace applicatif, avec suppression d’un seul pod de démonstration. Pouvez-vous valider les images chaos-runner et go-runner 3.30.0, l’admission des pods générés et assurer l’arrêt immédiat par passage du moteur à stop pendant le créneau convenu ? Premier essai limité à la définition et à un moteur arrêté.

Le champ permissions du catalogue décrit des droits, sans les accorder. Il inclut des opérations larges, dont pods/exec et deletecollection. Ne pas convertir cette liste automatiquement en Role. Examiner séparément opérateur, runner et cible. Le compte du pod opérateur ne détermine pas celui à employer pour l’expérience.

## 3 — Choisir un seul pod de démonstration

Choisir un composant secondaire, par exemple un bras, géré par un Deployment stable. Éviter le point d’entrée. Utiliser une paire clé=valeur spécifique constatée sur les pods. Vérifier la chaîne Pod → ReplicaSet → Deployment.

~~~powershell
$dep = Read-Host 'Deployment cible'
$sel = Read-Host 'Label unique du composant, cle=valeur'
if ($sel -notmatch '^[A-Za-z0-9._/-]+=[A-Za-z0-9._-]+$') { throw 'Selecteur invalide' }
kubectl --kubeconfig $cfg --context $ctx get deployment $dep -n $appns -o wide
kubectl --kubeconfig $cfg --context $ctx rollout status deployment/$dep -n $appns --timeout=30s
kubectl --kubeconfig $cfg --context $ctx get pods -n $appns -l $sel -o wide
$pod = Read-Host 'Nom exact du seul pod autorise'
function Test-LitmusTarget {
  $p = kubectl --kubeconfig $cfg --context $ctx get pod $pod -n $appns -o json | ConvertFrom-Json
  if (-not $p.metadata.uid -or $p.metadata.deletionTimestamp) { throw 'Pod absent ou en suppression' }
  $pair = $sel.Split('=')
  if ($p.metadata.labels.($pair[0]) -cne $pair[1]) { throw 'Label incorrect' }
  $owner = $p.metadata.ownerReferences | Where-Object { $_.controller }
  if ($owner.kind -ne 'ReplicaSet') { throw 'Proprietaire inattendu' }
  $rs = kubectl --kubeconfig $cfg --context $ctx get replicaset $owner.name -n $appns -o json | ConvertFrom-Json
  $parent = $rs.metadata.ownerReferences | Where-Object { $_.controller }
  if ($rs.metadata.uid -ne $owner.uid -or $parent.kind -ne 'Deployment' -or $parent.name -cne $dep) { throw 'Mauvais Deployment' }
  if (-not ($p.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' })) { throw 'Pod non pret' }
  return $p.metadata.uid
}
$uidAvant = Test-LitmusTarget
$uidAvant
~~~

En cas d’erreur ne pas poursuivre. Si plusieurs composants correspondent au label, le remplacer. Vérifier que le Deployment est stable et que le propriétaire de l’application accepte l’impact, notamment si une seule réplique existe. Respecter les annotations d’autorisation requises localement. Le guide ne désactive aucun contrôle d’adhésion.

## 4 — Produire les deux fichiers hors du chemin Git synchronisé

Copier [01-experiment.yaml.in](01-experiment.yaml.in) et [02-engine.yaml.in](02-engine.yaml.in) dans un dossier de travail autorisé hors dépôt, puis y ouvrir PowerShell 7. Avec le HTML seul, copier les deux annexes YAML dans les fichiers .in indiqués, en UTF-8. Utiliser l’image go-runner validée par la plateforme, avec son chemin de registre complet. Ne pas confondre avec chaos-runner utilisé par l’opérateur.

~~~powershell
$sa = Read-Host 'ServiceAccount experience confirme par la plateforme'
$image = Read-Host 'Image go-runner 3.30.0 approuvee, registre inclus'
$run = 'poc-podtato-' + (Get-Date -Format 'yyyyMMddHHmmss')
$vars = @{
  '__NS__'=$ns; '__APPNS__'=$appns; '__SA__'=$sa; '__IMAGE_GO_RUNNER__'=$image
  '__RUN__'=$run; '__SELECTOR__'=$sel; '__POD__'=$pod
}
$out = Join-Path (Get-Location) $run
New-Item -ItemType Directory -Path $out -ErrorAction Stop | Out-Null
foreach ($name in '01-experiment','02-engine') {
  $s = Get-Content -LiteralPath "./$name.yaml.in" -Raw -Encoding UTF8 -ErrorAction Stop
  foreach ($key in $vars.Keys) {
    $val = [string]$vars[$key]
    if ($val -notmatch '^[A-Za-z0-9._/@:=+-]+$') { throw "Valeur invalide $key" }
    $s = $s.Replace($key,$val)
  }
  if ($s -match '__[A-Z_]+__') { throw 'Variable restante' }
  [IO.File]::WriteAllText((Join-Path $out "$name.yaml"),$s,[Text.UTF8Encoding]::new($false))
}
$expFile = Join-Path $out '01-experiment.yaml'
$stopFile = Join-Path $out '02-engine.yaml'
Get-Content $expFile,$stopFile
Write-Host "Dossier $out / Moteur $run"
~~~

Les deux modèles fixent TARGET_PODS au même pod. Après tout remplacement, régénérer les deux fichiers pour un nouvel essai autorisé. Si l’environnement ne fusionne pas ces paramètres comme prévu, arrêter et analyser. Ne jamais retirer TARGET_PODS pour faire passer le test. L’expérience du catalogue est nommée pod-delete. Vérifier avant publication qu’aucun moteur existant ne la référence et qu’aucune définition homonyme n’est déjà gérée. En cas de collision, ne rien écraser et faire examiner la définition en place.

## 5 — Deux livraisons passives distinctes

**Chemin Git manuel.** Dans le dépôt de déploiement, si chart/ est bien la racine Helm rendue par l’application, placer uniquement le premier YAML sous chart/templates/poc-pod-delete.yaml. Si le déployeur consomme un répertoire de YAML brut, utiliser son chemin déclaré. Pour Kustomize, ajouter le fichier aux resources. Ne pas copier le kit, les .in ou les deux fichiers en bloc. Laisser les charts vendorisés intacts. Vérifier le diff Git et le rendu effectif avant chaque synchronisation. Ne pas publier de Secret, ServiceAccount ou RBAC. Si Argo sert uniquement à observer, attendre ou déclencher la procédure de livraison habituelle. Si Argo applique, contrôler le diff, sélectionner uniquement l’objet souhaité si possible, sans Force, Replace ni Prune. Si le projet rejette déjà le rendu global, utiliser le chemin isolé validé à l’étape 2.

**Chemin kubectl uniquement si c’est le mode d’écriture autorisé**, sous l’identité habilitée, sans autre gestionnaire concurrent. Pour chaque objet, faire le dry-run puis appliquer seulement après succès et revue. Ne pas cumuler les chemins.

~~~powershell
kubectl --kubeconfig $cfg --context $ctx apply --dry-run=server -n $ns -f $expFile
if ($LASTEXITCODE -ne 0) { throw 'Refus definition' }
kubectl --kubeconfig $cfg --context $ctx apply -n $ns -f $expFile
~~~

**Contrôle 1, tous chemins.** Vérifier l’image et le namespace. Aucun nouveau runner attendu. Si interdit, consigner le motif exact et arrêter.

~~~powershell
kubectl --kubeconfig $cfg --context $ctx get chaosexperiment pod-delete -n $ns -o yaml
kubectl --kubeconfig $cfg --context $ctx get chaosengines -n $ns
kubectl --kubeconfig $cfg --context $ctx get jobs,pods -n $ns
~~~

**Deuxième livraison.** Ajouter maintenant le contenu du moteur arrêté sous un second nom, par exemple chart/templates/poc-engine.yaml. Vérifier explicitement engineState: "stop" dans le rendu. Un champ omis peut devenir actif. Via kubectl autorisé uniquement :

~~~powershell
kubectl --kubeconfig $cfg --context $ctx apply --dry-run=server -n $ns -f $stopFile
if ($LASTEXITCODE -ne 0) { throw 'Refus moteur' }
kubectl --kubeconfig $cfg --context $ctx apply -n $ns -f $stopFile
~~~

~~~powershell
kubectl --kubeconfig $cfg --context $ctx get chaosengine $run -n $ns -o yaml
kubectl --kubeconfig $cfg --context $ctx get jobs,pods -n $ns
kubectl --kubeconfig $cfg --context $ctx get events -n $ns --sort-by=.metadata.creationTimestamp | Select-Object -Last 20
~~~

Attendu : objet stocké avec stop, aucune injection. Un statut vide à ce stade est possible. Cette étape valide l’écriture des objets, sans démontrer la prise en charge active par l’opérateur. Si un runner inattendu apparaît, suivre l’arrêt de l’étape 7.

## 6 — Préparer l’observation avant toute activation

Ouvrir deux autres consoles avec le même contexte. Dans chacune, renseigner à nouveau les variables utiles. Garder la première console pour le pilotage. Prévoir une fenêtre témoin de 30 secondes et au moins 60 secondes d’observation après récupération. Ces durées sont des propositions.

~~~powershell
# Console B
kubectl --kubeconfig $cfg --context $ctx config view --minify -o 'jsonpath={.clusters[0].name}'
$appns = Read-Host 'Namespace Podtato-Head'
$sel = Read-Host 'Meme label que dans la console A'
kubectl --kubeconfig $cfg --context $ctx get pods -n $appns -l $sel -w -o wide
~~~

**Console C.** Utiliser une URL autorisée de l’application qui sollicite le composant visé. Vérifier la réponse saine et choisir un contenu caractéristique de ce composant. Une page HTML statique, un écran SSO ou un HTTP 200 générique ne suffisent pas. Si nécessaire, identifier la requête du membre dans l’onglet Réseau du navigateur. Si aucun accès fonctionnel n’est disponible, faire mesurer depuis un point déjà autorisé ou limiter explicitement le constat à Kubernetes. Ne pas prendre un tunnel directement vers le pod supprimé comme mesure de disponibilité du Service.

~~~powershell
$url = Read-Host 'URL de lecture autorisee, sans secret'
$marque = Read-Host 'Texte litteral attendu dans la reponse saine'
if (-not $marque) { throw 'Marqueur requis' }
$csv = Join-Path (Get-Location) ("mesures-" + (Get-Date -Format yyyyMMddHHmmss) + ".csv")
while ($true) {
  $t = [DateTime]::UtcNow.ToString('o')
  $chrono = [Diagnostics.Stopwatch]::StartNew()
  $code = 0
  $ok = $false
  try {
    $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 3 -MaximumRedirection 0 -ErrorAction Stop
    $code = [int]$resp.StatusCode
    $ok = ($code -eq 200 -and ([string]$resp.Content).Contains($marque))
  } catch {
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
  }
  $chrono.Stop()
  $ligne = [pscustomobject]@{utc=$t; http=$code; fonctionnel=$ok; ms=$chrono.ElapsedMilliseconds}
  $ligne | Export-Csv -LiteralPath $csv -Append -NoTypeInformation -Encoding UTF8
  Write-Host "$t HTTP=$code OK=$ok"
  Start-Sleep -Seconds 1
}
~~~

Ctrl+C termine uniquement la sonde. Le code 0 signifie absence de réponse HTTP exploitable. Si la référence est instable, si le test échoue déjà ou si la sonde n’est pas représentative, ne pas attribuer les erreurs à Litmus. La fréquence réelle dépend du temps de réponse.

## 7 — Exécution unique sous contrôle

**Lire d’abord la procédure d’arrêt.** Exiger l’accord sur le pod nommé, le créneau et l’impact toléré. Exemple de seuil à valider : arrêt dès qu’un second pod est affecté, qu’un composant hors périmètre est touché, que la surveillance est perdue ou que l’indisponibilité dépasse la limite convenue. La suppression déjà effectuée ne peut pas être annulée.

**Arrêt immédiat.** Faire appliquer le manifeste stop conservé par le déployeur habilité. Si kubectl est son chemin autorisé, utiliser la commande ci-dessous. Si seul Git est possible, remettre stop dans le même fichier, livrer immédiatement cette révision et vérifier le champ réel. En cas de refus, appeler l’exploitant prévu. Écarter toute resynchronisation de la révision active. Ne pas attendre le résultat pour arrêter.

~~~powershell
# Uniquement pour le chemin kubectl --kubeconfig $cfg --context $ctx habilite
kubectl --kubeconfig $cfg --context $ctx apply -n $ns -f $stopFile
kubectl --kubeconfig $cfg --context $ctx get chaosengine $run -n $ns -o 'jsonpath={.spec.engineState}'
kubectl --kubeconfig $cfg --context $ctx get pods,jobs -n $ns
kubectl --kubeconfig $cfg --context $ctx get pods -n $appns -l $sel
~~~

Vérifier l’arrêt effectif des traitements, les événements et la récupération applicative. stop est une demande d’arrêt, sans garantie d’effet instantané. Ne pas supprimer le moteur en cours, les finalizers ou le Deployment pour stopper le test.

**Dernière vérification en console A.**

~~~powershell
if (-not $uidAvant -or (Test-LitmusTarget) -ne $uidAvant) { throw 'Cible remplacee' }
$e = kubectl --kubeconfig $cfg --context $ctx get chaosengine $run -n $ns -o json | ConvertFrom-Json
if ($e.spec.engineState -ne 'stop' -or $e.spec.chaosServiceAccount -ne $sa -or $e.spec.appinfo.appns -ne $appns -or $e.spec.appinfo.applabel -ne $sel) { throw 'Moteur inattendu' }
$e.spec.experiments | ConvertTo-Json -Depth 15
[DateTime]::UtcNow.ToString('o')
~~~

Relire le nom du pod et FORCE=false. Vérifier qu’il n’y a qu’une expérience et qu’aucun autre essai n’est en cours. Les paramètres 1 seconde de durée, 10 secondes d’intervalle et un seul pod nommé visent une seule itération par lancement. Ils ne garantissent pas une interruption d’une seconde ni l’absence de rejeu par un autre contrôleur.

**Activation Git manuelle.** Modifier uniquement engineState de "stop" en "active" dans le manifeste du moteur. Contrôler le diff, faire valider, livrer une seule fois. Ne pas synchroniser à nouveau si l’application devient OutOfSync. Dès la fin du traitement, remettre stop dans Git et vérifier le retour à l’état stable. Ne pas synchroniser une révision historique active.

**Alternative kubectl habilitée**, uniquement si cet acteur gère déjà le moteur et si l’accord est acquis. Le fichier arrêté reste inchangé.

~~~powershell
$confirm = Read-Host "Pour lancer une fois, saisir le nom du moteur $run"
if ($confirm -cne $run) { throw 'Annule' }
if ((Test-LitmusTarget) -ne $uidAvant) { throw 'Cible remplacee' }
$texte = Get-Content $stopFile -Raw -Encoding UTF8
if ([regex]::Matches($texte,'engineState: "stop"').Count -ne 1) { throw 'Modele modifie' }
$texte.Replace('engineState: "stop"','engineState: "active"') | kubectl --kubeconfig $cfg --context $ctx apply -n $ns -f -
if ($LASTEXITCODE -ne 0) { throw 'Verifier etat reel avant toute autre action' }
~~~

**Suivi commun.** Répéter les lectures pendant l’exécution. Observer le runner, le Job, le remplacement du pod et le résultat. Si rien ne se passe, diagnostiquer sans relancer.

~~~powershell
kubectl --kubeconfig $cfg --context $ctx get chaosengine $run -n $ns -o yaml
kubectl --kubeconfig $cfg --context $ctx get pods,jobs -n $ns
kubectl --kubeconfig $cfg --context $ctx get chaosresults -n $ns -o 'custom-columns=RESULT:.metadata.name,ENGINE:.spec.engine,PHASE:.status.experimentStatus.phase,VERDICT:.status.experimentStatus.verdict'
kubectl --kubeconfig $cfg --context $ctx get events -n $ns --sort-by=.metadata.creationTimestamp | Select-Object -Last 25
kubectl --kubeconfig $cfg --context $ctx get events -n $appns --sort-by=.metadata.creationTimestamp | Select-Object -Last 20
kubectl --kubeconfig $cfg --context $ctx logs -n $ns deployment/$op --since=10m --tail=80
~~~

Un moteur achevé peut repasser à stop. L’opérateur 3.30.0 prévoit le redémarrage d’un moteur terminé ou interrompu si active est réappliqué. Garder l’état Git au repos et vérifier que le moteur réel est arrêté. Si l’état reste actif au-delà du créneau, suivre la procédure d’arrêt.

## 8 — Récupération et preuves

~~~powershell
$resultat = Read-Host 'Nom du ChaosResult correspondant au moteur'
kubectl --kubeconfig $cfg --context $ctx get chaosresult $resultat -n $ns -o yaml
kubectl --kubeconfig $cfg --context $ctx rollout status deployment/$dep -n $appns --timeout=120s
kubectl --kubeconfig $cfg --context $ctx get pods -n $appns -l $sel -o 'custom-columns=NAME:.metadata.name,UID:.metadata.uid,READY:.status.conditions[?(@.type=="Ready")].status'
kubectl --kubeconfig $cfg --context $ctx get deployment $dep -n $appns
kubectl --kubeconfig $cfg --context $ctx get chaosengine $run -n $ns -o yaml
~~~

Dans la console C après Ctrl+C :

~~~powershell
$mesures = @(Import-Csv -LiteralPath $csv)
$echecs = @($mesures | Where-Object { $_.fonctionnel -eq 'False' })
Write-Host "Echecs $($echecs.Count) / $($mesures.Count)"
$echecs | Select-Object -First 1
$echecs | Select-Object -Last 1
~~~

Relever séparément l’heure de suppression, l’UID de remplacement et le retour Ready, puis le premier échec fonctionnel et le premier succès d’une série stable de trois après cet échec. La différence donne une estimation de l’interruption observée. Sans échec, écrire « aucune interruption détectée à cette fréquence ». Sans sonde fiable, écrire « disponibilité fonctionnelle non mesurée ». Le verdict Litmus seul ne mesure pas l’expérience utilisateur.

Conserver en interne le SHA Git, le nom du moteur, son état, le résultat, les événements utiles et le CSV. Le modèle demande de conserver les Jobs pour diagnostic. Après collecte, faire retirer uniquement les objets de cet essai selon la procédure normale du SI. Retirer d’abord le moteur arrêté, vérifier les ressources résiduelles et ne retirer la définition que si elle a été créée pour cet essai et n’est plus référencée. Contrôler le diff avant tout nettoyage. Ne pas élaguer toute l’application.

## Diagnostic si le parcours s’arrête

| Observation | Conclusion et action |
|---|---|
| Forbidden sous kubectl | Relever identité, verbe, ressource, namespace. Faire intervenir le déployeur autorisé. |
| Resource not permitted in project | Refus AppProject. Identifier le kind exact. Un Secret du portail refusé ne prouve rien sur ChaosEngine. |
| Admission denied | Relever webhook, objet et règle. Demander une configuration conforme. |
| Moteur stop sans statut | Possible à la création. Seule la persistance est prouvée. |
| Moteur actif sans runner | Vérifier watch, logs opérateur, droits de création de pods et événements. Revenir à stop avant correction. |
| Runner sans Job | Examiner les logs runner, définition, SA, droits Jobs et éventuels refus d’admission. |
| Job bloqué | Lire describe pod et événements. Vérifier registres, quotas, contraintes de sécurité, droits et labels. |
| Cible non trouvée | Vérifier namespace, propriétaire, nom et UID. Ne pas élargir le sélecteur. |
| Résultat absent ou verdict en échec | Examiner logs et droits sur ChaosResult. Vérifier si l’injection a eu lieu avant tout nouvel essai. |
| Portail indisponible | Consigner séparément. La chaîne Core se juge sur les ressources et événements Kubernetes. |

~~~powershell
# Diagnostic cible sur un pod du runner ou du Job
$diag = Read-Host 'Nom exact du pod Litmus a examiner'
kubectl --kubeconfig $cfg --context $ctx describe pod $diag -n $ns
kubectl --kubeconfig $cfg --context $ctx logs $diag -n $ns --all-containers=true --tail=100
~~~

## Fiche de restitution à compléter

- Contexte, date UTC, version opérateur, révision, acteur du déploiement :
- Namespace moteur / cible, composant, répliques, UID initial et final :
- Dernière preuve obtenue : lecture / définition / moteur arrêté / runner / Job / injection / résultat.
- Blocage éventuel, identité concernée, erreur exacte, équipe sollicitée :
- Verdict Litmus, rétablissement Kubernetes, échecs fonctionnels sur total, interruption estimée :
- Retour à stop vérifié, état de Git, nettoyage et réserves :
- Conclusion limitée au scénario observé. Une réussite ne qualifie ni ChaosCenter ni les fautes réseau ou CPU.

## Références techniques consultables après déconnexion

- [Catalogue pod-delete figé par chaos-lab](https://github.com/litmuschaos/chaos-charts/blob/3d485c7854aeabcf136118ff54b78434a1a14099/faults/kubernetes/pod-delete/fault.yaml)
- [Contrôleur 3.30.0, initialisation et redémarrage](https://github.com/litmuschaos/chaos-operator/blob/3.30.0/controllers/chaosengine_controller.go)
- [Boucle d’injection 3.30.0](https://github.com/litmuschaos/litmus-go/blob/3.30.0/chaoslib/litmus/pod-delete/lib/pod-delete.go)
- [Synchronisation Argo CD](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/)

Guide préparé par lecture des sources. Les commandes et les modèles restent à qualifier sur le SI. Les modèles propres à ce scénario ne reproduisent pas le catalogue amont. La liste de permissions indicative est restreinte au cas Deployment et doit être qualifiée avant usage.


## Annexe — 01-experiment.yaml.in

~~~yaml
# Project-owned single-target POC. Review permissions with the platform owner.
# This declaration grants no RBAC rights. Never use as a Role generator.
apiVersion: litmuschaos.io/v1alpha1
kind: ChaosExperiment
metadata:
  namespace: "__NS__"
  name: pod-delete
spec:
  definition:
    scope: Namespaced
    image: "__IMAGE_GO_RUNNER__"
    imagePullPolicy: IfNotPresent
    command: ["/bin/bash"]
    args: ["-c", "./experiments -name pod-delete"]
    labels:
      app.kubernetes.io/component: experiment-job
      app.kubernetes.io/part-of: litmus
      name: pod-delete
    permissions:
      - apiGroups: ["apps"]
        resources: ["deployments", "replicasets"]
        verbs: ["get", "list"]
      - apiGroups: [""]
        resources: ["pods"]
        verbs: ["get", "list", "watch", "delete"]
      - apiGroups: [""]
        resources: ["events"]
        verbs: ["create", "get", "list", "patch", "update"]
      - apiGroups: ["batch"]
        resources: ["jobs"]
        verbs: ["create", "get", "list", "watch", "delete"]
      - apiGroups: ["litmuschaos.io"]
        resources: ["chaosexperiments"]
        verbs: ["get", "list"]
      - apiGroups: ["litmuschaos.io"]
        resources: ["chaosengines", "chaosresults"]
        verbs: ["get", "list", "create", "patch", "update"]
    env:
      - {name: TARGET_PODS, value: "__POD__"}
      - {name: SEQUENCE, value: "serial"}
      - {name: DEFAULT_HEALTH_CHECK, value: "true"}
      - {name: FORCE, value: "false"}
      - {name: CHAOS_INTERVAL, value: "10"}
      - {name: TOTAL_CHAOS_DURATION, value: "1"}
~~~

## Annexe — 02-engine.yaml.in

~~~yaml
apiVersion: litmuschaos.io/v1alpha1
kind: ChaosEngine
metadata:
  namespace: "__NS__"
  name: "__RUN__"
spec:
  engineState: "stop"
  chaosServiceAccount: "__SA__"
  appinfo:
    appns: "__APPNS__"
    applabel: "__SELECTOR__"
    appkind: "deployment"
  jobCleanUpPolicy: "retain"
  experiments:
    - name: pod-delete
      spec:
        components:
          env:
            - name: TARGET_PODS
              value: "__POD__"
            - name: FORCE
              value: "false"
            - name: TOTAL_CHAOS_DURATION
              value: "1"
            - name: CHAOS_INTERVAL
              value: "10"
            - name: SEQUENCE
              value: "serial"
            - name: DEFAULT_HEALTH_CHECK
              value: "true"
~~~
