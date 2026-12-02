# Kubernetes deployment

The automated deployment script (`.\scripts\deploy-k8s.ps1`) waits for the
application and monitoring rollouts, opens separate PowerShell windows for the
Minikube tunnel and port-forwards, and checks API health/readiness, analytics,
Ingress routing, the Grafana dashboard (at least three panels), Prometheus
scraping, Redis connectivity/configuration, and HPA settings/metrics. It checks
the published Ingress address and route. An already running
Minikube profile is reused rather than restarted. `-Reset` deletes only
the `highload-ai-service` profile; it does not touch other Minikube profiles.
Use `-RestartProfile` to stop and then restart only this profile without deleting
its data; this can free host resources before rebuilding and deploying.
Each run rebuilds the service image, loads it into Minikube, and restarts the
Deployment so the cluster does not keep running an older image with the same tag;
it also records and enforces the 300 MiB image-size limit.
The Kubernetes `/readyz` API check runs after Minikube startup and image loading;
Helm release lookups retry transient API errors, and deployment failures collect
Minikube, Kubernetes, and Docker diagnostics.
Starting `minikube tunnel` requests administrator approval through Windows UAC;
the run fails with diagnostics if the Ingress address is not published.
Before touching the cluster, it runs Go race tests, `go vet`, Go build,
PowerShell/Locust syntax checks, and Docker Compose validation. Run only these
checks with `.\scripts\deploy-k8s.ps1 -PreflightOnly`; the full transcript is
saved under `logs/`.
The image is built and size-checked before this script starts Minikube, reducing
resource contention when the profile is stopped.

The script generates or reuses the Grafana admin password in the ignored local
file `logs/grafana-admin-password.txt`, provisions it as a Kubernetes Secret,
and does not print the password to the transcript.
The single-node low-memory profile disables kube-state-metrics and node-exporter;
the application ServiceMonitor, PrometheusRule, Prometheus, and Grafana remain
enabled.

The optional `-RunLoadTest` runs a five-minute Locust test through Ingress and
keeps the deployment script active while it records HPA and Pod metrics every
15 seconds. It measures the run duration and summarizes the Locust CSV; it
fails unless the test lasts at least five minutes and reaches 1000 average RPS,
p95 latency below 50 ms, zero failed requests, and at least four Ready
application replicas.
HTML/CSV reports and raw Locust logs are written under `logs/` (ignored by
Git). The load test is opt-in because it consumes cluster resources.

If metrics-server or the ingress controller is initially unhealthy, the script
records diagnostics and continues the stack update to give the resource-light
configuration a chance to recover the cluster. Final Ingress route and HPA
metrics checks remain strict. If the Metrics API does not become available, the
script prints APIService status, metrics-server Pods/Service/endpoints/logs,
and a direct Metrics API request for diagnosis. It also checks node and Pod
metrics and compares metrics-server restart counts before and after deployment.
Port-forward windows
start without loading the user's PowerShell profile, and the script allows up
to 60 seconds for each local port to become available. Each run writes a full
transcript and separate port-forward window logs under `logs/`. An Ingress or
Grafana/Prometheus health-check failure also records cluster, controller,
Metrics API, and Docker diagnostics. Before opening port-forwards, the script
waits for Ready endpoints on the API, Ingress controller, Prometheus, and
Grafana Services. It exits with an error if application Pod metrics or the HPA
CPU metric remain unavailable after retries, rather than reporting HPA
validation as successful.

For the recommended end-to-end run, prepare Locust once and then run:

```powershell
python -m venv .venv-loadtest
.\.venv-loadtest\Scripts\python.exe -m pip install -r loadtest\requirements.txt
.\scripts\deploy-k8s.ps1 -RunLoadTest
```

The commands below are a manual alternative using a single-node Minikube
profile. They leave memory for Docker Desktop and the monitoring stack.

```powershell
minikube start --profile highload-ai-service --driver=docker --cpus=2 --memory=2800mb
kubectl config use-context highload-ai-service
minikube addons enable metrics-server
minikube addons enable ingress
docker build -t go-service:1.0 .
minikube image load go-service:1.0

helm repo add bitnami https://charts.bitnami.com/bitnami --force-update
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo update

helm upgrade --install redis bitnami/redis `
  --values deploy/helm/redis-values.yaml `
  --wait --timeout 10m

kubectl apply -f deploy/k8s/go-service.yaml -f deploy/k8s/hpa.yaml -f deploy/k8s/ingress.yaml
kubectl rollout status statefulset/redis-master --timeout=5m
kubectl rollout status deployment/go-service --timeout=5m

kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
New-Item -ItemType Directory -Path logs -Force | Out-Null
$grafanaPasswordPath = "logs\grafana-admin-password.txt"
if (-not (Test-Path $grafanaPasswordPath)) {
  [System.IO.File]::WriteAllText(
    (Join-Path (Get-Location) $grafanaPasswordPath),
    ([Guid]::NewGuid().ToString("N") + [Guid]::NewGuid().ToString("N"))
  )
}
$grafanaSecret = kubectl create secret generic monitoring-grafana-admin `
  --namespace monitoring `
  --from-literal=admin-user=admin `
  --from-file="admin-password=$grafanaPasswordPath" `
  --dry-run=client -o yaml
$grafanaSecret | kubectl apply -f -

helm upgrade --install monitoring prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  --values deploy/helm/kube-prometheus-stack-values.yaml `
  --wait --timeout 15m

kubectl apply -f deploy/k8s/monitoring.yaml
```

Wait for `kubectl top pods` to return CPU and memory values before capturing the
HPA screenshot. The HPA should show two replicas and CPU below its 70% target.

For the manual validation script, forward the API Service in a separate terminal:

```powershell
kubectl port-forward svc/go-service 18080:8080
```

For a manual Locust run, forward the Ingress controller in another terminal:

```powershell
kubectl port-forward -n ingress-nginx svc/ingress-nginx-controller 18081:80
```

Then run the load test and analytics validation. The Locust scenario sends the
`highload.local` Host header so traffic is routed through Ingress to the
Deployment's replicas:

```powershell
python -m venv .venv-loadtest
.\.venv-loadtest\Scripts\python.exe -m pip install -r loadtest/requirements.txt
New-Item -ItemType Directory -Path logs -Force | Out-Null
.\.venv-loadtest\Scripts\locust.exe -f loadtest/locustfile.py --host http://127.0.0.1:18081 `
  --users 200 --spawn-rate 40 --run-time 5m --headless `
  --csv logs\locust-manual --csv-full-history --html logs\locust-manual.html
.\scripts/validate.ps1 -BaseUrl http://127.0.0.1:18080
```

The automated `-RunLoadTest` option is preferred: it captures HPA snapshots and
checks the actual RPS, p95 latency, and failure count rather than relying on
configured user count as a proxy for throughput.

For a separate local Docker Compose profiling run (not the Kubernetes Locust
test), collect a CPU profile with:

```powershell
.\scripts\profile.ps1 -Seconds 30
```

The pprof listener is enabled only when `PPROF_ADDR` is set. Compose binds its
host port to `127.0.0.1`; do not expose port 6060 publicly.
