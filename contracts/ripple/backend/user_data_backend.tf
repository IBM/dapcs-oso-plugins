// Copyright (c) 2025 IBM Corp.
// All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

check "encryption_pass_warning" {
  assert {
    condition     = var.OSOENCRYPTIONPASS != ""
    error_message = "WARNING: OSOENCRYPTIONPASS is not set in terraform.tfvars. Documents will transit the conductor pipeline without AES-GCM encryption or HMAC-SHA256 integrity protection."
  }
}

check "vault_ids_warning" {
  assert {
    condition     = length(var.VAULT_IDS) > 0
    error_message = "WARNING: VAULT_IDS list is empty. No cold-bridge or vault containers will be generated in the backend pod."
  }
}

resource "local_file" "ibm_cfg" {
  for_each        = { for v in local.resolved_vaults : tostring(v.num) => v }
  content         = local.ibm_cfg
  filename        = "podman-play/ibm${each.value.num}.cfg"
  file_permission = "0664"
}

resource "local_file" "grep_ca" {
  content = var.INTERNAL_GREP11 ? tls_self_signed_cert.grep11_ca_cert.cert_pem : var.GREP11_CA
  filename = "podman-play/cert/ca.pem"
  file_permission = "0664"
}

resource "local_file" "grep_client_key" {
  content = var.INTERNAL_GREP11 ? tls_private_key.client_key.private_key_pem_pkcs8 : var.GREP11_CLIENT_KEY
  filename = "podman-play/cert/client-key.pem"
  file_permission = "0600"
}

resource "local_file" "grep_client_cert" {
  content = var.INTERNAL_GREP11 ? tls_locally_signed_cert.client_cert.cert_pem : var.GREP11_CLIENT_CERT
  filename = "podman-play/cert/client.pem"
  file_permission = "0664"
}


locals {
  # Internal GREP11: one ep11server per crypto domain. DOMAINS wins; DOMAIN (single value) is the legacy fallback.
  # Servers share the pod network namespace, so each gets a unique port (9877, 9878, ...). Nginx owns 9876.
  grep11_domains = length(var.DOMAINS) > 0 ? var.DOMAINS : (var.DOMAIN != null && var.DOMAIN != "" ? [var.DOMAIN] : [])
  grep11_servers = var.INTERNAL_GREP11 ? [
    for i, domain in local.grep11_domains : {
      num    = i + 1
      domain = domain
      port   = 9877 + i
    }
  ] : []

  # Assign each vault a 1-based label (num) and a unique gRPC port (10001, 10002, ...).
  resolved_vaults = [
    for i, vault_id in var.VAULT_IDS : {
      vault_id        = vault_id
      num             = i + 1
      kms_port        = 11000 + i
      grpc_port       = 10001 + i
      bridge_port      = 9123 + i
      bridge_host_port = 9100 + i
      platform        = "kms"
    }
  ]

  # Render one ConfigMap per vault from supervisord.tftpl; injected at the top of backend.yml.
  supervisord_configmaps = templatefile(
    "${path.module}/supervisord.tftpl",
    { tpl = { vaults = local.resolved_vaults } }
  )
}

resource "local_file" "podman-play" {
  content = templatefile(
    "${path.module}/backend.yml.tftpl",
    { tpl = {
      supervisord_configmaps = local.supervisord_configmaps,
      backend_plugin_image = var.BACKEND_PLUGIN_IMAGE,
      cold_bridge_image = var.COLD_BRIDGE_IMAGE,
      cold_vault_image = var.COLD_VAULT_IMAGE,
      kmsconnect_image = var.KMSCONNECT_IMAGE,
      vaults = local.resolved_vaults,
      passphrase = var.PASSPHRASE,
      notary_messaging_public_key = var.NOTARY_MESSAGING_PUBLIC_KEY,
      OSOENCRYPTIONPASS = var.OSOENCRYPTIONPASS,
      enable_ep11server = var.INTERNAL_GREP11,
      crypto_pass_enable = var.CRYPTO_PASSTHROUGH_ENABLEMENT,
      grep11_image = var.GREP11_IMAGE,
      grep11_servers = local.grep11_servers,
      nginx_image = var.NGINX_IMAGE,
    } },
  )
  filename = "podman-play/play.yml"
  file_permission = "0600"

  lifecycle {
    precondition {
      condition     = !var.INTERNAL_GREP11 || length(local.grep11_domains) > 0
      error_message = "INTERNAL_GREP11 is true but no crypto domain is set. Set DOMAINS (preferred) or DOMAIN."
    }
    precondition {
      condition     = !var.INTERNAL_GREP11 || (var.NGINX_IMAGE != null && var.NGINX_IMAGE != "")
      error_message = "INTERNAL_GREP11 is true but NGINX_IMAGE is not set."
    }
    precondition {
      condition     = !var.INTERNAL_GREP11 || (var.GREP11_IMAGE != null && var.GREP11_IMAGE != "")
      error_message = "INTERNAL_GREP11 is true but GREP11_IMAGE is not set."
    }
  }

  depends_on = [
    local_file.ibm_cfg,
    local_file.grep_ca,
    local_file.grep_client_key,
    local_file.grep_client_cert,
    local_file.grep11_cfg,
    local_file.grep11_nginx_cfg,
    local_file.grep11_ca_cert,
    local_file.grep11_server_key,
    local_file.grep11_server_cert,
    null_resource.crypto_deps
  ]
}

resource "null_resource" "crypto_deps" {
  count = var.CRYPTO_PASSTHROUGH_ENABLEMENT ? 0 : 1

  depends_on = [
    local_file.c16_client_cfg,
    local_file.c16_ca_cert,
    local_file.c16_client_cert,
    local_file.c16_client_key
  ]
}

# archive of the folder containing the podman-play pod YAML and supporting files (ibm.cfg, certs, etc.)
# All files get bundled into a tgz (base64 encoded).
resource "hpcr_tgz" "workload" {
  depends_on = [local_file.podman-play]
  folder = "podman-play"
}

# Remove the plaintext play.yml (contains OSOENCRYPTIONPASS) after it has been archived to avoid
# leaving it on disk in an intermediate file.
resource "null_resource" "cleanup_backend_play" {
  depends_on = [hpcr_tgz.workload]

  triggers = {
    play_content = local_file.podman-play.content
  }

  provisioner "local-exec" {
    command = "rm -f podman-play/play.yml"
  }

  provisioner "local-exec" {
    when    = destroy
    command = "rm -f podman-play/play.yml"
  }
}

locals {
  grep11_endpoint = var.STATIC_IP ? var.GREP11_ENDPOINT: format("%s-cs-backend-grep11.control23.dap.local:9876", var.PREFIX)
  ibm_cfg = <<-EOT
    system = onprem
    endpoint = ${var.INTERNAL_GREP11 ? "localhost:9876": local.grep11_endpoint}
  EOT
  compose = {
    "play" : {
      "archive" : hpcr_tgz.workload.rendered
    }
  }
  workload = merge(local.workload_template, local.compose)
}

# In this step we encrypt the fields of the contract and sign the env and workload field. The certificate to execute the
# encryption it built into the provider and matches the latest HPCR image. If required it can be overridden.
# We use a temporary, random keypair to execute the signature. This could also be overriden.
resource "hpcr_text_encrypted" "contract" {
  text      = yamlencode(local.workload)
  cert      = var.HPCR_CERT == "" ? null : var.HPCR_CERT
}

resource "local_file" "contract_encrypted" {
  content  = hpcr_text_encrypted.contract.rendered
  filename = "backend.yml"
  file_permission = "0600"
}


# One server config per crypto domain: srv1/grep11server-1.yaml, grep11server-2.yaml, ...
resource "local_file" "grep11_cfg" {
  for_each = { for s in local.grep11_servers : tostring(s.num) => s }
  content = local.grep11_cfg[each.key]
  filename = "${path.module}/podman-play/srv1/grep11server-${each.value.num}.yaml"
  file_permission = "0664"
}

# Nginx stream proxy: 9876 -> the ep11server containers (failover across domains).
resource "local_file" "grep11_nginx_cfg" {
  count = var.INTERNAL_GREP11 ? 1 : 0
  content = templatefile("${path.module}/nginx.conf.tftpl", { tpl = { servers = local.grep11_servers } })
  filename = "${path.module}/podman-play/nginx/nginx.conf"
  file_permission = "0664"
}

resource "local_file" "grep11_ca_cert" {
  count = var.INTERNAL_GREP11 ? 1 : 0
  content = tls_self_signed_cert.grep11_ca_cert.cert_pem
  filename = "${path.module}/podman-play/srv1/grep11ca.pem"
  file_permission = "0664"
}

resource "local_file" "grep11_server_key" {
  count = var.INTERNAL_GREP11 ? 1 : 0
  content = tls_private_key.server_key.private_key_pem
  filename = "${path.module}/podman-play/srv1/grep11server-key.pem"
  file_permission = "0600"
}

resource "local_file" "grep11_server_cert" {
  count = var.INTERNAL_GREP11 ? 1 : 0
  content = tls_locally_signed_cert.server_cert.cert_pem
  filename = "${path.module}/podman-play/srv1/grep11server.pem"
  file_permission = "0664"
}

resource "local_file" "c16_client_cfg" {
  count = (var.INTERNAL_GREP11 && !var.CRYPTO_PASSTHROUGH_ENABLEMENT) ? 1 : 0
  content = local.c16_cfg
  filename = "${path.module}/podman-play/cfg/c16client.yaml"
  file_permission = "0664"
}

resource "local_file" "c16_ca_cert" {
  count = (var.INTERNAL_GREP11 && !var.CRYPTO_PASSTHROUGH_ENABLEMENT) ? 1 : 0
  content = var.C16_CA_CERT
  filename = "${path.module}/podman-play/cfg/ca.pem"
  file_permission = "0664"
}

resource "local_file" "c16_client_cert" {
  count = (var.INTERNAL_GREP11 && !var.CRYPTO_PASSTHROUGH_ENABLEMENT) ? 1 : 0
  content = var.C16_CLIENT_CERT
  filename = "${path.module}/podman-play/cfg/c16client.pem"
  file_permission = "0664"
}

resource "local_file" "c16_client_key" {
  count = (var.INTERNAL_GREP11 && !var.CRYPTO_PASSTHROUGH_ENABLEMENT) ? 1 : 0
  content = var.C16_CLIENT_KEY
  filename = "${path.module}/podman-play/cfg/c16client-key.pem"
  file_permission = "0600"
}

locals {
  c16_cfg = <<-EOT
loglevel: ${var.C16_CLIENT_LOGLEVEL}
servers:
  - hostname: ${var.C16_CLIENT_HOST}
    port: ${var.C16_CLIENT_PORT}
    mTLS: true
    server_cert_file: "/etc/c16/ca.pem"
    client_key_file: "/etc/c16/c16client-key.pem"
    client_cert_file: "/etc/c16/c16client.pem"
EOT

  # Same server config as before, rendered once per crypto domain with its own port.
  grep11_cfg = {
    for s in local.grep11_servers : tostring(s.num) => <<-EOT
logging:
  levels:
    entry: debug
ep11crypto:
  enabled: true
  connection:
    address: 0.0.0.0
    port: ${s.port}
    tls:
      enabled: true
      certfile: /cfg/grep11server.pem
      keyfile: /cfg/grep11server-key.pem
      mutual: true
      cacert: /cfg/grep11ca.pem
      cacertbytes:
      certfilebytes:
      keyfilebytes:
    keepalive:
      serverKeepaliveTime: 30
      serverKeepaliveTimeout: 5
  domain: "${s.domain}"
EOT
  }
}
