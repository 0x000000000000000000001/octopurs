# `octopurs` Roadmap (v0.3 -> v1.0)

*Toutes les fondations v0.1/v0.2 (embed `mu`, `Octo.Split`, `Octo.CodecGen`, Go/Rust/JS/PHP/Browser/WGSL, UDS/TCP/HTTP/WS, pools PHP, PID 1, `dev --watch`, `Octo.Shm`, `Octo.Test`, mode CLI lazy mono-binaire + daemon TTL, 15 suites de tests) sont terminées.*

Ce plan couvre les chantiers de maturité production vers la v1.0 :

## 1. Placement vérifié dès l'IDE (`purs` / LSP)
- [ ] Introduire la typeclass `class CanCall (from :: Type) (to :: Type)` dans `lib/src/Octo.purs` avec messages d'erreur `Prim.TypeError.Fail` pour les frontières interdites (`Browser -> PHP`, `Browser -> WGSL`, `Serveur -> Browser`).
- [ ] Appliquer `CanCall` sur `call` et `callStream`, tout en conservant `OctoPlacementError` dans `Octo.Split` en défense en profondeur et en gérant le dictionnaire `CanCall` lors du rewriting CoreFn.
- [ ] Vérifier par test que `Browser -> PHP`, `Browser -> WGSL` et `Go -> Browser` échouent dès le typechecker `mu` / `purs` avec le message d'erreur explicite.

## 2. Parallélisme natif dans `On t`
- [ ] Ajouter `par2`, `par3`, `parAll`, `parTraverse` dans `lib/src/Octo.purs` (purement sur la continuation `On` sans dépendance `aff` et sans `unsafeCoerce`).
- [ ] Tirer parti des sockets UDS multiplexées par `req_id` pour exécuter plusieurs `call @Target` en parallèle réel (avec court-circuit propre sur erreur).
- [ ] Valider par un test chronométré (`par2` / `parAll` sur `@Rust` + `@JS` en parallèle réel + propagation d'erreur).

## 3. Propagation d'annulation (`CANCEL`) et deadlines
- [ ] Étendre le protocole filaire v1 (rétrocompatible) avec la trame `flags = 0x04` (`CANCEL`) par `req_id`.
- [ ] Exposer `withTimeout :: forall t a. Int -> On t a -> On t a` et `isCancelled :: forall t. On t Boolean` dans `Octo`.
- [ ] Propager `CANCEL` côté clients (`Go`, `Rust`, `JS`) sur timeout ou fermeture de requête HTTP/WS publique, et gérer l'état d'annulation côté workers (`Go`, `Rust`, `JS`, `PHP`) sans fermer la connexion persistante.
- [ ] Valider par un test d'annulation de bout en bout (timeout + arrêt coopératif du worker + survie de la connexion UDS).

## 4. Backpressure créditée sur `callStream`
- [ ] Étendre le protocole filaire v1 avec la trame `flags = 0x05` (`STREAM_CREDIT`, payload `u32 LE` nombre de chunks autorisés) et fenêtre configurable via `OCTO_STREAM_WINDOW` (défaut `64`).
- [ ] Implémenter la régulation par crédits dans `Runtime.go`, `Runtime.rs`, `Runtime.js` (et support cohérent sur `Runtime.php`) afin de borner la mémoire entre un producteur rapide et un consommateur lent.
- [ ] Valider par un test avec petite fenêtre (`OCTO_STREAM_WINDOW=4`) et consommateur lent sur un flux de 24 chunks.

## 5. Durcissement Web & Observabilité production
- [ ] Ajouter la gestion CORS (`OCTO_CORS_ORIGINS`, preflight `OPTIONS`) et la protection CSRF (`403 Forbidden` si cookie `octo_session` avec `Origin` non autorisé sans `Bearer`) dans les 3 gateways publiques (`Runtime.go`, `Runtime.rs`, `Runtime.js`).
- [ ] Ajouter la reconnexion WebSocket automatique (backoff exponentiel) dans `lib/browser-ffi/Octo/Runtime.js`.
- [ ] Propager `X-Octo-Trace-Id` (`HttpContext.traceId`) et un `trace_id` dans les logs `[ipc]` (`trace=<id>`).
- [ ] Exposer `GET /metrics` au format texte Prometheus sur le serveur `/healthz` du superviseur (`Host.go`) : `octopurs_worker_up`, `octopurs_worker_restarts_total`, `octopurs_uptime_seconds`.
- [ ] Valider CORS, rejet CSRF `403`, reconnexion WS, `trace_id` et scraping `/metrics` dans la suite de tests.

## 6. Tooling, diagnostic & CI
- [ ] Ajouter `octopurs doctor` (vérification de tous les backends, outils système, chemins résolus et cache stdlib) + résolution portable via `OCTOPURS_BIN_DIR` et le répertoire voisin de `octopurs`.
- [ ] Ajouter un workflow `.github/workflows/ci.yml` (vérifications, build et tests Linux + macOS).
- [ ] Mettre à jour `README.md` et `docs/architecture.md` pour refléter toutes les nouveautés.

## Suite vers v1.0 (dépendances externes)
- [ ] Brancher de nouveaux backends PureScript au fil de leur maturité (`javapurs`, `sharpurs`, Python, etc.).
- [ ] Publier des archives binaires multi-OS (GitHub Releases / Homebrew) embarquant la toolchain complète.
