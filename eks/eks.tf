# Configure Terraform CLI, required providers, and remote state locking.
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75.0"
    }
    tls = {
      source = "hashicorp/tls"
    }
  }
  
  /*
  backend "s3" {
    bucket       = "terraform-state-vrahul-mumbai"
    key          = "eks/dev/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
  */
}

# Set the AWS provider region for all cluster and IAM resources.
provider "aws" {
  region = local.region
}

# Define environment, region, and EKS naming constants.
locals {
  env         = "dev"
  region      = "us-east-1"
  zone1       = "us-east-1a"
  zone2       = "us-east-1b"
  eks_name    = "project"
  eks_version = "1.37"
}

# Declare input variables for API access allowlisting and pod S3 bucket scoping.
variable "my_local_ip" {
  description = "Public IP address allowed to access the EKS Kubernetes API"
  type        = string
}

variable "app_s3_bucket_name" {
  description = "S3 bucket name for blogging-app media or assets"
  type        = string
}

# Read VPC outputs (subnet IDs) from the previously applied VPC state.
data "terraform_remote_state" "vpc" {
  backend = "s3"

  config = {
    bucket       = "terraform-state-vrahul-mumbai"
    key          = "vpc/dev/terraform.tfstate"
    region       = local.region
    encrypt      = true
    use_lockfile = true
  }
}

# 1. Create the IAM role and managed policy attachment for the EKS control plane.
resource "aws_iam_role" "eks_cluster" {
  name = "${local.env}-${local.eks_name}-cluster-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Name        = "${local.env}-${local.eks_name}-cluster-role"
    Environment = local.env
  }
}

resource "aws_iam_role_policy_attachment" "eks_cluster_policy" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# 2. Create the IAM role and required node policies for managed worker nodes.
resource "aws_iam_role" "eks_node" {
  name = "${local.env}-${local.eks_name}-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = {
    Name        = "${local.env}-${local.eks_name}-node-role"
    Environment = local.env
  }
}

resource "aws_iam_role_policy_attachment" "eks_worker_node" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "eks_cni" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "eks_ecr_readonly" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# 3. Provision the EKS control plane in the VPC private subnets.
resource "aws_eks_cluster" "main" {
  name     = "${local.env}-${local.eks_name}"
  role_arn = aws_iam_role.eks_cluster.arn
  version  = local.eks_version

  vpc_config {
    subnet_ids              = data.terraform_remote_state.vpc.outputs.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = ["${var.my_local_ip}/32"]
  }

  upgrade_policy {
    support_type = "EXTENDED"
  }

  depends_on = [aws_iam_role_policy_attachment.eks_cluster_policy]

  tags = {
    Name        = "${local.env}-${local.eks_name}"
    Environment = local.env
  }
}

# 4. Provision the managed EC2 node group after the control plane and node IAM roles exist.
resource "aws_eks_node_group" "general" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.env}-${local.eks_name}-general"
  node_role_arn   = aws_iam_role.eks_node.arn
  subnet_ids      = data.terraform_remote_state.vpc.outputs.private_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = ["t3.medium"]
  disk_size       = 30
  capacity_type   = "ON_DEMAND"

  scaling_config {
    desired_size = 1
    min_size     = 1
    max_size     = 2
  }

  update_config {
    max_unavailable = 1
  }

  tags = {
    Name        = "${local.env}-${local.eks_name}-general"
    Environment = local.env
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_worker_node,
    aws_iam_role_policy_attachment.eks_cni,
    aws_iam_role_policy_attachment.eks_ecr_readonly,
  ]
}

# 5. Install core cluster add-ons (vpc-cni, coredns, kube-proxy) and Pod Identity Agent.
resource "aws_eks_addon" "vpc_cni" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "vpc-cni"
  depends_on   = [aws_eks_node_group.general]
}

resource "aws_eks_addon" "coredns" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "coredns"
  depends_on   = [aws_eks_node_group.general]
}

resource "aws_eks_addon" "kube_proxy" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "kube-proxy"
  depends_on   = [aws_eks_node_group.general]
}

resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.general]
}

# 6. Create the IAM role and Pod Identity association for the EBS CSI Driver (Postgres PVCs).
resource "aws_iam_role" "ebs_csi_driver" {
  name = "${local.env}-${local.eks_name}-ebs-csi-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = {
    Name        = "${local.env}-${local.eks_name}-ebs-csi-role"
    Environment = local.env
  }
}

resource "aws_iam_role_policy_attachment" "ebs_csi_driver" {
  role       = aws_iam_role.ebs_csi_driver.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi_driver" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "aws-ebs-csi-driver"

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi_driver.arn
    service_account = "ebs-csi-controller-sa"
  }

  depends_on = [
    aws_eks_node_group.general,
    aws_eks_addon.pod_identity_agent,
    aws_iam_role_policy_attachment.ebs_csi_driver,
  ]
}

# 7. Install community add-ons for cluster metrics (HPA / kubectl top) and TLS automation.
resource "aws_eks_addon" "metrics_server" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "metrics-server"
  depends_on   = [aws_eks_node_group.general]
}

resource "aws_eks_addon" "cert_manager" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "cert-manager"
  depends_on   = [aws_eks_node_group.general]
}

# 8. Fetch the OIDC TLS thumbprint and register the IAM OIDC provider for IRSA.
data "tls_certificate" "eks_oidc" {
  url = aws_eks_cluster.main.identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "eks" {
  url             = aws_eks_cluster.main.identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks_oidc.certificates[0].sha1_fingerprint]

  tags = {
    Name        = "${local.env}-${local.eks_name}-oidc"
    Environment = local.env
  }
}

# 9. Create the IAM policy, IRSA role, and attachment for AWS Load Balancer Controller.
resource "aws_iam_policy" "alb_controller" {
  name        = "${local.env}-${local.eks_name}-alb-controller-policy"
  description = "IAM policy for AWS Load Balancer Controller"
  policy      = file("${path.module}/alb_controller_policy.json")

  tags = {
    Name        = "${local.env}-${local.eks_name}-alb-controller-policy"
    Environment = local.env
  }
}

resource "aws_iam_role" "alb_controller" {
  name = "${local.env}-${local.eks_name}-alb-controller-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.eks.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${replace(aws_eks_cluster.main.identity[0].oidc[0].issuer, "https://", "")}:aud" = "sts.amazonaws.com"
          "${replace(aws_eks_cluster.main.identity[0].oidc[0].issuer, "https://", "")}:sub" = "system:serviceaccount:kube-system:aws-load-balancer-controller"
        }
      }
    }]
  })

  tags = {
    Name        = "${local.env}-${local.eks_name}-alb-controller-role"
    Environment = local.env
  }
}

resource "aws_iam_role_policy_attachment" "alb_controller" {
  role       = aws_iam_role.alb_controller.name
  policy_arn = aws_iam_policy.alb_controller.arn
}

# 10. Create the IAM role, scoped S3 policy, and Pod Identity association for blogging-app pods.
resource "aws_iam_role" "app_s3_pod_identity" {
  name = "${local.env}-${local.eks_name}-blog-s3-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = {
    Name        = "${local.env}-${local.eks_name}-blog-s3-role"
    Environment = local.env
  }
}

resource "aws_iam_policy" "app_s3_access" {
  name        = "${local.env}-${local.eks_name}-blog-s3-policy"
  description = "Scoped S3 access for blogging-app pods"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = "arn:aws:s3:::${var.app_s3_bucket_name}"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::${var.app_s3_bucket_name}/*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "app_s3_access" {
  role       = aws_iam_role.app_s3_pod_identity.name
  policy_arn = aws_iam_policy.app_s3_access.arn
}

resource "aws_eks_pod_identity_association" "app_s3" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "blog"
  service_account = "blogging-app"
  role_arn        = aws_iam_role.app_s3_pod_identity.arn

  depends_on = [aws_eks_addon.pod_identity_agent]
}

# 11. Expose cluster, IRSA, and Pod Identity outputs for kubeconfig, Helm, and GitOps wiring.
output "cluster_name" {
  description = "EKS cluster name"
  value       = aws_eks_cluster.main.name
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint"
  value       = aws_eks_cluster.main.endpoint
}

output "cluster_arn" {
  description = "EKS cluster ARN"
  value       = aws_eks_cluster.main.arn
}

output "cluster_version" {
  description = "EKS Kubernetes version"
  value       = aws_eks_cluster.main.version
}

output "alb_controller_role_arn" {
  description = "IAM role ARN for AWS Load Balancer Controller"
  value       = aws_iam_role.alb_controller.arn
}

output "app_s3_pod_identity_role_arn" {
  description = "IAM role ARN associated with the blog ServiceAccount via Pod Identity"
  value       = aws_iam_role.app_s3_pod_identity.arn
}

output "ebs_csi_driver_role_arn" {
  description = "IAM role ARN for the EBS CSI Driver Pod Identity association"
  value       = aws_iam_role.ebs_csi_driver.arn
}
