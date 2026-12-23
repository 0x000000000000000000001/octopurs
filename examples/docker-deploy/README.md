# Mode A Docker, Swarm/Portainer & Kubernetes Deployment Example

Cet exemple combine **Go + PHP (pool de 2 workers recyclés toutes les 3 requêtes) + Rust** et génère ses artefacts de déploiement Mode A directement depuis le graphe statique `Omni.Split`.

## Commandes

Depuis la racine de `omnipurs` :

```bash
# 1. Compiler les artefacts (.omnipurs/build-manifest.json + binaires)
./bin/omnipurs build examples/docker-deploy

# 2. Exécuter en Mode A sans recompiler (exactement comme en conteneur Docker PID 1)
OMNI_RUN_DIR=/tmp/omnipurs-demo ./bin/omnipurs serve examples/docker-deploy

# 3. Générer Dockerfile (Mode A minimal), docker-compose.yml (Swarm/Portainer) et manifestes K8s
./bin/omnipurs emit docker examples/docker-deploy
./bin/omnipurs emit k8s examples/docker-deploy
```

Note : le `Dockerfile` généré copie `.omnipurs/dist` dans `/app`, n'installe **que** `php-cli` (pas Node.js, puisque JS n'est pas utilisé dans ce graphe) et configure un utilisateur non-root, `OMNI_RUN_DIR=/tmp/omnipurs`, `HEALTHCHECK CMD ["/app/omnipurs", "healthcheck"]` et `ENTRYPOINT ["/app/omnipurs", "serve", "/app"]`.
