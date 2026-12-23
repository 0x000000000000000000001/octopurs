# Real Native Libraries Example (PHP GD + libsodium, Rust PNG parser, Node.js Brotli + Ed25519, Go)

Un seul fichier PureScript ([src/Main.purs](src/Main.purs)) combine de vraies bibliothèques natives de 4 écosystèmes :

- **PHP (`phpurs`)** : extension native **GD** (`imagecreatetruecolor` / `imagepng`) pour générer un vrai PNG binaire + **libsodium** (`sodium_crypto_generichash` BLAKE2b).
- **Rust (`purust`)** : parseur binaire natif d'en-têtes PNG (`IHDR` largeur, hauteur, profondeur et comptage de chunks).
- **Node.js (`purjs`)** : compression **Brotli** (`node:zlib`) et signature cryptographique **Ed25519** (`node:crypto` OpenSSL) avec vérification.
- **Go (`gopurs`)** : orchestrateur principal.

## Exécuter

Depuis la racine de `omnipurs` :

```bash
./bin/omnipurs run examples/real-libs --trace
```
