#!/usr/bin/env bash
# start.sh — sobe todo o ambiente do lab na AWS, na ordem certa:
#   1. infra (Terraform: VPC, EKS, ECR, role do GitHub)
#   2. imagens no ECR (dispara o workflow do GitHub Actions se faltarem)
#   3. namespace + Secrets (só cria os que não existem)
#   4. Argo CD (Terraform bootstrap) + Application
#   5. espera tudo ficar Synced/Healthy e mostra os acessos
#
# O repositório e o workflow do GitHub já existem: o script só os usa.
# Uso: ./start.sh        (pede confirmação)
#      ./start.sh -y     (sem confirmação)
set -euo pipefail

# ---------- configuração ----------
REGION="us-east-1"
CLUSTER="lab-eks"
NS="monitoring"
IMAGES=(zabbix-server zabbix-web grafana)
ROOT="$(cd "$(dirname "$0")" && pwd)"
INFRA="$ROOT/terraform/infra"
BOOTSTRAP="$ROOT/terraform/bootstrap"
KUSTOMIZATION="$ROOT/k8s/monitoring/kustomization.yaml"
GRAFANA_SVC="$ROOT/k8s/monitoring/grafana-service.yaml"
APP="$ROOT/k8s/argocd/monitoring-app.yaml"

# ---------- funções de saída ----------
step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m  ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ---------- 0. pré-requisitos ----------
step "Conferindo pré-requisitos"
for cmd in aws terraform kubectl gh git curl openssl; do
  command -v "$cmd" >/dev/null || die "comando '$cmd' não encontrado"
done
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS CLI sem credenciais válidas"
gh auth status >/dev/null 2>&1 || die "gh não está autenticado (rode: gh auth login)"
[[ -f "$INFRA/terraform.tfvars" ]] || die "falta $INFRA/terraform.tfvars"
ok "ferramentas e credenciais ok"

# Seu IP mudou? O endpoint do EKS e o CLB do Grafana só aceitam o IP cadastrado.
MY_IP="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')"
TFVARS_IP="$(grep -E '^\s*my_ip_cidr' "$INFRA/terraform.tfvars" | cut -d'"' -f2)"
if [[ "$MY_IP/32" != "$TFVARS_IP" ]]; then
  warn "seu IP mudou: $TFVARS_IP -> $MY_IP/32 (atualizando terraform.tfvars, que não vai para o Git)"
  sed -i -E "s|^(\s*my_ip_cidr\s*=\s*).*|\1\"$MY_IP/32\"|" "$INFRA/terraform.tfvars"
fi
if ! grep -q "$MY_IP/32" "$GRAFANA_SVC"; then
  warn "o grafana-service.yaml não tem o seu IP atual ($MY_IP/32): o Grafana pelo CLB ficará bloqueado"
  warn "corrija loadBalancerSourceRanges, faça commit e push (o Argo CD aplica sozinho)"
fi

if [[ "${1:-}" != "-y" ]]; then
  echo
  echo "Isto vai criar o ambiente na AWS (~US\$ 0,26/hora enquanto estiver ligado)."
  read -r -p "Continuar? [s/N] " ans
  [[ "$ans" =~ ^[sS]$ ]] || { echo "Cancelado."; exit 0; }
fi

# ---------- 1. infraestrutura ----------
step "1/5 Infraestrutura (terraform/infra) — leva ~15-20 min na primeira vez"
terraform -chdir="$INFRA" init -input=false >/dev/null
terraform -chdir="$INFRA" apply -input=false -auto-approve
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=10m >/dev/null
ok "cluster $CLUSTER pronto ($(kubectl get nodes --no-headers | wc -l) nós Ready)"

# A role é recriada com o mesmo nome; garante que a variável do GitHub aponta para ela.
ROLE_ARN="$(terraform -chdir="$INFRA" output -raw gha_role_arn)"
if [[ "$(gh variable get AWS_ROLE_ARN 2>/dev/null || true)" != "$ROLE_ARN" ]]; then
  gh variable set AWS_ROLE_ARN --body "$ROLE_ARN"
  ok "variável AWS_ROLE_ARN atualizada no GitHub"
fi

# ---------- 2. imagens no ECR ----------
step "2/5 Imagens no ECR"
cd "$ROOT"
git pull --ff-only --quiet || warn "git pull falhou (alterações locais?); seguindo com o que está no GitHub"
TAG="$(grep -m1 'newTag:' "$KUSTOMIZATION" | awk '{print $2}')"
missing=0
for img in "${IMAGES[@]}"; do
  aws ecr describe-images --repository-name "lab-$img" --image-ids imageTag="$TAG" \
    --region "$REGION" >/dev/null 2>&1 || missing=1
done

if [[ $missing -eq 0 ]]; then
  ok "as 3 imagens com a tag ${TAG:0:7} já estão no ECR"
else
  warn "imagens com a tag ${TAG:0:7} não estão no ECR (repositórios recriados vazios)"
  echo "  disparando o workflow build-images..."
  prev_id="$(gh run list --workflow build-images --limit 1 --json databaseId -q '.[0].databaseId' 2>/dev/null || true)"
  gh workflow run build-images --ref main
  run_id=""
  for _ in $(seq 1 30); do
    sleep 3
    run_id="$(gh run list --workflow build-images --limit 1 --json databaseId -q '.[0].databaseId')"
    [[ -n "$run_id" && "$run_id" != "$prev_id" ]] && break
  done
  [[ -n "$run_id" && "$run_id" != "$prev_id" ]] || die "o run do workflow não apareceu"
  gh run watch "$run_id" --exit-status || die "o workflow falhou: gh run view $run_id --log-failed"
  git pull --ff-only --quiet || warn "git pull falhou; o commit do bot está no GitHub mesmo assim"
  ok "imagens construídas e kustomization.yaml atualizado pelo CI"
fi

# ---------- 3. namespace e Secrets ----------
step "3/5 Namespace e Secrets (fora do Git)"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if kubectl get secret postgres-cred -n "$NS" >/dev/null 2>&1; then
  ok "postgres-cred já existe (mantido)"
else
  kubectl create secret generic postgres-cred -n "$NS" \
    --from-literal=POSTGRES_USER=zabbix \
    --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 18)" >/dev/null
  ok "postgres-cred criado"
fi

if kubectl get secret grafana-cred -n "$NS" >/dev/null 2>&1; then
  ok "grafana-cred já existe (mantido)"
else
  # Banco novo => o Admin do Zabbix volta à senha padrão "zabbix"
  kubectl create secret generic grafana-cred -n "$NS" \
    --from-literal=GF_SECURITY_ADMIN_PASSWORD="$(openssl rand -base64 18)" \
    --from-literal=ZBX_PASSWORD=zabbix >/dev/null
  ok "grafana-cred criado"
fi

# ---------- 4. Argo CD e Application ----------
step "4/5 Argo CD (terraform/bootstrap) e Application"
terraform -chdir="$BOOTSTRAP" init -input=false >/dev/null
terraform -chdir="$BOOTSTRAP" apply -input=false -auto-approve
kubectl apply -f "$APP" >/dev/null
kubectl annotate application monitoring -n argocd argocd.argoproj.io/refresh=normal --overwrite >/dev/null
ok "Application monitoring criada"

# ---------- 5. esperar e mostrar acessos ----------
step "5/5 Esperando o Argo CD sincronizar (até 10 min)"
kubectl wait application/monitoring -n argocd \
  --for=jsonpath='{.status.sync.status}'=Synced --timeout=10m >/dev/null
kubectl wait application/monitoring -n argocd \
  --for=jsonpath='{.status.health.status}'=Healthy --timeout=10m >/dev/null
ok "monitoring: Synced e Healthy"

GRAFANA_HOST=""
for _ in $(seq 1 30); do
  GRAFANA_HOST="$(kubectl get svc grafana -n "$NS" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  [[ -n "$GRAFANA_HOST" ]] && break
  sleep 5
done

cat <<EOF

==================== Ambiente no ar ====================
Grafana  : http://${GRAFANA_HOST:-<pendente: kubectl get svc grafana -n $NS>}
           usuário admin, senha:
           kubectl get secret grafana-cred -n $NS -o jsonpath='{.data.GF_SECURITY_ADMIN_PASSWORD}' | base64 -d; echo
           (o DNS do CLB pode levar 2-5 min para responder)

Zabbix   : kubectl port-forward svc/zabbix-web -n $NS 8080:80   -> http://localhost:8080
           usuário Admin, senha zabbix (troque e atualize o Secret grafana-cred)

Argo CD  : kubectl port-forward svc/argocd-server -n argocd 8090:80   -> http://localhost:8090
           usuário admin, senha inicial:
           kubectl get secret argocd-initial-admin-secret -n argocd -o jsonpath='{.data.password}' | base64 -d; echo

Para desligar tudo: ./stop.sh
========================================================
EOF
