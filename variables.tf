variable "aws_region" {
  type        = string
  description = "AWS Region"
  default     = "us-east-1"
}

variable "vpc_name" {
  type        = string
  description = "Name of the VPC"
}

variable "app_name" {
  type        = string
  description = "Application name, used as prefix for resource naming"
  default     = "pesto-resto"
}
