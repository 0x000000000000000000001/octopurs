# `octopurs` Roadmap (v0.3 -> v1.0)

*Toutes les fondations v0.1/v0.2 (embed `mu`, `Octo.Split`, `Octo.CodecGen`, Go/Rust/JS/PHP/Browser/WGSL, UDS/TCP/HTTP/WS, pools PHP, PID 1, `dev --watch`, `Octo.Shm`, `Octo.Test`, mode CLI lazy mono-binaire + daemon TTL) ainsi que les chantiers de maturité v0.3 et le packaging autonome (19 suites de tests de bout en bout) sont terminés.*

## 1. Placement vérifié dès l'IDE (`purs` / LSP)
- [x] Introduire la typeclass `class CanCall (from :: Type) (to :: Type)` dans `lib/src/Octo.purs` avec messages d'erreur `Prim.TypeError.Fail` pour les frontières interdites (`Browser -> PHP`, `Browser -> WGSL`, `Serveur -> Browser`), et typer `runMain :: forall @t. On t Unit -> Effect Unit`.
- [x] Appliquer `CanCall` sur `call` et `callStream`, tout en conservant `OctoPlacementError` dans `Octo.Split` en défense en profondeur et en déballant le dictionnaire `CanCall` lors du rewriting CoreFn.
- [x] Vérifier par test que `Browser -> PHP`, `Browser -> WGSL` et `Go -> Browser` échouent dès le typechecker `mu` / `purs` avec le message d'erreur explicite (`Tests 9 et 14`).

## 2. Parallélisme natif dans `On t`
- [x] Ajouter `par2`, `par3`, `parAll`, `parTraverse` dans `lib/src/Octo.purs` (purement sur la continuation `On` sans dépendance `aff` et sans `unsafeCoerce`).
- [x] Tirer parti des sockets UDS multiplexées / poolées pour exécuter plusieurs `call @Target` en parallèle réel sur Go (goroutines avec propagation de contexte), Rust (`std::thread::scope` + pool de connexions sans verrou global) et JS/Browser (event loop).
- [x] Valider par un test chronométré (`Test 16` : `par2` / `par3` / `parAll` / `parTraverse` depuis `@Go` et depuis `@Rust` en ~226 ms au lieu de 440 ms séquentiels).

## 3. Propagation d'annulation (`CANCEL`) et deadlines
- [x] Étendre le protocole filaire v1 (rétrocompatible) avec la trame `flags = 0x04` (`CANCEL`) par `req_id`.
- [x] Exposer `withTimeout :: forall t a. Int -> On t a -> On t a` et `isCancelled :: forall t. On t Boolean` dans `Octo`.
- [x] Propager `CANCEL` côté clients (`Go`, `Rust`, `JS`) sur timeout ou fermeture de requête HTTP/WS publique, et gérer l'état d'annulation côté workers (`Go`, `Rust`, `JS`, `PHP`) sans fermer la connexion persistante.
- [x] Valider par un test d'annulation de bout en bout (`Test 16` : `withTimeout 90`, arrêt coopératif `isCancelled` côté Rust, et survie de la connexion UDS persistante sur l'appel suivant).

## 4. Backpressure créditée sur `callStream`
- [x] Étendre le protocole filaire v1 avec la trame `flags = 0x05` (`STREAM_CREDIT`, payload `u32 LE` nombre de chunks autorisés) et fenêtre configurable via `OCTO_STREAM_WINDOW` (défaut `64`).
- [x] Implémenter la régulation par crédits dans `Runtime.go`, `Runtime.rs`, `Runtime.js` (et support cohérent sur `Runtime.php`) afin de borner la mémoire entre un producteur rapide et un consommateur lent.
- [x] Valider par un test avec petite fenêtre (`Test 17` : `OCTO_STREAM_WINDOW=4` et consommateur lent sur 24 chunks Rust et 16 chunks JS).

## 5. Durcissement Web & Observabilité production
- [x] Ajouter la gestion CORS (`OCTO_CORS_ORIGINS`, preflight `OPTIONS`) et la protection CSRF (`403 Forbidden` si cookie `octo_session` avec `Origin` non autorisé sans `Bearer`) dans les 3 gateways publiques (`Runtime.go`, `Runtime.rs`, `Runtime.js`).
- [x] Ajouter la reconnexion WebSocket automatique (backoff exponentiel) dans `lib/browser-ffi/Octo/Runtime.js`.
- [x] Propager `X-Octo-Trace-Id` (`HttpContext.traceId`) et un `trace_id` dans les logs `[ipc]` (`trace=<id>`).
- [x] Exposer `GET /metrics` au format texte Prometheus sur le serveur `/healthz` du superviseur (`Host.go`) : `octopurs_uptime_seconds`, `octopurs_supervisor_healthy`, `octopurs_worker_up`, `octopurs_worker_restarts_total`, plus compteurs et histogrammes de latence par endpoint (`octopurs_rpc_requests_total`, `octopurs_rpc_duration_seconds_{bucket,sum,count}`) collectés en UDP local non bloquant (`OCTO_METRICS_UDP`).
- [x] Valider CORS, rejet CSRF `403`, reconnexion WS, `X-Octo-Trace-Id` et scraping `/metrics` (workers + histogrammes RPC) dans la suite de tests (`Test 18`).

## 6. Tooling, distribution autonome & CI
- [x] Ajouter `octopurs doctor`, la détection automatique du mode `standalone bundle` vs `dev checkout` dans `Pipeline.purs`, et le cache writable (`OCTOPURS_CACHE_DIR` / `~/.cache/octopurs`).
- [x] Ajouter `scripts/package-release.sh` (`make release-bundle` / `make release-bundle-native`), l'installeur clé en main `install.sh`, la formule Homebrew `Formula/octopurs.rb`, et les workflows `.github/workflows/ci.yml` + `.github/workflows/release.yml`.
- [x] Valider le bundle autonome (~25 Mo en mode portable) installé via `install.sh` avec `OCTOPURS_HOME=""` et `OCTOPURS_HTDOCS="/nonexistent"` sur les 4 runtimes Go/Rust/JS/PHP (`Test 19`).
- [x] Mettre à jour `README.md` et `docs/architecture.md`.

## Suite vers v1.0 (dépendances externes)
- [ ] Brancher de nouveaux backends PureScript au fil de leur maturité (`javapurs`, `sharpurs`, Python, etc.).
- [ ] Couper le premier tag `v0.3.0` sur GitHub (avec `OCTOPURS_TOOLCHAIN_READY=1` ou upload du bundle) pour publier les binaires et activer les tests multi-OS complets en CI.
