#!/usr/bin/env bash
# stop.sh — destrói todo o ambiente do lab na AWS, na ordem inversa da criação:
#   1. Application do Argo CD (para ele não recriar o que vamos apagar)
#   2. namespace monitoring (apaga o CLB e os discos EBS criados pelo Kubernetes)
#   3. Argo CD (terraform/bootstrap)
#   4. infra (terraform/infra)
#   5. confere que nada ficou cobrando
#
# Não mexe no repositório nem nas configurações do GitHub.
# Uso: ./stop.sh        (pede confirmação)
#      ./stop.sh -y     (sem confirmação)
set -euo pipefail

# ---------- configuração ----------
REGION="us-east-1"
CLUSTER="lab-eks"
NS="monitoring"
ROOT="$(cd "$(dirname "$0")" && pwd)"
INFRA="$ROOT/terraform/infra"
BOOTSTRAP="$ROOT/terraform/bootstrap"

# ---------- funções de saída ----------
step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m  ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ---------- 0. pré-requisitos e confirmação ----------
step "Conferindo pré-requisitos"
for cmd in aws terraform kubectl; do
  command -v "$cmd" >/dev/null || die "comando '$cmd' não encontrado"
done
aws sts get-caller-identity >/dev/null 2>&1 || die "AWS CLI sem credenciais válidas"
ok "ferramentas e credenciais ok"

if [[ "${1:-}" != "-y" ]]; then
  echo
  echo "Isto vai DESTRUIR o ambiente: cluster, dados do Zabbix/Grafana e imagens do ECR."
  echo "O código no GitHub não é afetado."
  read -r -p "Digite 'destruir' para confirmar: " ans
  [[ "$ans" == "destruir" ]] || { echo "Cancelado."; exit 0; }
fi

CLUSTER_EXISTS=0
if aws eks describe-cluster --name "$CLUSTER" --region "$REGION" >/dev/null 2>&1; then
  CLUSTER_EXISTS=1
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
fi

# ---------- 1 e 2. esvaziar o cluster ----------
if [[ $CLUSTER_EXISTS -eq 1 ]]; then
  step "1/4 Removendo a Application do Argo CD"
  # Sem finalizer de cascata: os recursos continuam, o Argo CD só para de gerenciá-los
  kubectl delete application monitoring -n argocd --ignore-not-found --timeout=2m >/dev/null 2>&1 || true
  ok "Argo CD não gerencia mais o namespace $NS"

  step "2/4 Apagando o namespace $NS (CLB + discos EBS) — pode levar alguns minutos"
  kubectl delete namespace "$NS" --ignore-not-found --timeout=10m
  ok "namespace $NS removido"

  echo "  conferindo discos EBS dos PVCs..."
  for _ in $(seq 1 30); do
    vols="$(aws ec2 describe-volumes --region "$REGION" \
      --filters "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=$NS" \
      --query 'Volumes[].VolumeId' --output text)"
    [[ -z "$vols" ]] && break
    sleep 10
  done
  [[ -z "$vols" ]] || die "discos EBS ainda existem: $vols (confira antes de seguir)"
  ok "nenhum disco EBS do $NS restante"
else
  warn "cluster $CLUSTER não existe: pulando as etapas 1 e 2"
fi

# ---------- 3. Argo CD ----------
step "3/4 Destruindo o Argo CD (terraform/bootstrap)"
terraform -chdir="$BOOTSTRAP" init -input=false >/dev/null
if [[ -z "$(terraform -chdir="$BOOTSTRAP" state list 2>/dev/null)" ]]; then
  ok "nada no state do bootstrap"
elif [[ $CLUSTER_EXISTS -eq 1 ]]; then
  terraform -chdir="$BOOTSTRAP" destroy -input=false -auto-approve
  ok "Argo CD removido"
else
  # Sem cluster não há o que desinstalar; só limpa o state
  warn "cluster já não existe: removendo o Argo CD apenas do state"
  terraform -chdir="$BOOTSTRAP" state rm helm_release.argocd >/dev/null
fi

# ---------- 4. infraestrutura ----------
step "4/4 Destruindo a infraestrutura (terraform/infra) — leva ~10-20 min"
terraform -chdir="$INFRA" init -input=false >/dev/null
terraform -chdir="$INFRA" destroy -input=false -auto-approve
ok "infraestrutura destruída"

# ---------- 5. conferência final ----------
step "Conferência final: nada pode ter ficado cobrando"
check() {  # check <descrição> <comando...>
  local desc="$1"; shift
  local out
  out="$("$@" 2>/dev/null || true)"
  if [[ -z "${out//[[:space:]]/}" ]]; then ok "$desc: nenhum"; else warn "$desc: $out"; LEFT=1; fi
}
LEFT=0
check "clusters EKS"       aws eks list-clusters --region "$REGION" --query 'clusters[?@==`'"$CLUSTER"'`]' --output text
check "NAT Gateways"       aws ec2 describe-nat-gateways --region "$REGION" --filter Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text
check "IPs elásticos"      aws ec2 describe-addresses --region "$REGION" --query 'Addresses[].PublicIp' --output text
check "Load Balancers CLB" aws elb describe-load-balancers --region "$REGION" --query 'LoadBalancerDescriptions[].LoadBalancerName' --output text
check "discos EBS soltos"  aws ec2 describe-volumes --region "$REGION" --filters Name=status,Values=available --query 'Volumes[].VolumeId' --output text
check "VPC do projeto"     aws ec2 describe-vpcs --region "$REGION" --filters Name=tag:Project,Values=lab-monitoring --query 'Vpcs[].VpcId' --output text
check "repositórios ECR"   aws ecr describe-repositories --region "$REGION" --query 'repositories[?starts_with(repositoryName,`lab-`)].repositoryName' --output text

echo
if [[ $LEFT -eq 0 ]]; then
  echo "Ambiente desligado. Nada do projeto está cobrando. Para subir de novo: ./start.sh"
else
  echo "ATENÇÃO: há recursos listados acima. Confira no console da AWS antes de encerrar."
  exit 1
fi
