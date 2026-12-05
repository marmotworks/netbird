data "netbird_group" "exit_nodes" {
  name = var.exit_node_group_name
}

data "netbird_group" "distribution" {
  for_each = toset(var.distribution_group_names)
  name     = each.value
}

resource "netbird_setup_key" "toaster_town_exit" {
  name                   = "toaster-town-exit-node"
  type                   = "one-off"
  expiry_seconds         = 0
  auto_groups            = [data.netbird_group.exit_nodes.id]
  ephemeral              = false
  revoked                = false
  allow_extra_dns_labels = false
}

resource "aws_ssm_parameter" "toaster_town_setup_key" {
  name        = var.setup_key_ssm_parameter_name
  description = "Single-use NetBird setup key for enrolling the toaster.town exit node"
  type        = "SecureString"
  value       = netbird_setup_key.toaster_town_exit.key

  tags = {
    Project   = "NetBird"
    ManagedBy = "Terraform"
  }
}

resource "netbird_route" "toaster_town_exit" {
  network_id      = var.exit_node_network_id
  description     = "AWS us-east-1 exit node (netbird.toaster.town)"
  network         = "0.0.0.0/0"
  peer_groups     = [data.netbird_group.exit_nodes.id]
  groups          = [for g in data.netbird_group.distribution : g.id]
  masquerade      = true
  keep_route      = true
  metric          = 9999
  enabled         = true
  skip_auto_apply = true
}

# DNS filtering is intentionally NOT a nameserver push: a push filters every mesh
# peer regardless of exit-node selection. Filtering follows exit-node usage instead
# via the exit node's port-53 hijack (see NetBirdDnsConvergeDocument), so peers only
# reach Pi-hole while their traffic traverses the exit-node route.
