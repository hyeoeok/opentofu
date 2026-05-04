variable "instance_name" {
  description = "OpenStack instance (server) name"
  type        = string
}

variable "flavor_name" {
  description = "Nova flavor name (defines vCPU + memory)"
  type        = string
}

variable "image_name" {
  description = "Glance image name used for the boot volume"
  type        = string
}

variable "network_name" {
  description = "Neutron network name to attach the instance to"
  type        = string
}

variable "boot_volume_size" {
  description = "Boot volume size in GB (Cinder volume created from the Glance image)"
  type        = number
}

variable "data_volume_size" {
  description = "Optional additional data volume size in GB. 0 means no extra volume."
  type        = number
  default     = 0
}

variable "user_data" {
  description = "cloud-init user data (raw string). Empty = no user data is sent to OpenStack."
  type        = string
  default     = ""
}
