# Single-Container Docker, Swarm/Portainer & Kubernetes Example

This example combines **Go + PHP (a pool of 2 workers recycled every 3 requests) + Rust** in one container supervised by `omnipurs serve` as PID 1, with generated Docker, Swarm/Portainer, and Kubernetes deployment files.

## Commands

From the `omnipurs` root directory:

```bash
# 1. Build artifacts + self-contained .omnipurs/dist/ folder
./bin/omnipurs build examples/docker-deploy --release

# 2. Run the prebuilt dist/ folder with zero compiler dependencies (exact same command as inside Docker)
OMNI_RUN_DIR=/tmp/omnipurs-demo ./bin/omnipurs serve examples/docker-deploy/.omnipurs/dist

# 3. Regenerate Dockerfile, docker-compose.yml (Swarm/Portainer), and Kubernetes manifests
./bin/omnipurs emit docker examples/docker-deploy
./bin/omnipurs emit k8s examples/docker-deploy
```

The generated `Dockerfile` copies `.omnipurs/dist` into `/app`, installs **only** `php-cli` (no Node.js since JS is not used by this app), runs as a non-root user with `OMNI_RUN_DIR=/tmp/omnipurs`, and configures `HEALTHCHECK CMD ["/app/omnipurs", "healthcheck"]` and `ENTRYPOINT ["/app/omnipurs", "serve", "/app"]`.
