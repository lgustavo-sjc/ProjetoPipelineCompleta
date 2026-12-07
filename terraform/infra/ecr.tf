resource "aws_ecr_repository" "img" {
  for_each             = toset(["lab-grafana", "lab-zabbix-server", "lab-zabbix-web"])
  name                 = each.key
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}