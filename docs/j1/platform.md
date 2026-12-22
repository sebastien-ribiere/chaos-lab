# Socle plateforme J1 : registre, gateway, PostgreSQL

Capacités pour les exercices J1.2 et J1.3. Les décisions sont dans les ADR 0019 (registre), 0020 (gateway) et
0021 (PostgreSQL). Le contrat d'interface est dans `PLATFORM-CONTRACT.md`. Les trois modules sont optionnels et
désactivés par défaut.

## 1. Installation

```powershell
pwsh ./lab.ps1 module enable registry -Instance <id>
pwsh ./lab.ps1 module enable gateway  -Instance <id>
pwsh ./lab.ps1 module enable postgres -Instance <id>
pwsh ./lab.ps1 install -Instance <id> -PortOffset <n>     # nouvelle instance
pwsh ./lab.ps1 sync -Publish -Instance <id>               # instance existante (après activation)
pwsh ./lab.ps1 verify -Instance <id> -PortOffset <n>      # inclut les contrôles J1 (SKIP si un module est désactivé)
```
Les ports hôte sont décalés par `-PortOffset` : `Ports.Registry` = 5050 et `Ports.Gateway` = 8088 par défaut.
`stop`/`start`/`destroy` gèrent aussi les modules : le relais du registre est retiré par `stop` et `destroy`, et les
PVC sont conservés par `stop`.

## 2. Registre OCI : build, push, déploiement par digest

```powershell
pwsh ./lab.ps1 registry -Instance <id> -PortOffset <n>      # affiche l'endpoint 127.0.0.1:<5050+n>
docker build -t 127.0.0.1:<5050+n>/j1/hello:v1 docs/j1/examples/hello
docker push 127.0.0.1:<5050+n>/j1/hello:v1                 # => "v1: digest: sha256:<64 hex> size: ..."
```
Dans les manifests, référencez **toujours** l'image par digest : `image: localhost:5000/j1/hello@sha256:<64 hex>`.
`localhost:5000` est la vue du nœud Minikube. Un digest inconnu reste en `ErrImagePull`/`ImagePullBackOff`.
Voir `docs/j1/examples/hello/app.yaml`.

Pourquoi `127.0.0.1` et non `localhost` : le démon Docker Desktop tourne dans une VM ; il résout `localhost` en `::1`,
et seule la boucle locale du démon est acceptée en HTTP sans configuration globale (ADR-0019).

## 3. Gateway partagée : HTTPRoute par nom d'hôte

La plateforme administre la GatewayClass `pcl-gateway` et la Gateway `pcl-gateway/shared` (listener `http`).
Les étudiants créent **uniquement** des `HTTPRoute`, dans un namespace étiqueté
`private-cloud-lab.io/gateway-access: "true"` (déjà le cas pour `j1-config-a` et `j1-config-b`) :
```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: hello, namespace: j1-config-a}
spec:
  parentRefs: [{name: shared, namespace: pcl-gateway, sectionName: http}]
  hostnames: ["hello.<id>.localtest.me"]
  rules: [{backendRefs: [{name: hello, port: 80}]}]
```
Accès depuis Windows :
```powershell
pwsh ./lab.ps1 gateway -Instance <id> -PortOffset <n>       # port-forward 127.0.0.1:<8088+n> (reste actif)
curl.exe http://hello.<id>.localtest.me:<8088+n>/            # localtest.me résout vers 127.0.0.1 (DNS public)
curl.exe -H "Host: hello.<id>.localtest.me" http://127.0.0.1:<8088+n>/   # sans DNS
```
Une route venant d'un namespace non étiqueté est refusée : condition `Accepted=False`
(`NotAllowedByListeners`), et l'hôte répond 404. Le fichier `hosts` global n'est jamais modifié.

## 4. PostgreSQL : configurations A et B

| | A | B |
|---|---|---|
| Namespace applicatif | `j1-config-a` | `j1-config-b` |
| Base / rôle | `app_a` / `app_a` | `app_b` / `app_b` |
| Secret (même namespace) | `pcl-postgres-a` | `pcl-postgres-b` |

Hôte `postgres.pcl-postgres.svc.cluster.local`, port `5432`. Clés de chaque Secret : `PGHOST`, `PGPORT`, `PGDATABASE`,
`PGUSER`, `PGPASSWORD`. Utilisez des références, jamais des valeurs :
```yaml
env:
  - name: PGPASSWORD
    valueFrom: {secretKeyRef: {name: pcl-postgres-a, key: PGPASSWORD}}
# ou : envFrom: [{secretRef: {name: pcl-postgres-a}}]
```
Erreurs attendues (libpq) :
- port invalide : `connection to server at "postgres.pcl-postgres.svc.cluster.local" (<ip>), port 5433 failed: Connection refused` ;
- autre base (A vers `app_b`) : `FATAL:  permission denied for database "app_b"` (`DETAIL:  User does not have CONNECT privilege.`) ;
- namespace non autorisé : délai d'attente dépassé (NetworkPolicy).

Les données sont persistantes (PVC `data-postgres-0`) à travers un redémarrage du pod ou du cluster (`stop`/`start`).
L'initialisation des rôles et des bases n'a lieu que sur un volume vide.

## 5. Limitations connues
- Registre sans authentification, accessible depuis les pods via `<IP du nœud>:5000` (lab mono-utilisateur) ;
  pull pris en charge sur un seul nœud (profil `minimal`).
- Gateway en HTTP seulement (pas de TLS) ; `localtest.me` nécessite une résolution DNS publique (sinon en-tête `Host:`).
- `lab.ps1 gateway` garde un processus de port-forward : n'utilisez pas de pipe sur sa sortie dans un script.
- PostgreSQL accessible depuis le cluster uniquement ; ni sauvegarde ni rotation des identifiants dans J1.
- Compatibilité Linux non vérifiée (exécution qualifiée sous Windows 11 + Docker Desktop).
