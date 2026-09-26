output "vpc_id" {
  description = "VPC ID"
  value       = aws_vpc.main.id
}

output "nat_gateway_public_ip" {
  description = "NAT Gateway IP"
  value       = aws_eip.nat.public_ip
}

output "private_subnet_ids" {
  description = "Private subnet IDs"

  value = [
    aws_subnet.private_zone1.id,
    aws_subnet.private_zone2.id
  ]
}

output "public_subnet_ids" {
  description = "Public subnet IDs"

  value = [
    aws_subnet.public_zone1.id,
    aws_subnet.public_zone2.id
  ]
}