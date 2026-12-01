# Kubernetes deployment

The automated deployment script (`.\scripts\deploy-k8s.ps1`) waits for the
application and monitoring rollouts, opens separate PowerShell windows for the
Minikube tunnel and port-forwards, and checks API health/readiness, analytics,
Ingress routing, Grafana, Prometheus scraping, and HPA metrics. The optional
`-RunLoadTest` switch starts the five-minute Locust test in its own window.
The load test is opt-in because it consumes cluster resources. An already
running Minikube profile is reused rather than restarted. If the Metrics API
does not become available, the script prints APIService status, metrics-server
Pods/Service/endpoints/logs, and a direct Metrics API request for diagnosis. It
also checks node and Pod metrics, prints the HPA status, and compares
metrics-server restart counts before and after deployment. Port-forward
windows start without loading the user's PowerShell profile, and the script
allows up to 60 seconds for each local port to become available. Each run
writes a full transcript and separate port-forward window logs under `logs/`;
the directory is ignored by Git. An Ingress or Grafana/Prometheus health-check
failure also records cluster, controller, Metrics API, and Docker diagnostics.
Before opening port-forwards, the script waits for Ready endpoints on the API,
Ingress controller, Prometheus, and Grafana Services.
Each run rebuilds the service image, loads it into Minikube, and restarts the
Deployment so the cluster does not keep running an older image with the same tag.
With `-RunLoadTest`, the script also saves the five-minute Locust HTML and CSV
reports under `logs/` (ignored by Git), sends traffic through Ingress, and logs
HPA/Pod resource snapshots every 15 seconds during the test.

The commands below use a single-node Minikube profile to leave memory for
Docker Desktop and the monitoring stack. Build `go-service:1.0` from the
project root before deploying.

```powershell
minikube start --profile highload-ai-service --driver=docker --cpus=2 --memory=2800mb
kubectl config use-context highload-ai-service
minikube addons enable metrics-server
minikube image load go-service:1.0

helm repo add bitnami https://charts.bitnami.com/bitnami --force-update
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo update

helm upgrade --install redis bitnami/redis `
  --values deploy/helm/redis-values.yaml `
  --wait --timeout 10m

kubectl apply -f deploy/k8s/go-service.yaml -f deploy/k8s/hpa.yaml
kubectl rollout status statefulset/redis-master --timeout=5m
kubectl rollout status deployment/go-service --timeout=5m

helm upgrade --install monitoring prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  --values deploy/helm/kube-prometheus-stack-values.yaml `
  --wait --timeout 15m

kubectl apply -f deploy/k8s/monitoring.yaml
```

Wait for `kubectl top pods` to return CPU and memory values before capturing the
HPA screenshot. The HPA should show two replicas and CPU below its 70% target.

For Locust, forward the service in a separate terminal:

```powershell
kubectl port-forward svc/go-service 18080:8080
```

Then run the load test and analytics validation:

```powershell
python -m venv .venv-loadtest
.\.venv-loadtest\Scripts\python.exe -m pip install -r loadtest/requirements.txt
.\.venv-loadtest\Scripts\locust.exe -f loadtest/locustfile.py --host http://127.0.0.1:18080 `
  --users 100 --spawn-rate 20 --run-time 5m --headless
.\scripts/validate.ps1 -BaseUrl http://127.0.0.1:18080
```

While Locust is running, collect a local CPU profile from the Compose service:

```powershell
.\scripts\profile.ps1 -Seconds 30
```

The pprof listener is enabled only when `PPROF_ADDR` is set. Compose binds its
host port to `127.0.0.1`; do not expose port 6060 publicly.
