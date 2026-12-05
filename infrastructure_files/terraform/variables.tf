variable "netbird_management_url" {
  type        = string
  default     = "https://netbird.toaster.town"
  description = "Base URL of the self-hosted NetBird management server."
}

variable "aws_region" {
  type        = string
  default     = "us-east-1"
  description = "AWS region hosting the NetBird EC2 server and SSM Parameter Store."
}

variable "exit_node_group_name" {
  type        = string
  default     = "pi-fleet-exit"
  description = "NetBird peer group whose members act as exit-node routing peers."
}

variable "distribution_group_names" {
  type        = list(string)
  default     = ["All"]
  description = "NetBird distribution groups granted access to use the exit node."
}

variable "exit_node_network_id" {
  type        = string
  default     = "toaster-town-exit"
  description = "Network route identifier for the toaster.town exit node."
}

variable "setup_key_ssm_parameter_name" {
  type        = string
  default     = "/netbird/toaster-town/setup-key"
  description = "SSM Parameter Store SecureString path storing the single-use setup key."
}

variable "enable_exit_node_dns" {
  type        = bool
  default     = true
  description = "Create a primary public DNS nameserver group to prevent DNS leaks when using the exit node."
}

variable "dns_nameservers" {
  type        = list(string)
  default     = ["1.1.1.1", "1.0.0.1"]
  description = "Upstream UDP/53 resolvers pushed to peers when enable_exit_node_dns is true."
}
