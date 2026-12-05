output "exit_node_group_id" {
  description = "NetBird group ID containing exit-node routing peers."
  value       = data.netbird_group.exit_nodes.id
}

output "exit_node_route_id" {
  description = "NetBird route ID for the toaster.town 0.0.0.0/0 exit node."
  value       = netbird_route.toaster_town_exit.id
}

output "exit_node_setup_key_id" {
  description = "NetBird setup key ID (plaintext value is stored only in SSM Parameter Store)."
  value       = netbird_setup_key.toaster_town_exit.id
}

output "setup_key_ssm_parameter_name" {
  description = "SSM Parameter Store SecureString name for toaster.town enrollment."
  value       = aws_ssm_parameter.toaster_town_setup_key.name
}

output "exit_node_dns_group_id" {
  description = "NetBird nameserver group ID for exit-node public DNS."
  value       = var.enable_exit_node_dns ? netbird_nameserver_group.exit_node_dns[0].id : null
}
