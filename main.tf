terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
  }
}
### Provider definition

provider "aws" {
  region = var.aws_region
}

module "discovery" {
  source     = "github.com/Lowess/terraform-aws-discovery"
  aws_region = var.aws_region
  vpc_name   = var.vpc_name

}

output "disco" {
  value = module.discovery
}
# --- Security Group LB
resource "aws_security_group" "alb" {
  name        = "${var.app_name}-alb"
  description = "Allow HTTP inbound traffic and all outbound traffic"
  vpc_id      = module.discovery.vpc_id


}

resource "aws_vpc_security_group_ingress_rule" "alb_allow_ingress_http" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 80
  ip_protocol       = "tcp"
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "alb_allow_ingress_netdata" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 8080
  ip_protocol       = "tcp"
  to_port           = 8080
}

resource "aws_vpc_security_group_egress_rule" "allow_all_traffic_ipv4" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1" # semantically equivalent to all ports
}


# --- LB
resource "aws_lb" "public" {
  name            = "${var.app_name}-alb-public"
  security_groups = [aws_security_group.alb.id]
  subnets         = [for subnet in module.discovery.public_subnets : subnet]

  enable_deletion_protection = false

  tags = {
    Environment = "dev"
    Tier        = "public"
  }

}

resource "aws_lb_target_group" "public" {
  name     = "${var.app_name}-alb-http"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = module.discovery.vpc_id
}

resource "aws_lb_listener" "front_end" {
  load_balancer_arn = aws_lb.public.arn
  port              = "80"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.public.arn
  }
}

# --- Netdata : ALB:8080 -> instances:19999
resource "aws_lb_target_group" "netdata" {
  name     = "${var.app_name}-netdata"
  port     = 19999
  protocol = "HTTP"
  vpc_id   = module.discovery.vpc_id
}

resource "aws_lb_listener" "netdata" {
  load_balancer_arn = aws_lb.public.arn
  port              = "8080"
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.netdata.arn
  }
}

# --- Security Group Autoscalling
resource "aws_security_group" "asg" {
  name        = var.app_name
  description = "Allow HTTP inbound traffic and all outbound traffic"
  vpc_id      = module.discovery.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "asg_allow_all_traffic_ipv4" {
  security_group_id = aws_security_group.asg.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "asg_allow_ingress_from_alb" {
  security_group_id            = aws_security_group.asg.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = 8080
  ip_protocol                  = "tcp"
  to_port                      = 8080
}

resource "aws_vpc_security_group_ingress_rule" "asg_allow_netdata_from_alb" {
  security_group_id            = aws_security_group.asg.id
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = 19999
  ip_protocol                  = "tcp"
  to_port                      = 19999
}

# --- Launch Template
resource "aws_launch_template" "web-template" {
  name                   = "webapp"
  image_id               = "ami-0dd4a366555b49b92"
  instance_type          = "t3.micro"
  region                 = var.aws_region
  vpc_security_group_ids = [aws_security_group.asg.id]

  tag_specifications {
    resource_type = "instance"

    tags = {
      Name = "webapp-instance"
    }
  }
}

resource "aws_autoscaling_group" "asg" {
  name                = "web-api-asg"
  vpc_zone_identifier = module.discovery.private_subnets
  target_group_arns   = [aws_lb_target_group.public.arn, aws_lb_target_group.netdata.arn]
  health_check_type   = "EC2"
  desired_capacity    = 1
  max_size            = 2
  min_size            = 1

  launch_template {
    id      = aws_launch_template.web-template.id
    version = "$Latest"
  }

  # remplace les instances automatiquement quand le launch template change
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0
    }
  }
}




# --- Autoscaling policies (CPU moyen de l'ASG)
resource "aws_autoscaling_policy" "scale_out" {
  name                   = "${var.app_name}-scale-out"
  autoscaling_group_name = aws_autoscaling_group.asg.name
  adjustment_type        = "ChangeInCapacity"
  scaling_adjustment     = 1
  cooldown               = 60
}

resource "aws_autoscaling_policy" "scale_in" {
  name                   = "${var.app_name}-scale-in"
  autoscaling_group_name = aws_autoscaling_group.asg.name
  adjustment_type        = "ChangeInCapacity"
  scaling_adjustment     = -1
  cooldown               = 60
}

resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "${var.app_name}-cpu-high"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 30
  dimensions = {
    AutoScalingGroupName = aws_autoscaling_group.asg.name
  }
  alarm_actions = [aws_autoscaling_policy.scale_out.arn]
}

resource "aws_cloudwatch_metric_alarm" "cpu_low" {
  alarm_name          = "${var.app_name}-cpu-low"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "LessThanThreshold"
  threshold           = 10
  dimensions = {
    AutoScalingGroupName = aws_autoscaling_group.asg.name
  }
  alarm_actions = [aws_autoscaling_policy.scale_in.arn]
}
