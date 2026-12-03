# app-policy — token do VERIFICADOR (hvac read_secret_version).
# SOMENTE LEITURA em secret/tpm-verified/*. Não escreve, não apaga e não tem
# acesso a sys/* : sys/init, sys/unseal, sys/seal-status e sys/health são
# endpoints sem autenticação, então não precisam de capability.
# A escrita (enrollment de dispositivos) fica em provisioner_policy.hcl.
path "secret/data/tpm-verified/*" {
  capabilities = ["read"]
}
