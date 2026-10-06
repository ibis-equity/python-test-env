# Isolated VPC routing: workloads reach AWS APIs through endpoints, with no NAT
# gateway or public subnet in this network.
# These files form one Terraform root module, not independently deployable modules.
# Subnets span AZs for placement; this alone does not enable Redshift Multi-AZ.
resource "aws_vpc" "warehouse" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${local.name}-vpc"
  }
}

resource "aws_subnet" "private" {
  # Add eight prefix bits: /16 -> /24, /17 -> /25, /18 -> /26.
  # Region selection must expose at least two available AZs; CIDRs must not
  # overlap connected corporate/EKS networks if private connectivity is added.
  count = 2

  vpc_id                  = aws_vpc.warehouse.id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, count.index)
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name = "${local.name}-private-${count.index + 1}"
    Tier = "private"
  }
}

resource "aws_route_table" "private" {
  # Only local VPC routing and the S3 gateway route are installed; no default
  # internet route exists. New API dependencies need endpoints or reviewed egress.
  vpc_id = aws_vpc.warehouse.id

  tags = {
    Name = "${local.name}-private"
  }
}

resource "aws_route_table_association" "private" {
  count = 2

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "lambda" {
  # Explicit empty egress removes the default outbound allow-all rule.
  # Standalone rule resources below grant only endpoint and regional S3 HTTPS.
  name        = "${local.name}-lambda"
  description = "Private Lambda egress to AWS service endpoints and S3."
  vpc_id      = aws_vpc.warehouse.id
  egress      = []

  tags = {
    Name = "${local.name}-lambda"
  }
}

resource "aws_security_group" "endpoints" {
  name        = "${local.name}-endpoints"
  description = "HTTPS from the private Lambda security group to interface endpoints."
  vpc_id      = aws_vpc.warehouse.id
  egress      = []

  tags = {
    Name = "${local.name}-endpoints"
  }
}

resource "aws_vpc_security_group_ingress_rule" "endpoint_from_lambda" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.lambda.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS from private Lambda functions."
}

resource "aws_vpc_security_group_egress_rule" "lambda_to_endpoints" {
  security_group_id            = aws_security_group.lambda.id
  referenced_security_group_id = aws_security_group.endpoints.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS to private AWS interface endpoints."
}

resource "aws_vpc_security_group_egress_rule" "lambda_to_s3" {
  security_group_id = aws_security_group.lambda.id
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to S3 through the gateway endpoint."
}

resource "aws_security_group" "redshift" {
  # No BI/client SQL ingress is shipped. Data API does not need a client TCP
  # connection into this security group; direct BI access needs separate approval.
  name        = "${local.name}-redshift"
  description = "No client ingress; Redshift internal traffic and S3 gateway egress only."
  vpc_id      = aws_vpc.warehouse.id
  egress      = []

  tags = {
    Name = "${local.name}-redshift"
  }
}

resource "aws_vpc_security_group_ingress_rule" "redshift_self" {
  security_group_id            = aws_security_group.redshift.id
  referenced_security_group_id = aws_security_group.redshift.id
  ip_protocol                  = "-1"
  description                  = "Redshift intra-cluster traffic only."
}

resource "aws_vpc_security_group_egress_rule" "redshift_self" {
  security_group_id            = aws_security_group.redshift.id
  referenced_security_group_id = aws_security_group.redshift.id
  ip_protocol                  = "-1"
  description                  = "Redshift intra-cluster traffic only."
}

resource "aws_vpc_security_group_egress_rule" "redshift_to_s3" {
  security_group_id = aws_security_group.redshift.id
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "Enhanced VPC routing to S3 through the gateway endpoint."
}

resource "aws_vpc_endpoint" "s3" {
  # The route-table association handles routing; IAM/bucket policies still
  # authorize individual operations. The default endpoint policy is not prefix-scoped.
  # Gateway endpoint routes S3 traffic privately without an interface-endpoint charge.
  vpc_id            = aws_vpc.warehouse.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]

  tags = {
    Name = "${local.name}-s3"
  }
}

resource "aws_vpc_endpoint" "states" {
  # Private DNS resolves ordinary SDK hostnames to endpoint ENIs. The VPC's DNS
  # flags and the endpoint security group's inbound 443 rule must remain enabled.
  # Interface endpoints incur hourly/per-data charges in the selected subnets.
  # Interface endpoints keep Lambda API calls on AWS private networking.
  vpc_id              = aws_vpc.warehouse.id
  service_name        = "com.amazonaws.${var.aws_region}.states"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]

  tags = {
    Name = "${local.name}-states"
  }
}

resource "aws_vpc_endpoint" "redshift_data" {
  # This reaches the SQL control API, not the cluster's direct SQL socket.
  vpc_id              = aws_vpc.warehouse.id
  service_name        = "com.amazonaws.${var.aws_region}.redshift-data"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]

  tags = {
    Name = "${local.name}-redshift-data"
  }
}

resource "aws_vpc_endpoint" "secrets_manager" {
  # Private secret-service access is distinct from IAM permission to read a secret.
  vpc_id              = aws_vpc.warehouse.id
  service_name        = "com.amazonaws.${var.aws_region}.secretsmanager"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]

  tags = {
    Name = "${local.name}-secretsmanager"
  }
}

resource "aws_vpc_endpoint" "logs" {
  # Keep logging-service access available without creating a NAT gateway.
  vpc_id              = aws_vpc.warehouse.id
  service_name        = "com.amazonaws.${var.aws_region}.logs"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]

  tags = {
    Name = "${local.name}-logs"
  }
}
