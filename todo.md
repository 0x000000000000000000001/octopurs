# Roadmap `omnipurs`

Feuille de route architecturale pour faire d'`omnipurs` un outil de production prêt pour le monolithe polyglotte local, Docker / Docker Swarm (Portainer), Kubernetes, les PaaS conteneurisés (Fly.io, Cloud Run, Render, Coolify), Nix/systemd et le full-stack `Browser <-> Backend` (avec zéro JSON manuel et un seul système de types PureScript).

---

## Positionnement déploiement : Mode A en priorité #1

- **Mode A (cible prod principale)** : 1 conteneur OCI/Docker standard par service avec `omnipurs` en PID 1 qui supervise les runtimes réellement utilisés par le graphe en **UDS local** (~20 µs), compatible out-of-the-box avec Docker Swarm/Portainer (ex. `b8x`), Kubernetes (`Deployment` simple ou sidecars sur `emptyDir`), Fly.io/Cloud Run/Render et Nix/systemd.
- **Tâches lourdes / longues / GPU / batch** : restent gérées par un broker asynchrone durable (ex. RabbitMQ + `api-worker`, ce dernier pouvant lui-même tourner en Mode A).
- **Mode B (services multi-nœuds TCP/mTLS)** : secondaire (le transport `tcp://` déjà implémenté reste disponible en bonus, sans priorité sur le reste).

---

## Invariants d'architecture à préserver dès le socle

Ces 4 invariants garantissent de pouvoir déployer proprement en Mode A (Docker, Swarm, Kubernetes, PaaS) et en full-stack `Browser <-> Backend` sans réécriture du compilateur ni du format wire.

1. **Découpler le protocole binaire du transport (adressage par URI)**
   - Un seul format de frame binaire (`[len][req_id][op_id][flags][status][payload]` + handshake `schema_hash`) et les mêmes codecs générés depuis `mu`.
   - Variables URI `OMNI_LISTEN` et `OMNI_ADDR_<TARGET>`, plus `OMNI_RUN_DIR` (défaut `/tmp/omnipurs`, compatible non-root et `readOnlyRootFilesystem`) :
     - `unix:///tmp/omnipurs/target.sock` : dev local, conteneur Docker unique (Mode A), ou sidecars Kubernetes sur un volume `emptyDir`.
     - `http://...` / `ws://...` (`POST /_omni/<op_id>` en `application/octet-stream` ou WebSocket binaire) : appels `Browser <-> Backend`.
     - `tcp://host:port` (optionnel / Mode B) : workers autonomes sur un autre nœud si besoin ponctuel.

2. **Distinguer frontières internes (*trusted*) et frontière `Browser` (*untrusted*) dans `Omni.Split`**
   - Séparer la table d'endpoints **internes** (IPC serveur à serveur : Go, Rust, JS, PHP, WGSL) de la table d'endpoints **publics** (uniquement les `callOn` émis depuis `Browser` vers un backend frontal Go/Rust).
   - Empêcher tout client navigateur d'invoquer un `op_id` interne non exposé.
   - Rejeter statiquement les sens d'appel invalides (ex. `PHP -> Browser` en RPC synchrone) tout en préparant un modèle explicite de push/stream WS.
   - Prévoir sur la frontière publique : limite stricte de taille de frame, validation défensive du décodage binaire (aucun panic/OOM sur frame malformée), et hook de contexte HTTP/auth (cookies, headers, session, bearer token / PASETO).

3. **Superviseur PID 1 de production (Mode A) + workers 12-Factor**
   - En Mode A (local, Docker, Swarm, K8s, PaaS), `omnipurs` joue le rôle de **PID 1** : boot dans l'ordre topologique (attend le `ping` de tous les workers avant le frontal), arrêt propre sur `SIGTERM` (drain + arrêt inverse + fermeture des `Omni.resource`), récolte des zombies, redémarrage automatique avec backoff (et sortie en erreur / passage *unhealthy* en cas de boucle de crash), et logs unifiés sur `stdout`/`stderr`.
   - Chaque binaire ou bundle généré (`omni-go`, `omni-rust`, `omni-js`, `omni-php`) reste aussi lançable seul en mode sidecar K8s / standalone via `OMNI_LISTEN`, `OMNI_ADDR_*`, `OMNI_SCHEMA_HASH`, `OMNI_TRACE`.
   - `op_id = 0` réservé au `ping` / healthcheck + commande `omnipurs healthcheck` (sur tout le graphe ou sur une URI) + endpoint HTTP `/healthz` pour Traefik, Cloud Run, Fly.io, Render et K8s.

4. **Préparer `Handle t a` à la montée en charge**
   - Documenter la différence entre `callOn` stateless et `Handle t a` (état vivant dans la RAM d'une instance).
   - Conserver la possibilité d'un préfixe `instance_id` + `handle_id` si un worker devait un jour être externalisé en multi-instances.

---

## Paliers d'implémentation

### Palier 1 : Socle POC multi-runtimes (UDS + `Omni.Split` + `Omni.CodecGen`)
- [x] Implémenter la passe `Omni.Split` sur `Mu.CoreFn.Module` (détection `callOn @Target` imbriqués, analyse des variables libres avec affinage par projection `x.field`, vérification `Wire`, lambda-lifting, graphe de dépendances, ordre topologique, `schema_hash`, slicing déclaration par cible).
- [x] Générer les codecs binaires directement en `Mu.CoreFn` depuis `dataDecls` et `CoreFnType` (primitifs, `Bytes`, `Array`, `Record`, `Newtype`, ADTs simples et récursifs, `Handle`).
- [x] Valider le POC `examples/invoice-pipeline` sur les 4 runtimes (`gopurs`, `phpurs`, `purjs`, `purust`) avec maillage direct UDS (`Go -> PHP -> Rust`, `Go -> JS`, `Go -> Rust`) et `omnipurs inspect`.
- [x] Réserver `op_id = 0` (`ping` + vérification `schema_hash`) dans les dispatchers générés et aligner `OMNI_LISTEN` / `OMNI_ADDR_<TARGET>` (`unix://`).
- [x] Durcir le superviseur : readiness active par vrai `ping` (`op_id = 0`), auto-restart sur recyclage `OMNI_MAX_REQUESTS`, et support destructeurs `Omni.Resource` (`resourceWithClose`) sur `SIGTERM`.
- [x] Suite de tests multi-types et robustesse (`tests/wire-suite` + `tests/run-tests.sh`) : ADTs récursifs (`Expr`), `Either`, `Tuple`, `Char`, cas limites IEEE-754 (`-0.0`, `NaN`, `±Inf`), Unicode/emoji, gros `Bytes` (128 Ko), propagation d'erreurs `throwOn`/`catchOn` sans casser la connexion persistante, et rejet de `OMNI_SCHEMA_HASH` invalide.
- [x] Portabilité & DX de base : détection des backends sur `PATH` (repli sur `htdocs/`), `omnipurs init`, écriture incrémentale diff-aware des `corefn.json` et cache stdlib partagé (`.omnipurs-cache/`).
- [x] Découverte native des dépendances projet via `spago.yaml` / `.spago/p` (pour les projets tiers hors `htdocs/`).
- [x] Mode pool multi-processus PHP (`php_pool_size > 1`, `php_max_requests`) avec proxy UDS round-robin et retry transparent pendant le recyclage dans le superviseur.

### Palier 2 : Mode A prêt pour la prod (Docker, Swarm/Portainer, Kubernetes, PaaS)
- [x] Généraliser `Omni.Transport` et les 4 shims (`Runtime.go`, `Runtime.rs`, `Runtime.js`, `Runtime.php`) vers l'adressage URI `unix://` **et** `tcp://host:port` (compatibilité ascendante `OMNI_SOCK_*` / `OMNI_LISTEN_SOCK`).
- [x] Ajouter la commande `omnipurs healthcheck <uri>` (handshake + `op_id = 0` `ping` -> `pong`, compatible probes Docker/K8s) et valider un worker autonome en `tcp://` sans superviseur (`Go -> Rust`).
- [x] Rendre le répertoire runtime configurable via `OMNI_RUN_DIR` (défaut `/tmp/omnipurs`) pour compatibilité non-root et `readOnlyRootFilesystem` (Kubernetes / PaaS).
- [x] Durcir le superviseur pour tourner en **PID 1 Docker** (Mode A) : redémarrage de worker avec backoff exponentiel + détection de crash-loop (sortie en erreur / état *unhealthy*), arrêt propre `SIGTERM` en ordre inverse du graphe (orchestrateur/gateway d'abord puis workers), commande `omnipurs serve` (manifeste précompilé sans compilateur), commande `omnipurs healthcheck` globale sur tous les workers du manifeste et endpoint HTTP `/healthz` pour Traefik, Cloud Run, Fly.io, Render.
- [x] Ajouter timeouts configurables par appel (`OMNI_CALL_TIMEOUT_MS`) et reconnexion automatique avec backoff dans les clients transport.
- [x] Ajouter la génération d'artefacts de déploiement (`omnipurs emit docker`, `omnipurs emit k8s`) à partir du graphe statique produit par `Omni.Split` :
  - **Mode A (prioritaire)** : `Dockerfile` multi-stage minimal n'embarquant que les runtimes réellement utilisés (prêt pour Docker Swarm/Portainer, Kubernetes `Deployment`, Fly.io, Cloud Run, Render).
  - **Bonus K8s sidecars** : manifeste Pod multi-conteneurs partageant un volume `emptyDir` en UDS.
  - *(Mode B multi-nœuds TCP/mTLS : laissé secondaire, les tâches lourdes/longues passant par RabbitMQ.)*
- [x] Ajouter un exemple `examples/docker-deploy` (Dockerfile multi-stage Mode A + `docker-compose.yml` Swarm/Portainer + manifeste `Deployment` et `sidecars-pod.yaml` Kubernetes, pool PHP `size = 2` + recyclage `max_requests = 3`).
- [x] Ajouter un exemple vitrine avec de vraies libs tierces (`examples/real-libs` : PHP GD + libsodium BLAKE2b -> Rust parseur PNG -> Node.js Brotli + Ed25519).

### Palier 3 : Full-Stack `Browser <-> Backend` (le cas tueur "2 runtimes")
- [x] Ajouter `data Browser` dans `Omni` et `TargetBrowser` dans `Omni.Compiler.Target` (compilé via `purjs` avec shim `lib/browser-ffi/Omni/Runtime.js` zéro Node.js).
- [x] Implémenter dans `Omni.Split` la séparation endpoints **publics** (`Browser -> Go/Rust`) vs **internes** (IPC), avec rejet à la compilation (`OmniPlacementError`) des flux interdits (`* -> Browser`, `Browser -> PHP/JS`).
- [x] Implémenter le transport HTTP binaire (`POST /_omni/<op_id>` en `application/octet-stream` via `fetch` + `ArrayBuffer`) et WebSocket binaire (`/_omni/ws`) côté `Browser` et côté serveur `gopurs` / `purust`.
- [x] Ajouter le support du contexte de requête HTTP (`getHttpContext`, `setBrowserAuthToken`, Bearer/cookies/headers) et le durcissement du décodeur binaire sur les entrées non fiables (bornes de taille `OMNI_MAX_PUBLIC_FRAME_BYTES`, profondeur max de récursion 64, récupération d'erreurs HTTP 400 sans crash).
- [x] Construire un exemple vitrine full-stack `examples/fullstack-browser` : frontend `Browser` <-> gateway natif `Go` (HTTP/WS binaire + auth Bearer) <-> worker privé `Rust` (SHA-256 sur UDS), zéro JSON manuel.

### Palier 4 : DX, observabilité, tests et performance
- [x] Ergonomie PureScript "1 ligne" : `Omni.Aff.callOnAff` (pour `Aff` / `MonadAff`, auto-détecté sans pont manuel) et support natif de `Node.Buffer.Buffer`, `Node.Buffer.Immutable.ImmutableBuffer` et `Data.ArrayBuffer.Types.ArrayBuffer` dans `Omni.CodecGen` en plus de `Omni.Bytes`.
- [x] Zéro-config & early cutoff par tranche : `omnipurs.toml` optionnel (`omnipurs build --main ... --target ...`), auto-détection de `Cargo.toml` (`purust --cargo-toml`), `package.json` et `composer.json`, et empreinte SHA-256 par tranche (`slice cache hit: <target> (0ms)`) pour ne jamais relancer `purust`/`cargo` quand seul Go (ou un autre runtime) a changé.
- [x] Dossier de distribution autonome `.omnipurs/dist/` (`omnipurs build --release` / `--dist`) regroupant `omnipurs` + les artefacts actifs + `build-manifest.json` portable (chemins relatifs), exécutable directement via `omnipurs serve /app` dans un `Dockerfile` Mode A de 5 lignes.
- [x] Pattern FFI minimale documenté & testé (`tests/dx-suite` + `docs/architecture.md`) : pattern-matching d'ADTs en PureScript pur compilé côté cible (`purust`/`gopurs`/`phpurs`/`purjs`) + FFI native réduite aux types primitifs via `liftOnEffect`.
- [x] `omnipurs dev --watch` avec hot-reload ciblé par runtime (compare `schemaHash` et empreintes des artefacts, ne redémarre que le runtime modifié en gardant intacts les autres PIDs/ressources) et traces IPC détaillées (`[ipc] go -> rust#1 (Main.purs:21) ...`).
- [x] Diagnostics de compilation riches dans `Omni.Split` (`[OmniPerfHint]` sur les grosses captures de records >= 4 champs, `Bytes` bruts inter-processus, et tableaux côté frontière `Browser`).
- [x] Streaming typé natif (`StreamSink a`, `emit`, `callStreamOn`) sur UDS, TCP et WebSocket (`flags = 0x01` chunk, `0x02` fin, `0x03` erreur) sur Go, Rust, JS, PHP et Browser.
- [x] Support de `purwgsl` (`data WGSL`, `TargetWGSL`, `wgsl_kernels` compilant des kernels `.wgsl` + `.layout.js` en parallèle) et mémoire partagée `mmap` (`Omni.Shm.withShm` : 4 Mo transférés via un descripteur `ShmRef` de 58 octets sur UDS).
- [x] Mode test unitaire en mémoire (`Omni.Test` + `omnipurs test` : exécute `callOn`, `callStreamOn` et `withStub` directement en mémoire dans un seul runtime, zéro sous-processus).
- [ ] Intégration in-process des backends PureScript (`gopurs`, `purjs`, `purust`, `phpurs`) dans le binaire `omnipurs` : bloqué en amont tant que les 5 worktrees de `purescript-backend-optimizer-*` divergent sur plusieurs commits (`d281835`, `a9956e7`, `e844c48`) avec les mêmes noms de modules `PureScript.Backend.Optimizer.*` ; compensé aujourd'hui par `mu` in-memory partagé, l'écriture diff-aware des `corefn.json`, le cache stdlib `.omnipurs-cache/` et l'early cutoff à 0 ms par tranche de cible.
