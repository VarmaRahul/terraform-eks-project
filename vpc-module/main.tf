module "vpc" {
  source = "./modules/vpc"

  env      = local.env
  zone1    = local.zone1
  zone2    = local.zone2
  eks_name = local.eks_name
  vpc_cidr = "10.0.0.0/16"
}