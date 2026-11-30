# scripts/deploy-k8s.ps1
# Полное развёртывание highload-ai-service в Minikube с нуля.
# Использование:
#   .\scripts\deploy-k8s.ps1            # обычный запуск (сохраняет существующий кластер)
#   .\scripts\deploy-k8s.ps1 -Reset     # удалить все minikube-профили и поднять заново

param(
    [switch]$Reset
)

$ErrorActionPreference = "Stop"
$PROFILE = "highload-ai-service"
$ROOT = Split-Path -Parent $PSScriptRoot
Set-Location $ROOT

function Step($n, $msg) {
    Write-Host ""
    Write-Host "=== [$n] $msg ===" -ForegroundColor Cyan
}

# ---------------------------------------------------------------
Step "1/9" "Очистка старых профилей Minikube (если -Reset)"
if ($Reset) {
    $profiles = (minikube profile list -o json 2>$null | ConvertFrom-Json).valid
    if ($profiles) {
        foreach ($p in $profiles) {
            Write-Host "Удаляю профиль: $($p.Name)"
            minikube delete -p $p.Name
        }
    } else {
        Write-Host "Профилей нет — чисто"
    }
} else {
    Write-Host "Пропущено (запусти с -Reset, чтобы удалить всё)"
}

# ---------------------------------------------------------------
Step "2/9" "Запуск Minikube"
$nodes = kubectl get nodes --no-headers 2>$null
if (-not $nodes) {
    minikube start -p $PROFILE --driver=docker --nodes=1 --cpus=2 --memory=2800mb
} else {
    Write-Host "Кластер уже запущен"
}

# ---------------------------------------------------------------
Step "3/9" "Включение аддонов (metrics-server, ingress)"
minikube addons enable metrics-server -p $PROFILE
minikube addons enable ingress -p $PROFILE

# Ждём, пока metrics-server и ingress-controller поднимутся
Write-Host "Жду готовности metrics-server..."
kubectl wait --for=condition=available deployment/metrics-server -n kube-system --timeout=3m
Write-Host "Жду готовности ingress-controller..."
kubectl wait --for=condition=available deployment/ingress-nginx-controller -n ingress-nginx --timeout=3m

# ---------------------------------------------------------------
Step "4/9" "Сборка и загрузка образа go-service:1.0"
if (-not (docker images -q go-service:1.0)) {
    docker build -t go-service:1.0 .
} else {
    Write-Host "Образ go-service:1.0 уже собран"
}
minikube image load go-service:1.0 -p $PROFILE

# ---------------------------------------------------------------
Step "5/9" "Helm-репозитории"
helm repo add bitnami https://charts.bitnami.com/bitnami --force-update
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
# битый grafana-репо ломал repo update — удаляем, если есть
helm repo remove grafana 2>$null
helm repo update

# ---------------------------------------------------------------
Step "6/9" "Redis через Helm"
$redisStatus = (helm list --filter '^redis$' --short 2>$null)
if ($redisStatus) {
    $st = (helm status redis -o json 2>$null | ConvertFrom-Json).info.status
    Write-Host "Текущий статус redis: $st"
    if ($st -eq "failed" -or $st -eq "pending-install") {
        Write-Host "Удаляю failed-релиз redis..."
        helm uninstall redis
    }
}
helm upgrade --install redis bitnami/redis -f deploy/helm/redis-values.yaml --wait --timeout 10m

# ---------------------------------------------------------------
Step "7/9" "Применение манифестов приложения (Deployment, HPA, Ingress)"
kubectl apply -f deploy/k8s/go-service.yaml -f deploy/k8s/hpa.yaml -f deploy/k8s/ingress.yaml
kubectl rollout status deployment/go-service --timeout=5m

# ---------------------------------------------------------------
Step "8/9" "Мониторинг (kube-prometheus-stack)"
$monStatus = (helm list --filter '^monitoring$' --short 2>$null)
if ($monStatus) {
    $st = (helm status monitoring -o json 2>$null | ConvertFrom-Json).info.status
    Write-Host "Текущий статус monitoring: $st"
    if ($st -eq "failed" -or $st -eq "pending-install") {
        Write-Host "Удаляю failed-релиз monitoring..."
        helm uninstall monitoring -n monitoring
    }
}
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  -f deploy/helm/kube-prometheus-stack-values.yaml `
  --wait --timeout 15m

kubectl apply -f deploy/k8s/monitoring.yaml

# ждём Grafana по label, а не по жёсткому имени
kubectl wait --for=condition=available deployment -l app.kubernetes.io/name=grafana -n monitoring --timeout=5m

# ---------------------------------------------------------------
Step "9/9" "Финальная проверка"
Write-Host ""
Write-Host "--- Поды ---"
kubectl get pods
Write-Host ""
Write-Host "--- HPA ---"
kubectl get hpa
Write-Host ""
Write-Host "--- Ingress ---"
kubectl get ingress
Write-Host ""
Write-Host "--- Helm-релизы ---"
helm list -A

Write-Host ""
Write-Host "=== Готово ===" -ForegroundColor Green
Write-Host ""
Write-Host "Для доступа через Ingress запусти в ОТДЕЛЬНОМ окне (от админа):"
Write-Host "  minikube tunnel -p $PROFILE" -ForegroundColor Yellow
Write-Host ""
Write-Host "Затем проверь:"
Write-Host "  curl.exe -s http://<ADDRESS>/healthz"
Write-Host ""
Write-Host "Для нагрузочного теста (в ещё одном окне):"
Write-Host "  kubectl port-forward svc/go-service 18080:8080"
Write-Host "  .\.venv-loadtest\Scripts\locust.exe -f loadtest\locustfile.py --host http://127.0.0.1:18080 --users 200 --spawn-rate 40 --run-time 5m --headless"
Write-Host ""
Write-Host "Мониторинг:"
Write-Host "  kubectl port-forward -n monitoring svc/monitoring-kube-prometheus-prometheus 9090:9090"
Write-Host "  kubectl port-forward -n monitoring svc/monitoring-grafana 3000:3000"