# Test App for Various Technologies

## This repository is not officially verified, tested or supported. ##

This repo is for my testing of kubernetes platforms

## Branches

- `main` — Kubernetes manifests live in `k8s/base` with one Kustomize overlay per flavor under `k8s/overlays/` (`main` = plain, `newrelic`, `otel`). The collector's own Helm values for the otel flavor are in `k8s/overlays/otel/extras/your-custom-values.yaml`.
- `newrelic` / `otel` — older per-flavor copies of the manifests, kept for reference.
- `azure-functions-newrelic` — the Azure Functions deploy/test scripts (`azure-functions/`) wired with `NEW_RELIC_APP_NAME`/`NEW_RELIC_LICENSE_KEY` for `hello`, `world`, and `frontend`. Matches the same-named branch in those three services' own repos; `loadgen` stays on `main` throughout.

## Service interaction

```
  loadgen
     │
     ▼
  frontend
     │
     ├─────────────────────┐
     ▼                     ▼
   hello           world / world-ruby
     │              (split by RUBY_WORLD %)
     ▼
  weather / weather-java
     │
     ▼
   mysql
```

`loadgen` polls `frontend` in a loop. `frontend` calls `hello`, then randomly
picks `world` (Python) or `world-ruby` (Ruby) per request. `hello` randomly
calls `weather`, randomly aborts with an HTTP 500, or just returns - all
three are intentional, configurable fault-injection points, not bugs.

### Weather database (MySQL)

Both weather services read and write a MySQL 8.4 `weather` database so New
Relic can link the APM services to the database entity. The schema and seed
data are in `k8s/base/mysql/initdb.sql`, which both docker compose and k8s use:
20 stations, 30 days of hourly observations, and an hourly MySQL event that
keeps adding new readings. On each `/weatherforecast` request a service:

1. picks a random station (`ORDER BY RAND()`, on purpose)
2. reads its latest observation and its 24h high/low
3. on `SLOW_QUERY_PCT`% of requests (default 100), also runs a slow "anomaly"
   query: a correlated subquery on an unindexed column (1-2s)
4. on `REPORT_LOCK_PCT`% of requests (default 2), acts as a reporting job: locks
   the last hour of `forecast_requests` with `SELECT ... FOR UPDATE` and holds the
   lock for `REPORT_LOCK_SECONDS` (default 30). Under `REPEATABLE-READ` that also
   blocks new inserts, so step 5 waits in every other request until it commits.
5. inserts a row into `forecast_requests`

Connection settings: `DB_HOST`/`DB_PORT`/`DB_NAME`/`DB_USER`/`DB_PASSWORD`
(defaults `mysql`/`3306`/`weather`/`doodle`/`doodle`). The monitoring user is
`newrelic`/`newrelic`, and performance_schema consumers are on for query
monitoring. The `newrelic` compose flavor also runs the infrastructure agent with
`nri-mysql` (`docker/newrelic/nri-mysql.yml`). In k8s, MySQL uses `emptyDir`
storage, so the database is re-seeded whenever the pod restarts.

For DB360 in k8s, use the `main` overlay. It instruments both weather services,
including .NET, and points them at `mysql.supreme-doodle.svc.cluster.local`.
MySQL itself is monitored by New Relic's `mysql-otel` chart: an NRDOT collector
with the `nrmysql` receiver, pointed at that same host. It reuses nri-bundle's
license secret in the `newrelic` namespace. From the repo root:
```
helm upgrade --install mysql-otel newrelic/mysql-otel -n newrelic \
  -f k8s/overlays/main/extras/mysql-otel-values.yaml
```
If nri-bundle also runs `nri-mysql`, remove it so the database reports only
through NRDOT:
```
helm upgrade newrelic-bundle newrelic/nri-bundle -n newrelic --reuse-values \
  --set 'newrelic-infrastructure.integrations.mysql-config\.yml=null'
```

### Deploy on local Docker

Run everything below from the `docker` directory.

**Default: build the images locally from source**

This is the default. The compose file builds each service from a sibling
checkout, so clone these repos into the same parent folder as `supreme-doodle`:

- `gitops-doodle-frontend`
- `gitops-doodle-hello`
- `gitops-doodle-world`
- `gitops-doodle-world-ruby`
- `gitops-doodle-weather`
- `gitops-doodle-weather-java`
- `gitops-doodle-ui`
- `gitops-doodle-loadgen`

Requirements:

- Docker with Compose v2.24 or newer (`docker compose version`).
- The sibling repos above, at `../../gitops-doodle-*` relative to `docker/`.
- Optional: on a network that intercepts TLS, point `EXTRA_CA_FILE` at your CA PEM so builds trust it:
  ```bash
  export EXTRA_CA_FILE=$PWD/certs/extra-ca.pem
  ```

```bash
cd docker
docker compose up -d --build
```

**Alternative: pull the published images from ghcr.io**

No sibling repos or local builds are needed. The `docker-compose.ghcr.yml`
override swaps every service to its published image (`:plain`, and `:latest`
for loadgen):

```bash
cd docker
docker compose -f docker-compose.yml -f docker-compose.ghcr.yml up -d
```

The override needs Compose v2.24 or newer too. If the ghcr packages are private,
run `docker login ghcr.io` first.

**Local Docker with the New Relic agent** (sends straight to New Relic, no collector)

From the `docker` directory:
```bash
export NEW_RELIC_LICENSE_KEY=your-license-key
docker compose -f docker-compose.yml -f docker-compose.newrelic.yml up -d --build
```

To add a suffix to every New Relic app name (for example `doodle-world-test`), set `NR_APP_NAME_SUFFIX` in the shell or in `docker/.env`:
```bash
export NR_APP_NAME_SUFFIX=-test
```

### Deploy on K8S
```
cd k8s
kubectl apply -k overlays/main        # plain (no agent)
kubectl apply -k overlays/newrelic    # New Relic agent
kubectl apply -k overlays/otel        # OpenTelemetry

```

### Deploy on Azure Container apps with New Relic agent

```
cd azure-container-apps
export NEW_RELIC_LICENSE_KEY=YOUR NEW RELIC LICENSE KEY
az group create --name supreme-doodle  --location eastus2 
az containerapp compose create -g supreme-doodle --environment supreme-doodle 
```
### Deploy on Azure Functions ###

Deploys `loadgen`, `frontend`, `hello`, and `world` as Azure Function Apps
instead of containers. See [azure-functions/README.md](azure-functions/README.md)
for prerequisites, the deploy script, and a local-testing script that runs
all four via Azure Functions Core Tools without touching Azure at all.

### Deploy on K8S with Argo ###
```
argocd app create doodle-loadgen --repo https://github.com/scrogatl/gitops-doodle-loadgen.git --path . --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc 

argocd app create doodle-hello --repo https://github.com/scrogatl/gitops-doodle-hello.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1 --sync-policy automated --revision main

argocd app create doodle-frontend --repo https://github.com/scrogatl/gitops-doodle-frontend.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1  --sync-policy automated --revision main

argocd app create doodle-world-ruby --repo https://github.com/scrogatl/gitops-doodle-world-ruby.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1 --sync-policy automated --revision main

argocd app create doodle-world  --repo https://github.com/scrogatl/gitops-doodle-world.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1 --sync-policy automated --revision main

argocd app create doodle-weather  --repo https://github.com/scrogatl/gitops-doodle-weather.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1 --sync-policy automated --revision main

argocd app create doodle-weather-java  --repo https://github.com/scrogatl/gitops-doodle-weather-java.git --path helm-chart --dest-namespace supreme-doodle --dest-server https://kubernetes.default.svc --helm-set replicaCount=1 --sync-policy automated --revision main
```

### Change the label: "app.kubernetes.io/name:"


Changes/appends '3040' to the label (for reporting into New Relic):

```
kustomize build k8s/overlays/main | sed -r 's/(.*app.kubernetes.io\/name: doodle-.*)/\1-3040 /' | kubectl apply -f -

```
### doodle-world now has Prometheus metrics counter for requests

Must add annotation to have New Relic scrape prometheus metrics like so

``` 
POD=`k get pods -n supreme-doodle | grep -i world | grep -v  ruby | grep Running | awk '{print $1}' `; k annotate pods $POD -n supreme-doodle   newrelic.io/scrape="true" ```
```

#### The source for these are in the ```gitops-doodle-``` repos: 

```
git clone https://github.com/scrogatl/gitops-doodle-loadgen.git
git clone https://github.com/scrogatl/gitops-doodle-frontend.git
git clone https://github.com/scrogatl/gitops-doodle-hello.git
git clone https://github.com/scrogatl/gitops-doodle-world.git
git clone https://github.com/scrogatl/gitops-doodle-world-ruby.git
git clone https://github.com/scrogatl/gitops-doodle-weather.git
git clone https://github.com/scrogatl/gitops-doodle-weather-java.git
```



### These are examples only and are NOT intended for any serious use! ###

