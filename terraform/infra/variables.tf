variable "region" { default = "us-east-1" }
variable "cluster_name" { default = "lab-eks" }
variable "cluster_version" { default = "1.37" }
variable "my_ip_cidr" { type = string }
variable "github_oidc_sub_prefix" { type = string } # ex: "repo:dono@ID/repositorio@ID"