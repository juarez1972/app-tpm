# provisioner-policy — enrollment de dispositivos (P1): registra/rotaciona K.
# Token separado do verificador; não deve ser carregado pelo serviço de verificação.
path "secret/data/tpm-verified/*" {
  capabilities = ["create", "update", "read"]
}

path "secret/metadata/tpm-verified/*" {
  capabilities = ["read", "list", "delete"]
}
