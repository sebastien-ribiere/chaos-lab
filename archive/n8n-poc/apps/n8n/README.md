# n8n — PoC documentaire indépendant

Installation uniquement : n8n Community Edition 2.50.8, PostgreSQL 17 + pgvector 0.8.7, stockage persistant. Branche n8n 2.x choisie pour le PoC, pas la dernière majeure. Images versionnées par tags, non verrouillées par digest. Aucun chart externe ni modification de vendor/. Pas de workflow métier, Colibri, Mistral, Redis ni portail spécifique à ce stade.

Trois cas à construire ensuite : Excel -> XML/XSD ; recevabilité (pièces, identité, éligibilité) ; RAG (ingestion, recherche, confidentialité). Déterminisme par défaut, LLM seulement si sa valeur est démontrée.

## Installation Windows

Prérequis : lab chaos-lab déjà démarré, Argo CD et git-source opérationnels, checkout main contenant ce changement. Prévoir au minimum 768 MiB de mémoire et 300m CPU disponibles pour les requests des deux composants, et 7 GiB de stockage provisionnable. Les limites mémoire totalisent 2304 MiB. Le cluster par défaut à 6144 MiB peut être trop juste en coexistence avec Litmus ; vérifier les ressources disponibles avant le déploiement. Ne pas redimensionner ni recréer le cluster sans accord.

Depuis la racine du dépôt, après avoir intégré le changement à main :

```powershell
git pull --ff-only
.\lab.ps1 publish
.\n8n.ps1 install
.\n8n.ps1 status
.\n8n.ps1 verify
.\n8n.ps1 open
```

Attention : la commande existante lab.ps1 publish indexe les modifications locales et publie HEAD vers le miroir local main et origin/main. Vérifier git status et la branche avant de l'utiliser. Le script n8n ne publie rien lui-même. Ne pas publier une branche de travail.

L'application n8n-poc est volontairement hors de l'App of Apps chaos-lab. Le script enregistre uniquement le namespace, les secrets et les objets de bootstrap Argo CD. Les ressources applicatives sont réconciliées par Argo CD depuis le miroir local. Le script d'installation du lab ne déclenche pas l'installation de n8n.

Ouvrir http://localhost:5678/ et créer le compte propriétaire à la première connexion. Accès par port-forward sur 127.0.0.1 uniquement, aucun Ingress ni NodePort. HTTP et cookie non sécurisé sont réservés au PoC local ; pour un accès distant, prévoir TLS et authentification avant exposition. Les formulaires et chats publics ne sont pas autorisés à manipuler des données réelles tant que les habilitations n'ont pas été conçues.

## Données et secrets

- PVC PostgreSQL 5Gi et n8n 2Gi. Stockage local Minikube, ni haute disponibilité ni sauvegarde automatique.
- Deux bases : n8n (état interne) et rag (extension vector installée). Deux rôles de connexion distincts, non superutilisateurs. Le rôle postgres n'est pas injecté dans n8n. La future séparation ingestion/recherche et RLS reste à implémenter ; le rôle propriétaire rag ne constitue pas un rôle de lecture RLS.
- Secrets générés une fois dans .work/n8n-secrets.json, ignoré par Git, et injectés dans n8n-runtime. Conserver cette copie en lieu sûr avec les sauvegardes. Une perte de clé de chiffrement rend les credentials n8n illisibles. Pas de rotation automatique ; le script refuse les divergences.
- Le rôle rag et son mot de passe pourront être utilisés pour configurer une credential PostgreSQL via n8n, uniquement avec données fictives. Ne pas afficher ni committer ce mot de passe.
- Les scripts d'initialisation PostgreSQL ne s'exécutent que sur un volume vide. Toute évolution SQL ultérieure exige une migration explicite.
- Historique des payloads d'exécution désactivé par défaut (y compris erreurs/manuels), données binaires en mode filesystem. Ceci ne garantit pas l'absence de données résiduelles, notamment fichiers, logs, exécutions en cours et données épinglées.
- NetworkPolicy PostgreSQL : seules les connexions depuis le pod n8n du namespace sont prévues. Pas de politique d'egress globale à ce stade : la confidentialité RAG et les accès Colibri seront à qualifier avant données réelles.
- Namespace distinct, sans cible ou scénario Litmus ajouté. Une injection au niveau des nœuds peut cependant affecter tous les workloads du cluster partagé : ne pas lancer de telles expériences pendant une démonstration n8n.

## Validation

Non exécuté sur le cluster Windows dans le cadre de ce changement. La recette locale doit vérifier Argo CD Synced/Healthy, disponibilité des deux pods, pgvector dans rag, accès à l'interface et persistance après redémarrage. Le script verify couvre les rollouts, l'extension et HTTP readiness ; le compte propriétaire et la persistance restent à tester manuellement.

En cas d'échec, consulter les événements et les logs avec --kubeconfig .kube/config --context chaos-lab. Ne pas supprimer les PVC pour corriger une erreur d'initialisation sans sauvegarde et accord explicite.
