# Isolated VPC routing: workloads reach AWS APIs through endpoints, with no NAT
# gateway or public subnet in this network.
resource "aws_vpc" "warehouse" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${local.name}-vpc"
  }
}

resource "aws_subnet" "private" {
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
