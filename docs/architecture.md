# Architecture de `omnipurs`

`omnipurs` est un compilateur multi-tier polyglotte pour PureScript 0.15 et un superviseur PID 1 (Mode A) pour Go, Rust, JS, PHP, Browser et WGSL.

## 1. Pipeline de compilation (`mu` embarqué + early cutoff par tranche)

```text
Code PureScript standard (100 % compatible purs / LSP)
  |
  v
[1. mu (in-memory)]
  Typecheck unique de tout le projet -> Mu.CoreFn.Module (TAST v3)
  (auto-découverte spago.yaml / .spago/p, Omni.Aff si Effect.Aff détecté)
  |
  v
[2. Omni.Split + Omni.CodecGen (avant PBO)]
  - Détecte `callOn @Target`, `callOnAff @Target` et `callStreamOn @Target` (y compris imbriqués : Go -> PHP -> Rust)
  - Sépare strictement la table d'endpoints publics (`Browser -> Go/Rust`) de la table interne (IPC)
  - Rejette statiquement les placements invalides (`* -> Browser`, `Browser -> PHP/JS`) avec `OmniPlacementError`
  - Analyse les variables libres avec projection narrowing (`invoice.country`) et émet des `[OmniPerfHint]`
  - Valide la sérialisabilité Wire (`OmniWireError` sur closures, `On`, `Effect`, types étrangers opaques)
  - Synthétise les codecs binaires top-level dans `Omni.Gen.Codecs` (primitifs, `Bytes`, `Node.Buffer`, `ArrayBuffer`, `Array`, `Record`, `Newtype`, ADTs simples/récursifs, `Handle`)
  - Lambda-lift dans `Omni.Gen.Worker<Target>` (`op_id = 0` réservé au `ping`) et découpe chaque cible au niveau déclaration
  - Calcule le graphe d'appels, l'ordre topologique et le `schema_hash` SHA-256
  |
  v
[3. Early cutoff par tranche + Backends natifs en parallèle]
  - Hash SHA-256 par tranche (`corefn.json` + FFI natifs référencés + `Cargo.toml`/`package.json`/`composer.json`)
  - Si inchangé : `slice cache hit: <target> (0ms)` (ne relance jamais `purust`/`cargo` quand seul Go change)
  ├── Go      -> gopurs   -> .omnipurs/bin/omni-go
  ├── Rust    -> purust   -> .omnipurs/bin/omni-rust (auto `--cargo-toml`)
  ├── JS      -> purjs    -> .omnipurs/corefn/js/.../main.bundle.mjs
  ├── PHP     -> phpurs   -> .omnipurs/corefn/php/.../main.bundle.php
  ├── Browser -> purjs    -> .omnipurs/public/browser.bundle.mjs (shim zéro Node.js)
  └── WGSL    -> purwgsl  -> .omnipurs/wgsl/*.wgsl + *.layout.js
  |
  v
[4. Superviseur PID 1 Mode A + Maillage direct UDS / TCP / HTTP+WS]
  - Démarre les workers dans l'ordre topologique avec readiness active (`op_id = 0` `ping` -> `pong`)
  - Pool multi-processus PHP (`php_pool_size > 1`, `php_max_requests`) via proxy UDS round-robin
  - Backoff exponentiel, détection de crash-loop, endpoint `/healthz` et `SIGTERM` en ordre inverse
  - `omnipurs build --release` / `--dist` produit un dossier autonome `.omnipurs/dist/`
```

## 2. Pourquoi `Omni.Split` s'exécute avant PBO

Dans `mu`, les `Mu.CoreFn.Module` conservent les `TypeApp` explicites (`@Go`, `@Rust`, `@JS`, `@PHP`, `@Browser`), les annotations de types complètes (`ann.typ`), les `dataDecls` et les `sourceSpan`.

En découpant avant PBO :
1. Aucun inlining cross-runtime ne mélange les bindings FFI de deux cibles.
2. PBO optimise ensuite séparément chaque tranche, y compris les codecs synthétisés par `Omni.CodecGen`.

Note sur l'intégration in-process des backends : les 5 worktrees actuels de `purescript-backend-optimizer-*` (`gopurs`, `phpurs`, `purjs`, `purust`, `purwgsl`) épinglent encore des commits divergents (`d281835`, `a9956e7`, `e844c48`) partageant les mêmes noms de modules `PureScript.Backend.Optimizer.*`. Tant que PBO n'est pas unifié en amont, le pipeline parallèle `--from-corefn` combiné à `mu` en mémoire, aux écritures diff-aware, au cache stdlib `.omnipurs-cache/` et à l'early cutoff à 0 ms par tranche garantit l'isolation complète des backends.

## 3. Protocole binaire v1 (UDS, TCP, HTTP et WebSocket)

### Handshake interne (UDS / TCP)
- Client -> Serveur : `"OMNI"` (4 octets) + `version = 1` (1 octet) + `hash_len` (`u16` LE) + `OMNI_SCHEMA_HASH`.
- Serveur -> Client : `0x00` (OK) ou `0x01` + `msg_len` (`u16` LE) + erreur UTF-8.

### Framing multiplexé (header fixe 12 octets, little-endian)

| Offset | Taille | Champ | Description |
| --- | --- | --- | --- |
| `0` | 4 (`u32`) | `payload_len` | Longueur du payload en octets |
| `4` | 4 (`u32`) | `req_id` | Identifiant de requête corrélé dans la réponse |
| `8` | 2 (`u16`) | `op_id` | `0` réservé au `ping`, endpoints générés à partir de `1` |
| `10` | 1 (`u8`) | `flags` | `0x00` unaire, `0x01` chunk stream, `0x02` fin stream, `0x03` erreur stream |
| `11` | 1 (`u8`) | `status` | `0` OK, `1` erreur UTF-8 |
| `12` | `payload_len` | `payload` | Valeurs encodées par `Omni.CodecGen` |

### Frontière publique `Browser <-> Backend`
- HTTP binaire : `POST /_omni/<op_id>` (`Content-Type: application/octet-stream`, header `X-Omni-Schema-Hash`, `Authorization: Bearer ...` ou cookie `omni_session`).
- WebSocket binaire : `GET /_omni/ws?schema=<hash>&token=<bearer>` utilisant le même framing 12 octets (unaire et streaming).
- Durcissement : limite `OMNI_MAX_PUBLIC_FRAME_BYTES` (défaut 4 Mo -> HTTP 413), vérification du hash (HTTP 409), profondeur max de décodage récursif 64, bornage des tailles de tableaux/chaînes, et récupération des erreurs de décodage (HTTP 400 sans arrêt du serveur).

### Encodage des valeurs (`Omni.Wire`)
Little-endian, sans noms de clés sur le fil :
- `Unit` (0 octet), `Boolean` (1 octet), `Int` (`i32`), `Number` (IEEE-754 `f64`), `Char` (code point `i32`).
- `String` (`i32` longueur UTF-8 + octets), `Bytes` / `Node.Buffer` / `ImmutableBuffer` / `ArrayBuffer` (`i32` longueur + octets bruts).
- `Array a` (`i32` longueur + éléments), `Record` (champs triés alphabétiquement), `ADT` (tag `u8` + champs), `Newtype` / `Handle t a` (représentation sous-jacente, `Int` pour `Handle`).

## 4. Pattern FFI minimale (recommandé)

Comme le code PureScript pur se compile vers toutes les cibles, gardez le pattern-matching d'ADTs et la logique métier en PureScript pur côté cible, et limitez le fichier FFI natif (`.rs`, `.go`, `.php`, `.js`) aux types primitifs (`Int`, `Number`, `String`, `Bytes`) appelés via `liftOnEffect` :

```purescript
data BufferOp = XorMask Int | WeightedReverse

runOpOnRust :: BufferOp -> Bytes -> On Rust Int
runOpOnRust op payload = case op of
  XorMask mask    -> liftOnEffect (xorAndChecksum mask payload)
  WeightedReverse -> liftOnEffect (reverseAndChecksum payload)
```

Le fichier `RustOps.rs` n'expose jamais de callbacks `On` ni de layout interne d'ADT. Un exemple complet tourne dans [`tests/dx-suite/src/Main.purs`](../tests/dx-suite/src/Main.purs).

## 5. Déploiement Mode A et variables 12-Factor

`omnipurs build --release` (ou `--dist`) génère `.omnipurs/dist/` contenant `omnipurs`, les artefacts des seuls runtimes actifs et `build-manifest.json` en chemins relatifs. Un `Dockerfile` Mode A tient en quelques lignes :

```dockerfile
FROM debian:bookworm-slim
WORKDIR /app
COPY .omnipurs/dist /app
ENV OMNI_RUN_DIR=/tmp/omnipurs OMNI_HEALTHZ_ADDR=:8081
ENTRYPOINT ["/app/omnipurs", "serve", "/app"]
```

Variables reconnues :
- `OMNI_RUN_DIR` : dossier sockets UDS, `manifest.json` et fichiers `Omni.Shm` (défaut `/tmp/omnipurs`, compatible `readOnlyRootFilesystem`).
- `OMNI_SELF`, `OMNI_LISTEN` (`unix://...` ou `tcp://...`), `OMNI_ADDR_<TARGET>`, `OMNI_SCHEMA_HASH`.
- `OMNI_HTTP_ADDR`, `OMNI_STATIC_DIR`, `OMNI_MAX_PUBLIC_FRAME_BYTES`, `OMNI_HEALTHZ_ADDR`.
- `OMNI_CALL_TIMEOUT_MS` (défaut 30000), `OMNI_MAX_REQUESTS`, `OMNI_TRACE=1`.
