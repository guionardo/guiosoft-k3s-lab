# No Firecrawl Access outputs remain: Firecrawl is LAN-only and no longer
# requires Cloudflare Access Service Tokens.

output "tunnel_token" {
  description = "Cloudflare Tunnel connector token. Feed it to cloudflared on the host; never commit it."
  value       = data.cloudflare_zero_trust_tunnel_cloudflared_token.homelab.token
  sensitive   = true
}

output "tunnel_id" {
  description = "Tunnel UUID, useful when filling terraform.tfvars for an import."
  value       = cloudflare_zero_trust_tunnel_cloudflared.homelab.id
}

output "wildcard_record_id" {
  description = "DNS record ID of *.guiosoft.info, used by scripts/cloudflare-import.sh."
  value       = cloudflare_dns_record.wildcard.id
}
