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

variable "instance_class" {
  description = "Smallest Graviton class. Fine for a demo; size up for real load."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage_gb" {
  type    = number
  default = 20
}

variable "max_allocated_storage_gb" {
  description = "Storage autoscaling ceiling, so a full disk grows instead of taking the database down."
  type        = number
  default     = 50
}

variable "backup_retention_days" {
  description = "Automated backups and point-in-time recovery window. 7 days is free up to the size of the database."
  type        = number
  default     = 7

  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 35
    error_message = "Backups must be on (1-35 days)."
  }
}

variable "multi_az" {
  description = "A standby in a second AZ with automatic failover. Doubles the cost; on in production."
  type        = bool
  default     = false
}

variable "deletion_protection" {
  description = "Off so the demo destroys cleanly. On in production."
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "true = no snapshot on destroy (demo). false = keep a final snapshot (production)."
  type        = bool
  default     = true
}

variable "alert_email" {
  description = "Email for backup and database alarms. Empty = topic only, no subscription. AWS emails a confirmation link first."
  type        = string
  default     = ""
}

variable "max_backup_age_hours" {
  description = "Alarm when the newest automated snapshot is older than this. Daily backups + slack."
  type        = number
  default     = 26
}

variable "max_restore_lag_minutes" {
  description = "Alarm when the latest restorable time falls further behind than this (transaction logs not shipping)."
  type        = number
  default     = 15
}
