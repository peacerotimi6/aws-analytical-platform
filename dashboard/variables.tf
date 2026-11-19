variable "name" {
  type    = string
  default = "ap"
}

variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "state_bucket" {
  type = string
}

variable "image_tag" {
  description = "Tag of the dashboard image in ECR (CI tags images with the git commit SHA)."
  type        = string
}

variable "domain_name" {
  description = "Full hostname for the dashboard, for example dashboard.example.com. ALB sign-in with Cognito needs HTTPS, and HTTPS needs a certificate for a name you own."
  type        = string
}

variable "route53_zone_name" {
  description = "Public Route 53 hosted zone that domain_name lives in, for example example.com."
  type        = string
}

variable "dashboard_users" {
  description = "Email addresses to create Cognito users for. Each gets an emailed temporary password. Self sign-up is off."
  type        = list(string)
  default     = []
}

variable "desired_count" {
  type    = number
  default = 1
}
