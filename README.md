# ProjetoPipelineCompleta

Pipeline completa de **CI/CD com GitOps na AWS**: infraestrutura como código, build de imagens, registro privado e deploy automático no Kubernetes — de um `git push` até o pod novo rodando, sem nenhum comando manual.

A aplicação implantada é uma stack de **monitoramento**: Zabbix (server + web + PostgreSQL) com dashboards no Grafana.

## Arquitetura

```mermaid
flowchart LR
    dev[git push] --> gh[GitHub<br/>branch main]
    gh --> ci[GitHub Actions<br/>build-images]
    ci -- OIDC<br/>sem chaves --> iam[IAM role<br/>gha-ecr-push]
    ci -- push :SHA --> ecr[(Amazon ECR)]
    ci -- commit da nova tag<br/>kustomization.yaml --> gh

    subgraph eks[Amazon EKS]
        argo[Argo CD] -- sync --> mon
        subgraph mon[namespace monitoring]
            graf[Grafana] --> zweb[zabbix-web]
            zweb --> pg[(PostgreSQL)]
            zsrv[zabbix-server] --> pg
            zweb --> zsrv
        end
    end

    gh -- polling --> argo
    ecr -- pull --> mon
    user[navegador] -- CLB<br/>restrito por IP --> graf
```

### Fluxo de um deploy

1. Um commit altera algo em `images/` e é enviado para a `main`.
2. O **GitHub Actions** assume uma role IAM via **OIDC** (credenciais temporárias, nenhuma chave guardada no GitHub), constrói as 3 imagens e envia ao **ECR** com a tag = SHA do commit.
3. Um segundo job atualiza a tag no `k8s/monitoring/kustomization.yaml` e faz commit.
4. O **Argo CD** detecta o commit e sincroniza o cluster com o Git.
5. O Kubernetes substitui os pods pela nova versão.

Rollback = `git revert` do commit de deploy.

## Stack

| Camada | Tecnologia |
|---|---|
| Infraestrutura | Terraform, AWS (VPC, EKS 1.37, ECR, IAM, KMS) |
| CI | GitHub Actions + OIDC, Docker Buildx |
| CD | Argo CD (GitOps), Kustomize |
| Aplicação | Zabbix 7.0 LTS, PostgreSQL 16, Grafana 13 + plugin Zabbix |
| Armazenamento | EBS gp3 via EBS CSI driver |

## Estrutura do repositório

```
.
├── .github/workflows/
│   └── build-images.yml      # CI: build → ECR → commit da tag
├── images/                   # Dockerfiles customizados
│   ├── zabbix-server/        #   + script de alerta
│   ├── zabbix-web/
│   └── grafana/              #   + plugin Zabbix e datasource provisionado
├── k8s/
│   ├── argocd/
│   │   └── monitoring-app.yaml   # Application do Argo CD (aplicada uma vez)
│   └── monitoring/               # o que o Argo CD sincroniza
│       ├── kustomization.yaml    #   lista de recursos + tags das imagens
│       ├── postgres.yaml         #   StatefulSet + Service headless
│       ├── zabbix-server.yaml
│       ├── zabbix-web.yaml
│       ├── grafana.yaml          #   Deployment + PVC
│       └── grafana-service.yaml  #   LoadBalancer (CLB) restrito por IP
└── terraform/
    ├── infra/                # 1ª camada: VPC, EKS, ECR, role do GitHub
    └── bootstrap/            # 2ª camada: Argo CD via Helm
```

## Como reproduzir

### Pré-requisitos
- Conta AWS e AWS CLI autenticado
- Terraform ≥ 1.6, kubectl, Helm, GitHub CLI (`gh`)
- Um fork deste repositório

### 1. Infraestrutura
```bash
cd terraform/infra
cat > terraform.tfvars <<EOF
my_ip_cidr             = "<SEU_IP>/32"
github_oidc_sub_prefix = "repo:<dono>/<repositorio>"
EOF
terraform init && terraform apply
aws eks update-kubeconfig --name lab-eks --region us-east-1
```
> Se o repositório usa o *immutable subject* do GitHub, o prefixo inclui os IDs:
> `gh api repos/<dono>/<repo>/actions/oidc/customization/sub` mostra o valor exato.

### 2. Variável do GitHub Actions
```bash
gh variable set AWS_ROLE_ARN --body "$(terraform -chdir=terraform/infra output -raw gha_role_arn)"
```

### 3. Secrets (criados no cluster, nunca no Git)
```bash
kubectl create namespace monitoring
kubectl create secret generic postgres-cred -n monitoring \
  --from-literal=POSTGRES_USER=zabbix \
  --from-literal=POSTGRES_PASSWORD="$(openssl rand -base64 18)"
kubectl create secret generic grafana-cred -n monitoring \
  --from-literal=GF_SECURITY_ADMIN_PASSWORD="$(openssl rand -base64 18)" \
  --from-literal=ZBX_PASSWORD=zabbix
```

### 4. Argo CD e a aplicação
```bash
cd terraform/bootstrap && terraform init && terraform apply && cd ../..
kubectl apply -f k8s/argocd/monitoring-app.yaml
```

### 5. Acessos
| Serviço | Como acessar |
|---|---|
| Grafana | `kubectl get svc grafana -n monitoring` → `http://<EXTERNAL-IP>` |
| Zabbix | `kubectl port-forward svc/zabbix-web -n monitoring 8080:80` → http://localhost:8080 |
| Argo CD | `kubectl port-forward svc/argocd-server -n argocd 8090:80` → http://localhost:8090 |

## Destruir o ambiente

A ordem importa — o Load Balancer é criado pelo Kubernetes, não pelo Terraform, e travaria a exclusão da VPC:

```bash
kubectl delete application monitoring -n argocd   # Argo CD para de recriar recursos
kubectl delete namespace monitoring               # remove CLB e discos EBS
terraform -chdir=terraform/bootstrap destroy      # remove o Argo CD
terraform -chdir=terraform/infra destroy          # remove a AWS
```

## Custos (us-east-1, aproximado)

~**US$ 0,26/hora** ligado (EKS, 2 nós spot t3.large, NAT Gateway, CLB). Pensado para ser criado, estudado e destruído.

## Decisões e aprendizados

- **OIDC em vez de chaves de acesso**: o GitHub nunca guarda credenciais AWS; a role só aceita esta branch deste repositório.
- **Immutable subject**: o `sub` do token OIDC inclui os IDs do dono e do repositório — um repositório recriado com o mesmo nome não herda o acesso.
- **Tags imutáveis no ECR (tag = SHA)**: cada imagem aponta para um commit exato; `latest` não existe.
- **Duas camadas de Terraform**: o provider Helm precisa do cluster pronto, por isso o Argo CD fica numa camada separada.
- **Secrets fora do Git**: o repositório é público; Secrets são criados no cluster e criptografados com KMS.
- **PostgreSQL com `PGDATA` em subpasta**: volumes EBS novos trazem `lost+found`, que impede o `initdb`.
- **Grafana com `fsGroup: 472`**: o processo não roda como root e precisa escrever no volume.
- **`strategy: Recreate`** no zabbix-server (evita dois servidores no mesmo banco) e no Grafana (volume `ReadWriteOnce`).
- **Plugins do Grafana fora de `/var/lib/grafana`**: o volume montado esconderia o que a imagem trouxe.