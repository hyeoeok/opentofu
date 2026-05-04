terraform {
  required_version = ">= 1.6.0"

  backend "s3" {
    bucket = "tfstate"
    key    = "vms/_placeholder/terraform.tfstate"
    region = "us-east-1"

    endpoints = {
      s3 = "http://minio.placeholder:9000"
    }

    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_s3_checksum            = true
    use_path_style              = true
  }
}
