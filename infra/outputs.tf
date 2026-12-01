output "api_url" {
  value = "https://${var.api_hostname}"
}

output "staging_url" {
  value = "https://${var.staging_api_hostname}"
}

output "server_ipv4" {
  value = vultr_instance.api.main_ip
}

output "server_ipv6" {
  value = vultr_instance.api.v6_main_ip
}

output "files_url" {
  description = "The story bucket's public base URL."
  value       = var.files_hostname == "" ? null : "https://${var.files_hostname}"
}

output "staging_files_url" {
  description = "Staging's story bucket public base URL, when staging_files_hostname is set."
  value       = var.staging_files_hostname == "" ? null : "https://${var.staging_files_hostname}"
}

# `tofu output -raw cli_env` prints the CLI's configuration for cli.env, apart from the
# OpenCode and Speechify keys, which aren't Terraform's.
output "cli_env" {
  sensitive = true
  value     = <<-EOT
    POSTILLA_SERVER_URL=https://${var.api_hostname}
    POSTILLA_AUTHOR_TOKEN=${random_password.author_token.result}
    POSTILLA_R2_ACCOUNT_ID=${var.cloudflare_account_id}
    POSTILLA_R2_ACCESS_KEY_ID=${cloudflare_account_token.cli.id}
    POSTILLA_R2_SECRET_ACCESS_KEY=${local.cli_secret}
    POSTILLA_R2_BUCKET=${cloudflare_r2_bucket.stories.name}
  EOT
}

# `tofu output -raw cli_env_staging` prints the same for staging, for cli.staging.env.
output "cli_env_staging" {
  sensitive = true
  value     = <<-EOT
    POSTILLA_SERVER_URL=https://${var.staging_api_hostname}
    POSTILLA_AUTHOR_TOKEN=${random_password.staging_author_token.result}
    POSTILLA_R2_ACCOUNT_ID=${var.cloudflare_account_id}
    POSTILLA_R2_ACCESS_KEY_ID=${cloudflare_account_token.cli_staging.id}
    POSTILLA_R2_SECRET_ACCESS_KEY=${local.cli_staging_secret}
    POSTILLA_R2_BUCKET=${cloudflare_r2_bucket.staging_stories.name}
  EOT
}

# `tofu output -raw content_build_env` prints postilla-content's production secrets as dotenv,
# for its `production` GitHub environment:
#   gh secret set -R cosmopool/postilla-content --env production -f <(tofu output -raw content_build_env)
output "content_build_env" {
  sensitive = true
  value     = <<-EOT
    R2_ACCOUNT_ID=${var.cloudflare_account_id}
    R2_ACCESS_KEY_ID=${cloudflare_account_token.content_build.id}
    R2_SECRET_ACCESS_KEY=${local.content_secret}
    R2_BUCKET=${cloudflare_r2_bucket.stories.name}
  EOT
}

# The same for its `staging` GitHub environment.
output "content_build_env_staging" {
  sensitive = true
  value     = <<-EOT
    R2_ACCOUNT_ID=${var.cloudflare_account_id}
    R2_ACCESS_KEY_ID=${cloudflare_account_token.content_build_staging.id}
    R2_SECRET_ACCESS_KEY=${local.content_staging_secret}
    R2_BUCKET=${cloudflare_r2_bucket.staging_stories.name}
  EOT
}
