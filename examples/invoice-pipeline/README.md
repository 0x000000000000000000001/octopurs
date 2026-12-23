# Invoice Pipeline (POC 4 runtimes : Go + PHP + JS + Rust)

Cet exemple montre un programme PureScript unique ([src/Main.purs](src/Main.purs)) qui orchestre **4 runtimes natifs** sans contrat RPC manuel, sans JSON et sans `.proto` :

- **Go (`gopurs`)** : point d'entrée orchestrateur (`Main`).
- **PHP (`phpurs`)** : rendu HTML ([src/Invoice/PhpTwig.php](src/Invoice/PhpTwig.php)) qui appelle lui-même **directement Rust** sur UDS (maillage `Go -> PHP -> Rust` sans rebond par Go).
- **JS (`purjs` / Node.js)** : moteur PDF persistant via `Omni.Resource` + `Handle JS StagedPdf` typé qui traverse l'UDS vers Go puis revient sur JS ([src/Invoice/JsPdf.js](src/Invoice/JsPdf.js)).
- **Rust (`purust`)** : calcul fiscal (retournant l'ADT `TaxRegime`), fonction PureScript pure (`addCanonicalBanner`) compilée en Rust, et signature SHA-256 / HMAC-SHA256 native ([src/Invoice/RustCrypto.rs](src/Invoice/RustCrypto.rs)).

## Ce qui est démontré

1. **Projection narrowing automatique** : dans `callOn @PHP`, l'appel interne `callOn @Rust (RustCrypto.computeTax invoice.country invoice.subtotalCents)` ne capture et ne sérialise que `invoice.country :: Country` et `invoice.subtotalCents :: Int`, jamais tout l'enregistrement `Invoice`.
2. **Codecs binaires générés depuis `mu`** : `Country` (enum ADT), `TaxRegime` (ADT à payloads `Number` et `String`), `Maybe String`, `Array LineItem`, `Record` imbriqués et `Bytes` PDF bruts voyagent tous en binaire sur UDS.
3. **Ressource chaude et handle opaque** : l'exemple traite 2 factures (`FR` et `JP`) et affiche `warmRenderCount=#1` puis `warmRenderCount=#2`, prouvant la persistance du worker JS et la réutilisation des connexions UDS.

## Commandes

Depuis la racine de `omnipurs` :

```bash
# Inspecter le graphe d'appels, les captures et le schema hash
make inspect

# Compiler les 4 runtimes en parallèle et exécuter le pipeline sur UDS
make poc
```
