locals {
  zone_name    = "guiosoft.info"
  tunnel_cname = "${cloudflare_zero_trust_tunnel_cloudflared.homelab.id}.cfargotunnel.com"
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "homelab" {
  account_id = var.cloudflare_account_id
  name       = var.cloudflare_tunnel_name
  config_src = "cloudflare"

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "homelab" {
  account_id = var.cloudflare_account_id
  # The resource, not var.cloudflare_tunnel_id: on a rebuild in a new account the
  # tunnel is created first and this follows it. Adopting the existing tunnel
  # imports it under the same address, so the resolved id does not change.
  tunnel_id = cloudflare_zero_trust_tunnel_cloudflared.homelab.id

  config = {
    ingress = [
      # Registry is LAN-only. Like Firecrawl, this rule must precede the
      # wildcard: the DNS record for *.guiosoft.info still points here, so
      # without it the registry would be reachable from the internet as soon
      # as its Traefik Ingress reconciles.
      {
        hostname       = "registry.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      # Firecrawl is LAN-only. Keep this rule before the wildcard so requests
      # arriving through Cloudflare never reach Traefik, even though the
      # wildcard DNS record still points *.guiosoft.info at this tunnel.
      {
        hostname       = "firecrawl.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      # Keycloak is LAN-only. Same pattern: block public access before the
      # wildcard so the OIDC issuer is not reachable from the internet.
      {
        hostname       = "auth.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      # Grafana is LAN-only via split-DNS on MikroTik. The block is declared
      # before its Ingress exists, so enabling the Ingress later cannot expose
      # the dashboard through the wildcard.
      {
        hostname       = "grafana.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      # AI hub/router/memory are LAN-only (LAN or Tailscale, never public).
      # Declared before their Ingresses exist for the same reason as Grafana.
      {
        hostname       = "hub.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      {
        hostname       = "router.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      {
        hostname       = "memory.guiosoft.info"
        service        = "http_status:404"
        origin_request = {}
      },
      {
        hostname = "*.guiosoft.info"
        # This origin must be reachable by both the current host systemd
        # connector and the future cloudflared Pod during the migration.
        # Do not use 127.0.0.1 here: inside Kubernetes it would point at the
        # cloudflared Pod itself instead of Traefik/ServiceLB on the node.
        service        = var.cloudflare_tunnel_origin_url
        origin_request = {}
      },
      {
        service = "http_status:404"
      }
    ]
  }

  lifecycle {
    prevent_destroy = true
  }
}

# The wildcard is what makes every Traefik Ingress reachable from the internet,
# which is why the tunnel above blocks the LAN-only hostnames first. Adopting an
# existing account means importing this record, not creating a second one.
resource "cloudflare_dns_record" "wildcard" {
  zone_id = var.cloudflare_zone_id
  name    = "*.${local.zone_name}"
  type    = "CNAME"
  content = local.tunnel_cname
  ttl     = 1
  proxied = true

  lifecycle {
    prevent_destroy = true
  }
}

# Connector token for the host: `terraform output -raw tunnel_token`.
# Without it the rebuild still needs the dashboard, which is the step this removes.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "homelab" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.homelab.id
}
