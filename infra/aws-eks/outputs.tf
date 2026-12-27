output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "region" {
  value = var.region
}

output "kubernetes_version" {
  value = aws_eks_cluster.this.version
}

output "kubeconfig_command" {
  description = "Adds the cluster to ~/.kube/config as context `platform-eks`."
  value       = "aws eks update-kubeconfig --profile ${var.aws_profile} --region ${var.region} --name ${aws_eks_cluster.this.name} --alias ${aws_eks_cluster.this.name}"
}
