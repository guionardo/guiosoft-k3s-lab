variable "cloudflare_account_id" {
  description = "Cloudflare account ID."
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Cloudflare zone ID for guiosoft.info."
  type        = string
}

variable "cloudflare_tunnel_id" {
  description = "Existing tunnel UUID, read only by scripts/cloudflare-import.sh. Terraform uses the tunnel resource id, so a fresh account needs no value here."
  type        = string
  default     = ""
}

variable "cloudflare_tunnel_name" {
  description = "Existing Cloudflare Tunnel name as shown in Zero Trust."
  type        = string
}

variable "cloudflare_tunnel_origin_url" {
  description = "Origin URL shared by host and Kubernetes cloudflared replicas during migration."
  type        = string
  default     = "http://192.168.88.9:80"
}

variable "cloudflare_wildcard_record_id" {
  description = "32-character DNS record ID of *.guiosoft.info, read only by scripts/cloudflare-import.sh. Leave empty on a fresh account: apply creates the record. This is not the cfargotunnel hostname."
  type        = string
  default     = ""
}
