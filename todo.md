# Roadmap `omnipurs`

Feuille de route architecturale pour faire d'`omnipurs` un outil de production prêt pour le monolithe polyglotte local, Docker, Kubernetes (sidecars et multi-nœuds) et le full-stack `Browser <-> Backend` (avec zéro JSON manuel et un seul système de types PureScript).

---

## Invariants d'architecture à préserver dès le socle

Ces 4 invariants garantissent de pouvoir passer du POC UDS local à Docker, Kubernetes multi-nœuds et `Browser <-> Backend` sans réécriture du compilateur ni du format wire.

1. **Découpler le protocole binaire du transport (adressage par URI)**
   - Un seul format de frame binaire (`[len][req_id][op_id][flags][status][payload]` + handshake `schema_hash`) et les mêmes codecs générés depuis `mu`.
   - Variables URI `OMNI_LISTEN` et `OMNI_ADDR_<TARGET>` :
     - `unix:///path/to/target.sock` : dev local, conteneur Docker unique, ou sidecars dans un même Pod Kubernetes via un volume `emptyDir` (`/var/run/omnipurs`).
     - `tcp://host:port` (et `tls://host:port` plus tard) : workers déployés sur des nœuds/Deployments Kubernetes distincts.
     - `http://...` / `ws://...` (`POST /_omni/<op_id>` en `application/octet-stream` ou WebSocket binaire) : appels `Browser <-> Backend`.

2. **Distinguer frontières internes (*trusted*) et frontière `Browser` (*untrusted*) dans `Omni.Split`**
   - Séparer la table d'endpoints **internes** (IPC serveur à serveur : Go, Rust, JS, PHP, WGSL) de la table d'endpoints **publics** (uniquement les `callOn` émis depuis `Browser` vers un backend frontal Go/Rust).
   - Empêcher tout client navigateur d'invoquer un `op_id` interne non exposé.
   - Rejeter statiquement les sens d'appel invalides (ex. `PHP -> Browser` en RPC synchrone) tout en préparant un modèle explicite de push/stream WS.
   - Prévoir sur la frontière publique : limite stricte de taille de frame, validation défensive du décodage binaire (aucun panic/OOM sur frame malformée), et hook de contexte HTTP/auth (cookies, headers, session, bearer token).

3. **Workers autonomes "12-Factor" (superviseur optionnel en production)**
   - En local (`omnipurs dev` / `omnipurs run`), le superviseur lance et relie les workers automatiquement.
   - En prod Docker / Kubernetes, chaque binaire ou bundle généré (`omni-go`, `omni-rust`, `omni-js`, `omni-php`) tourne de manière autonome piloté uniquement par variables d'environnement (`OMNI_LISTEN`, `OMNI_ADDR_*`, `OMNI_SCHEMA_HASH`, `OMNI_TRACE`).
   - `op_id = 0` réservé au `ping` / healthcheck (compatible `readinessProbe` / `livenessProbe` Kubernetes) + commande `omnipurs healthcheck <uri>`.
   - Arrêt propre sur `SIGTERM` / `SIGINT` : drainer les requêtes en vol puis exécuter les destructeurs des `Omni.resource`.
   - Logs structurés sur `stdout`/`stderr` (sans jamais polluer le canal IPC).

4. **Préparer `Handle t a` au multi-instances**
   - Documenter et marquer la différence entre `callOn` stateless (librement load-balancés entre réplicas Kubernetes) et `Handle t a` (état vivant dans la RAM d'une instance précise).
   - Réserver un identifiant d'instance (`instance_id` + `handle_id`) dans l'encodage wire de `Handle t a` afin de permettre le routage sticky ou la détection propre d'un handle inconnu en multi-pods.

---

## Paliers d'implémentation

### Palier 1 : Socle POC multi-runtimes (UDS + `Omni.Split` + `Omni.CodecGen`)
- [x] Implémenter la passe `Omni.Split` sur `Mu.CoreFn.Module` (détection `callOn @Target` imbriqués, analyse des variables libres avec affinage par projection `x.field`, vérification `Wire`, lambda-lifting, graphe de dépendances, ordre topologique, `schema_hash`, slicing déclaration par cible).
- [x] Générer les codecs binaires directement en `Mu.CoreFn` depuis `dataDecls` et `CoreFnType` (primitifs, `Bytes`, `Array`, `Record`, `Newtype`, ADTs simples et récursifs, `Handle`).
- [x] Valider le POC `examples/invoice-pipeline` sur les 4 runtimes (`gopurs`, `phpurs`, `purjs`, `purust`) avec maillage direct UDS (`Go -> PHP -> Rust`, `Go -> JS`, `Go -> Rust`) et `omnipurs inspect`.
- [x] Réserver `op_id = 0` (`ping` + vérification `schema_hash`) dans les dispatchers générés et aligner `OMNI_LISTEN` / `OMNI_ADDR_<TARGET>` (`unix://`).
- [x] Durcir le superviseur : readiness active par vrai `ping` (`op_id = 0`), auto-restart sur recyclage `OMNI_MAX_REQUESTS`, et support destructeurs `Omni.Resource` (`resourceWithClose`) sur `SIGTERM`.
- [x] Suite de tests multi-types et robustesse (`tests/wire-suite` + `tests/run-tests.sh`) : ADTs récursifs (`Expr`), `Either`, `Tuple`, `Char`, cas limites IEEE-754 (`-0.0`, `NaN`, `±Inf`), Unicode/emoji, gros `Bytes` (128 Ko), propagation d'erreurs `throwOn`/`catchOn` sans casser la connexion persistante, et rejet de `OMNI_SCHEMA_HASH` invalide.
- [x] Portabilité & DX de base : détection des backends sur `PATH` (repli sur `htdocs/`), `omnipurs init`, écriture incrémentale diff-aware des `corefn.json` et cache stdlib partagé (`.omnipurs-cache/`) ; reste la découverte directe via `spago.yaml`/`spago.lock`.
- [ ] Découverte native des dépendances projet via `spago.yaml`/`spago.lock` (pour les projets tiers hors `htdocs/`).
- [ ] Mode pool multi-processus PHP (`mode = "pool"`, `size > 1`, `max_requests`) dans le superviseur.

### Palier 2 : Prêt pour Docker et Kubernetes (single-pod sidecars + multi-nœuds)
- [x] Généraliser `Omni.Transport` et les 4 shims (`Runtime.go`, `Runtime.rs`, `Runtime.js`, `Runtime.php`) vers l'adressage URI `unix://` **et** `tcp://host:port` (compatibilité ascendante `OMNI_SOCK_*` / `OMNI_LISTEN_SOCK`).
- [x] Ajouter la commande `omnipurs healthcheck <uri>` (handshake + `op_id = 0` `ping` -> `pong`, compatible probes Docker/K8s) et valider un worker autonome en `tcp://` sans superviseur (`Go -> Rust`).
- [ ] Ajouter timeouts configurables par appel, pool de connexions TCP et reconnexion automatique avec backoff dans les clients transport.
- [ ] Ajouter la génération d'artefacts de déploiement (`omnipurs emit docker`, `omnipurs emit k8s`) à partir du graphe statique produit par `Omni.Split` :
  - Mode **Pod sidecars** (1 image par runtime + volume `emptyDir` partagé en UDS).
  - Mode **Deployments multi-nœuds** (1 Deployment + Service par runtime en TCP/mTLS, versionné par `schema_hash` pour des rolling updates sans corruption de protocole).
- [ ] Ajouter un exemple `examples/k8s-deploy` (Dockerfiles multi-stage + `docker-compose.yml` + manifestes Kubernetes).
- [ ] Ajouter un exemple vitrine avec de vraies libs tierces (`examples/real-libs` : `Imagick` ou Composer PHP, `shiki`/`playwright` npm, crate Rust via `--cargo-toml`).

### Palier 3 : Full-Stack `Browser <-> Backend` (le cas tueur "2 runtimes")
- [ ] Ajouter `data Browser` dans `Omni` et `TargetBrowser` dans `Omni.Compiler.Target` (compilé via `purjs` pour le navigateur).
- [ ] Implémenter dans `Omni.Split` la séparation endpoints **publics** (`Browser -> Go/Rust`) vs **internes** (IPC), avec rejet à la compilation des flux interdits.
- [ ] Implémenter le transport HTTP binaire (`POST /_omni/<op_id>` en `application/octet-stream` via `fetch` + `ArrayBuffer`) et WebSocket binaire côté `Browser` et côté serveur `gopurs` / `purust`.
- [ ] Ajouter le support du contexte de requête HTTP (auth, cookies, headers, middleware serveur) et le durcissement du décodeur binaire sur les entrées non fiables (bornes de taille, profondeur max de récursion).
- [ ] Construire un exemple vitrine full-stack `examples/fullstack-browser` : frontend `Browser` (Halogen/DOM) <-> backend natif `Go` ou `Rust` (et optionnellement 1 worker escape hatch `JS` ou `PHP`), zéro JSON manuel.

### Palier 4 : DX, observabilité, tests et performance
- [ ] `omnipurs dev --watch` avec hot-reload ciblé par runtime (ne recompile et ne redémarre que le runtime modifié) et traces IPC détaillées (`Go -> Rust#1 (Main.purs:21) in=98KB out=64B 0.6ms`).
- [ ] Diagnostics de compilation riches dans `Omni.Split` (détection des grosses captures involontaires, suggestions de refactor).
- [ ] Streaming typé natif (`Stream a`) sur UDS, TCP et WebSocket.
- [ ] Support de `purwgsl` (`TargetWGSL`) et mémoire partagée `mmap` optionnelle pour les gros `Bytes` (images, buffers GPU).
- [ ] Mode test unitaire en mémoire (interpréteur/mocks purs pour tester la logique métier sans lancer tous les runtimes).
- [ ] Intégration in-process des backends PureScript (`gopurs`, `purjs`, `purust`, `phpurs`) dans le binaire `omnipurs` pour éliminer le passage intermédiaire par `corefn.json` sur disque.
