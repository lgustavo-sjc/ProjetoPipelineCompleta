terraform {
  required_version = ">= 1.6"
  required_providers {
    aws  = { source = "hashicorp/aws", version = "~> 5.0" }
    helm = { source = "hashicorp/helm", version = "~> 3.0" }
  }
}

provider "aws" {
  region = "us-east-1"
}

# Lê o cluster criado pelo terraform/infra
data "aws_eks_cluster" "this" {
  name = "lab-eks"
}

# Gera um token temporário de acesso ao cluster
data "aws_eks_cluster_auth" "this" {
  name = "lab-eks"
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.this.token
  }
}