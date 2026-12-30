terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.30.0"
    }

    migadu = {
      source  = "metio/migadu"
      version = "2026.12.29"
    }

    tailscale = {
      source  = "tailscale/tailscale"
      version = "0.30.0"
    }
  }
  required_version = ">= 1.7.0"

  backend "s3" {
    bucket = "states"
    key    = "opentofu/terraform.tfstate"
    region = "eu-central-1"

    skip_credentials_validation = true
    skip_region_validation      = true
    use_path_style              = true

    endpoints = {
      s3 = "https://s3.ajgon.casa"
    }
  }

  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.tfvars_passphrase
      iterations = 600000
    }

    method "aes_gcm" "main" { keys = key_provider.pbkdf2.main }

    state {
      enforced = true
      method   = method.aes_gcm.main
    }
  }
}
