output "cluster_name" { value = module.eks.cluster_name }

data "aws_caller_identity" "me" {}

output "gha_role_arn" { value = aws_iam_role.gha.arn }

output "ecr_registry" { value = "${data.aws_caller_identity.me.account_id}.dkr.ecr.${var.region}.amazonaws.com" }