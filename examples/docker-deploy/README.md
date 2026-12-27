# Single-Container Docker, Swarm/Portainer & Kubernetes Example

This example combines **Go + PHP (a pool of 2 workers recycled every 3 requests) + Rust** in one container supervised by `octopurs serve` as PID 1, with generated Docker, Swarm/Portainer, and Kubernetes deployment files.

## Run

One command from the `octopurs` root directory (builds `.octopurs/dist/` and runs it with `octopurs serve`):

```bash
./examples/docker-deploy/test.sh
```

## Advanced commands

From the `octopurs` root directory:

```bash
# 1. Build artifacts + self-contained .octopurs/dist/ folder (or `octopurs package examples/docker-deploy`)
./bin/octopurs build examples/docker-deploy --release --dist

# 2. Run the prebuilt dist/ folder with zero compiler dependencies (exact same command as inside Docker)
OCTO_RUN_DIR=/tmp/octopurs-demo ./bin/octopurs serve examples/docker-deploy/.octopurs/dist

# 3. Regenerate Dockerfile, docker-compose.yml (Swarm/Portainer), and Kubernetes manifests
./bin/octopurs emit docker examples/docker-deploy
./bin/octopurs emit k8s examples/docker-deploy
```

The generated `Dockerfile` copies `.octopurs/dist` into `/app`, installs **only** `php-cli` (no Node.js since JS is not used by this app), runs as a non-root user with `OCTO_RUN_DIR=/tmp/octopurs`, and configures `HEALTHCHECK CMD ["/app/octopurs", "healthcheck"]` and `ENTRYPOINT ["/app/octopurs", "serve", "/app"]`.
