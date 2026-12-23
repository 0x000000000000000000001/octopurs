# Architecture de `omnipurs`

`omnipurs` est un compilateur multi-tier polyglotte pour PureScript 0.15 et un superviseur de runtimes sur Unix Domain Sockets (UDS).

## 1. Pipeline de compilation (100 % PureScript + `mu` embarqué)

```text
Code PureScript standard (100 % compatible purs / LSP)
  │
  ▼
[1. mu (in-memory)]
  Typecheck unique de tout le projet -> Mu.CoreFn.Module (TAST v3)
  │
  ▼
[2. Omni.Split + Omni.CodecGen (avant PBO)]
  - Détecte chaque `callOn @Target body` (y compris imbriqués : Go -> PHP -> Rust)
  - Calcule les variables locales libres avec projection narrowing (`invoice.country`)
  - Valide la sérialisabilité Wire (rejette closures / types opaques non-Handle)
  - Synthétise les codecs binaires top-level dans `Omni.Gen.Codecs` depuis `mu.dataDecls` (y compris ADTs récursifs et mutuellement récursifs)
  - Lambda-lift les endpoints dans `Omni.Gen.Worker<Target>` (op_id = 0 réservé à `ping`)
  - Remplace les appels clients par `Omni.invokeRpc`
  - Découpe l'IR par cible au niveau déclaration (aucune fuite FFI inter-runtimes)
  - Calcule le graphe d'appels, l'ordre topologique et le `schema_hash` SHA-256
  │
  ▼
[3. PBO + Backends natifs en parallèle (`--from-corefn`)]
  ├── Go   -> gopurs -> .omnipurs/bin/omni-go
  ├── Rust -> purust -> .omnipurs/bin/omni-rust
  ├── JS   -> purjs  -> .omnipurs/corefn/js/.../main.bundle.mjs
  └── PHP  -> phpurs -> .omnipurs/corefn/php/.../main.bundle.php
  │
  ▼
[4. Superviseur étoile (control plane) + Maillage direct UDS / TCP (data plane)]
  - Injecte `OMNI_LISTEN=unix://...` (ou `tcp://...`), `OMNI_ADDR_<TARGET>=...`, `OMNI_SCHEMA_HASH`
  - Démarre les workers dans l'ordre topologique (ex. rust -> js -> php -> go) avec readiness active via `op_id = 0` (`ping` -> `pong`)
  - Redémarre automatiquement les workers recyclés (`OMNI_MAX_REQUESTS`), trace `[ipc]` et propage SIGTERM (exécutant les destructeurs `resourceWithClose`)
```

## 2. Pourquoi `Omni.Split` s'exécute avant PBO

Dans `mu`, les `Mu.CoreFn.Module` conservent intacts :
- les `TypeApp` explicites (`@Go`, `@Rust`, `@JS`, `@PHP`),
- les annotations de types complètes (`ann.typ`) et les `dataDecls`,
- les `sourceSpan` d'origine (utilisés par `omnipurs inspect` et les traces `[ipc]`).

En découpant avant PBO :
1. Aucun inlining cross-runtime ne peut mélanger des bindings FFI de deux cibles.
2. Chaque tranche produite est un graphe valide de `Mu.CoreFn.Module`, donc PBO optimise ensuite séparément chaque runtime, y compris les encodeurs/décodeurs binaires générés par `Omni.CodecGen`.

## 3. Protocole binaire UDS (v1)

### Handshake de connexion
À l'ouverture d'une connexion UDS persistante :
- Client -> Serveur : `"OMNI"` (4 octets) + `version = 1` (1 octet) + `hash_len` (`u16` LE) + `OMNI_SCHEMA_HASH` (UTF-8).
- Serveur -> Client : `0x00` (OK) ou `0x01` + `msg_len` (`u16` LE) + message UTF-8 avant fermeture.

### Framing multiplexé (header fixe de 12 octets, little-endian)

| Offset | Taille | Champ | Description |
| --- | --- | --- | --- |
| `0` | 4 (`u32`) | `payload_len` | Longueur du payload en octets |
| `4` | 4 (`u32`) | `req_id` | Identifiant de requête corrélé dans la réponse |
| `8` | 2 (`u16`) | `op_id` | `0` réservé au healthcheck `ping`, endpoints générés à partir de `1` |
| `10` | 1 (`u8`) | `flags` | `0` (RPC standard) |
| `11` | 1 (`u8`) | `status` | Requête : `0`. Réponse : `0` (OK), `1` (erreur UTF-8) |
| `12` | `payload_len` | `payload` | Valeurs encodées par `Omni.CodecGen` |

### Encodage des valeurs (`Omni.Wire`)
Little-endian, sans noms de clés sur le fil :
- `Unit` : 0 octet
- `Boolean` : 1 octet (`0` ou `1`)
- `Int` : `i32` (4 octets)
- `Number` : IEEE-754 `f64` (8 octets)
- `Char` : code point `i32` (4 octets)
- `String` : `i32` longueur UTF-8 + octets UTF-8
- `Bytes` : `i32` longueur + octets bruts
- `Array a` : `i32` longueur + éléments encodés séquentiellement
- `Record` : champs triés alphabétiquement, valeurs encodées séquentiellement
- `ADT` : tag `u8` (index du constructeur) + champs du constructeur
- `Newtype` / `Handle t a` : représentation sous-jacente (`Int` pour `Handle t a`)

## 4. Variables d'environnement 12-Factor

Chaque worker généré est autonome et configurable par variables d'environnement (compatible supervision locale, Docker Compose et sidecars Kubernetes) :
- `OMNI_SELF` : nom de la cible courante (`go`, `rust`, `js`, `php`)
- `OMNI_LISTEN` : URI d'écoute (`unix:///path/to/target.sock` ou `tcp://0.0.0.0:9001`)
- `OMNI_ADDR_<TARGET>` : URI d'un pair (`unix:///path/to/peer.sock` ou `tcp://rust-svc:9001`)
- `OMNI_SCHEMA_HASH` : empreinte SHA-256 du schéma d'endpoints et de types
- `OMNI_TRACE` : `1` pour activer les traces `[ipc]` sur `stderr`
- `OMNI_MAX_REQUESTS` : recyclage optionnel des workers PHP après N requêtes

La commande `omnipurs healthcheck <uri> [--schema <hash>]` permet de sonder directement `op_id = 0` (`ping` -> `pong`) en UDS ou TCP pour les probes Docker et Kubernetes.
