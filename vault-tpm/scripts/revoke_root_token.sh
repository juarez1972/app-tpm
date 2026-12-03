#!/usr/bin/env bash
#
# revoke_root_token.sh — Cria um token de MENOR PRIVILÉGIO e, só depois de
# validá-lo, REVOGA o root token inicial do Vault.
#
# Boa prática de segurança: o root token inicial (gerado por sys/init e selado
# no TPM) tem poder total e não deve ser usado no dia a dia. Este utilitário:
#
#   1. Recupera o root token do TPM (scripts/get_root_token.sh) — nunca em disco.
#   2. Garante que o KV v2 está montado em `secret/`.
#   3. Escreve duas policies: "app-policy" (SOMENTE LEITURA em tpm-verified/*, token do
#      verificador; scripts/setup_vault_policies.hcl) e "provisioner-policy" (escrita, usada
#      no enrollment de dispositivos; scripts/provisioner_policy.hcl).
#   4. Cria um token FILHO para cada policy (renovável, TTL configurável).
#   5. VALIDA os tokens (provisioner escreve; app-token lê e recebe 403 ao escrever/apagar).
#   6. Sela os tokens no TPM (app_token.enc, provisioner_token.enc) — sem texto claro.
#   7. Só então REVOGA o root token (revoke-self).
#   8. Confirma que o root deixou de funcionar (lookup-self com o root -> 403).
#
# SEGURANÇA: a revogação é IRREVERSÍVEL. Depois dela, não há mais como gerar
# um root token exceto pelo procedimento oficial de "generate-root" (que exige
# o quorum de unseal keys — que continuam seladas no TPM). Por isso o script
# só revoga após provar que o token de menor privilégio funciona.
#
# Uso:
#   cd vault-tpm
#   export VAULT_ADDR="http://127.0.0.1:8201"     # porta do host -> container
#   ./scripts/revoke_root_token.sh                 # cria app-token e revoga root
#   ./scripts/revoke_root_token.sh --dry-run       # faz tudo, MENOS revogar
#
# Recuperar depois o token de menor privilégio (selado no TPM):
#   export VAULT_TOKEN="$(TOKEN_BASENAME=app_token \
#       ./scripts/get_root_token.sh --quiet)"
#   vault token lookup            # confirma: policies=[app-policy]
#
# Variáveis de ambiente:
#   VAULT_ADDR       (default: http://127.0.0.1:8201)
#   TPM_DATA_DIR     (default: ./tpm-data)
#   TPM2TOOLS_TCTI   (default: device:/dev/tpmrm0 ; use swtpm:path=... em VM/CI)
#   TPM_SRK_HANDLE   (default: 0x81010001)
#   APP_POLICY_NAME  (default: app-policy)
#   APP_POLICY_FILE  (default: scripts/setup_vault_policies.hcl)
#   PROV_POLICY_NAME / PROV_POLICY_FILE / PROV_TOKEN_TTL  (provisioner-policy; scripts/provisioner_policy.hcl; 768h)
#   APP_TOKEN_TTL    (default: 768h)   # TTL do token de menor privilégio
#   KV_MOUNT         (default: secret) # ponto de montagem KV v2

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

VAULT_ADDR="${VAULT_ADDR:-http://127.0.0.1:8201}"
TPM_DATA_DIR="${TPM_DATA_DIR:-${PROJECT_DIR}/tpm-data}"
TCTI="${TPM2TOOLS_TCTI:-device:/dev/tpmrm0}"
SRK_HANDLE="${TPM_SRK_HANDLE:-0x81010001}"
PCR_POLICY="${TPM_PCR_POLICY-sha256:0,7}"   # vazio = sem política PCR
APP_POLICY_NAME="${APP_POLICY_NAME:-app-policy}"
APP_POLICY_FILE="${APP_POLICY_FILE:-${PROJECT_DIR}/scripts/setup_vault_policies.hcl}"
APP_TOKEN_TTL="${APP_TOKEN_TTL:-768h}"
PROV_POLICY_NAME="${PROV_POLICY_NAME:-provisioner-policy}"
PROV_POLICY_FILE="${PROV_POLICY_FILE:-${PROJECT_DIR}/scripts/provisioner_policy.hcl}"
PROV_TOKEN_TTL="${PROV_TOKEN_TTL:-768h}"
KV_MOUNT="${KV_MOUNT:-secret}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

# ---------------------------------------------------------------------------
if [ -t 1 ]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YEL=$'\033[1;33m'; BLU=$'\033[0;34m'; NC=$'\033[0m'
else
  RED=""; GREEN=""; YEL=""; BLU=""; NC=""
fi
info(){ echo "${BLU}[INFO]${NC} $*"; }
ok(){ echo "${GREEN}[ OK ]${NC} $*"; }
warn(){ echo "${YEL}[WARN]${NC} $*"; }
err(){ echo "${RED}[FAIL]${NC} $*" >&2; }

for b in curl python3 tpm2_load tpm2_unseal tpm2_create; do
  command -v "$b" >/dev/null 2>&1 || { err "dependência ausente: $b"; exit 3; }
done

# jq é opcional: usamos python para JSON.
json_get() { python3 -c "import sys,json;d=json.load(sys.stdin);print(eval('d'+sys.argv[1]))" "$1"; }

# API helpers -----------------------------------------------------------------
# 'api' imprime o body no stdout e grava o HTTP code em ${API_CODE_FILE}.
# Como normalmente chamamos via $(api ...) (subshell), NÃO dá para confiar numa
# variável global; por isso o código HTTP vai para um arquivo lido pelo pai.
API_CODE_FILE="$(mktemp /tmp/revoke-apicode.XXXXXX)"
API_CODE=""
trap 'rm -f "${API_CODE_FILE}" 2>/dev/null || true' EXIT
api() {  # api METHOD PATH [json-body]  -> stdout=body ; HTTP code em ${API_CODE_FILE}
  local method="$1" path="$2" body="${3:-}"
  local tmp; tmp="$(mktemp)"
  local code
  if [ -n "${body}" ]; then
    code="$(curl -s -o "${tmp}" -w '%{http_code}' -X "${method}" \
      -H "X-Vault-Token: ${VAULT_TOKEN}" -H 'Content-Type: application/json' \
      --data "${body}" "${VAULT_ADDR}/v1/${path}")"
  else
    code="$(curl -s -o "${tmp}" -w '%{http_code}' -X "${method}" \
      -H "X-Vault-Token: ${VAULT_TOKEN}" "${VAULT_ADDR}/v1/${path}")"
  fi
  printf '%s' "${code}" > "${API_CODE_FILE}"
  cat "${tmp}"; rm -f "${tmp}"
}
# Lê o código HTTP da última chamada 'api' para ${API_CODE}.
code() { API_CODE="$(cat "${API_CODE_FILE}" 2>/dev/null || echo 000)"; }

# ---------------------------------------------------------------------------
# 1. Recupera o root token do TPM
# ---------------------------------------------------------------------------
info "recuperando o root token do TPM…"
ROOT_TOKEN="$(TPM_DATA_DIR="${TPM_DATA_DIR}" TPM2TOOLS_TCTI="${TCTI}" \
  TPM_SRK_HANDLE="${SRK_HANDLE}" bash "${SCRIPT_DIR}/get_root_token.sh" --quiet)"
[ -n "${ROOT_TOKEN}" ] || { err "não consegui recuperar o root token do TPM."; exit 4; }
export VAULT_TOKEN="${ROOT_TOKEN}"

# valida o root
out="$(api GET auth/token/lookup-self)"; code
[ "${API_CODE}" = "200" ] || { err "root token não autentica (HTTP ${API_CODE}). Vault destravado?"; exit 4; }
ok "root token válido (autenticado no Vault)."

# ---------------------------------------------------------------------------
# 2. Garante o KV v2 em ${KV_MOUNT}
# ---------------------------------------------------------------------------
info "verificando engine KV v2 em '${KV_MOUNT}/'…"
mounts="$(api GET sys/mounts)"
if echo "${mounts}" | python3 -c "import sys,json;m=json.load(sys.stdin);sys.exit(0 if '${KV_MOUNT}/' in m else 1)" 2>/dev/null; then
  ok "engine '${KV_MOUNT}/' já montado."
else
  info "montando KV v2 em '${KV_MOUNT}/'…"
  api POST "sys/mounts/${KV_MOUNT}" '{"type":"kv","options":{"version":"2"}}' >/dev/null; code
  [ "${API_CODE}" = "200" ] || [ "${API_CODE}" = "204" ] \
    || { err "falha ao montar KV (HTTP ${API_CODE})."; exit 5; }
  ok "KV v2 montado em '${KV_MOUNT}/'."
fi

# ---------------------------------------------------------------------------
# 3. Escreve as policies de menor privilégio (separação de papéis)
#    - app-policy         : SOMENTE LEITURA em secret/data/tpm-verified/*
#                           (token do verificador; hvac read_secret_version)
#    - provisioner-policy : escrita em tpm-verified/* (enrollment de dispositivos, P1)
# ---------------------------------------------------------------------------
put_policy() {  # put_policy NAME FILE
  local name="$1" file="$2" pj
  [ -f "${file}" ] || { err "policy não encontrada: ${file}"; exit 6; }
  info "aplicando policy '${name}' a partir de ${file}…"
  pj="$(python3 -c "import json,sys;print(json.dumps({'policy':open(sys.argv[1]).read()}))" "${file}")"
  api PUT "sys/policies/acl/${name}" "${pj}" >/dev/null; code
  [ "${API_CODE}" = "200" ] || [ "${API_CODE}" = "204" ] \
    || { err "falha ao escrever a policy '${name}' (HTTP ${API_CODE})."; exit 6; }
  ok "policy '${name}' aplicada."
}
put_policy "${APP_POLICY_NAME}" "${APP_POLICY_FILE}"
put_policy "${PROV_POLICY_NAME}" "${PROV_POLICY_FILE}"

# ---------------------------------------------------------------------------
# 4. Cria os tokens filhos de menor privilégio
# ---------------------------------------------------------------------------
NEW_TOKEN=""
create_token() {  # create_token POLICY TTL DISPLAY_NAME -> NEW_TOKEN
  local body created
  body="$(python3 -c "import json,sys;print(json.dumps({'policies':[sys.argv[1]],'ttl':sys.argv[2],'renewable':True,'display_name':sys.argv[3],'no_parent':True}))" "$1" "$2" "$3")"
  created="$(api POST auth/token/create "${body}")"; code
  [ "${API_CODE}" = "200" ] || { err "falha ao criar token '$1' (HTTP ${API_CODE}): ${created}"; exit 7; }
  NEW_TOKEN="$(echo "${created}" | json_get "['auth']['client_token']")"
  [ -n "${NEW_TOKEN}" ] && [ "${NEW_TOKEN}" != "None" ] || { err "token '$1' veio vazio."; exit 7; }
}
info "criando tokens de menor privilégio (${APP_POLICY_NAME}: ${APP_TOKEN_TTL}; ${PROV_POLICY_NAME}: ${PROV_TOKEN_TTL})…"
create_token "${APP_POLICY_NAME}" "${APP_TOKEN_TTL}" "app-least-privilege"; APP_TOKEN="${NEW_TOKEN}"
create_token "${PROV_POLICY_NAME}" "${PROV_TOKEN_TTL}" "provisioner"; PROV_TOKEN="${NEW_TOKEN}"
ok "tokens de menor privilégio criados."

# ---------------------------------------------------------------------------
# 5. VALIDA os tokens novos antes de qualquer revogação
# ---------------------------------------------------------------------------
info "validando os tokens de menor privilégio…"
SAVED_ROOT="${VAULT_TOKEN}"

check_token() {  # check_token TOKEN POLICY
  export VAULT_TOKEN="$1"
  local out pols
  out="$(api GET auth/token/lookup-self)"; code
  [ "${API_CODE}" = "200" ] || { err "token '$2' não autentica (HTTP ${API_CODE})."; exit 8; }
  pols="$(echo "${out}" | json_get "['data']['policies']")"
  echo "${pols}" | grep -q "$2" || { err "token sem a policy esperada '$2': ${pols}"; exit 8; }
  echo "${pols}" | grep -q "root" && { err "token '$2' carrega a policy root: ${pols}"; exit 8; }
  ok "token '$2' autentica; policies=${pols}."
}
check_token "${APP_TOKEN}" "${APP_POLICY_NAME}"
check_token "${PROV_TOKEN}" "${PROV_POLICY_NAME}"

TEST_PATH="${KV_MOUNT}/data/tpm-verified/ci-check"
# provisionador ESCREVE; verificador só LÊ e não consegue escrever nem apagar
export VAULT_TOKEN="${PROV_TOKEN}"
api POST "${TEST_PATH}" '{"data":{"canary":"ok"}}' >/dev/null; code
{ [ "${API_CODE}" = "200" ] || [ "${API_CODE}" = "204" ]; } \
  || { err "provisioner não conseguiu escrever em ${TEST_PATH} (HTTP ${API_CODE})."; exit 8; }
ok "provisioner escreve em ${TEST_PATH}."

export VAULT_TOKEN="${APP_TOKEN}"
read_out="$(api GET "${TEST_PATH}")"; code
{ [ "${API_CODE}" = "200" ] && echo "${read_out}" | grep -q '"canary"'; } \
  || { err "app-token não conseguiu ler ${TEST_PATH} (HTTP ${API_CODE})."; exit 8; }
ok "app-token lê ${TEST_PATH}."
api POST "${TEST_PATH}" '{"data":{"canary":"tamper"}}' >/dev/null; code
[ "${API_CODE}" = "403" ] || { err "app-token NÃO deveria escrever (HTTP ${API_CODE})."; exit 8; }
api DELETE "${TEST_PATH}" >/dev/null; code
[ "${API_CODE}" = "403" ] || { err "app-token NÃO deveria apagar (HTTP ${API_CODE})."; exit 8; }
ok "app-token é somente leitura (escrita e exclusão -> HTTP 403)."

export VAULT_TOKEN="${SAVED_ROOT}"

# ---------------------------------------------------------------------------
# 6. Sela os novos tokens no TPM (sem texto claro)
# ---------------------------------------------------------------------------
seal_token() {  # seal_token BASENAME TOKEN
  local enc="${TPM_DATA_DIR}/$1.enc" pfile="" okflag=1
  local pargs=()
  if [ -n "${PCR_POLICY}" ]; then
    pfile="$(mktemp)"
    tpm2_createpolicy --policy-pcr -l "${PCR_POLICY}" -L "${pfile}" -Q --tcti "${TCTI}" || okflag=0
    pargs=(-L "${pfile}")
  fi
  # token via stdin: nunca é gravado em disco em texto claro
  if [ "${okflag}" -eq 1 ] && printf '%s' "$2" | tpm2_create -C "${SRK_HANDLE}" "${pargs[@]}" \
       -u "${enc}.pub" -r "${enc}.priv" -i - -Q --tcti "${TCTI}" 2>/dev/null; then
    printf 'TPM_SEALED_v2\n' > "${enc}"
  else
    okflag=0
  fi
  [ -n "${pfile}" ] && rm -f "${pfile}"
  for f in -t -s -l; do tpm2_flushcontext "${f}" --tcti "${TCTI}" >/dev/null 2>&1 || true; done
  [ "${okflag}" -eq 1 ]
}
info "selando os tokens no TPM (app_token.enc, provisioner_token.enc)…"
if seal_token app_token "${APP_TOKEN}" && seal_token provisioner_token "${PROV_TOKEN}"; then
  ok "tokens selados no TPM (recupere com get_root_token.sh, TOKEN_BASENAME=app_token | provisioner_token)."
else
  err "falha ao selar os tokens no TPM — ABORTANDO antes de revogar o root."
  err "os tokens existem no Vault, mas não foram persistidos; nada foi revogado."
  exit 9
fi

# ---------------------------------------------------------------------------
# 7. Revoga o root token
# ---------------------------------------------------------------------------
if [ "${DRY_RUN}" -eq 1 ]; then
  warn "--dry-run: NÃO vou revogar o root token. Tudo o mais foi executado."
  ok "dry-run concluído: app-token criado, validado e selado no TPM."
  exit 0
fi

info "revogando o ROOT token (revoke-self)…"
export VAULT_TOKEN="${ROOT_TOKEN}"
api POST auth/token/revoke-self "" >/dev/null || true
# revoke-self responde 204; a partir daqui o root não deve mais funcionar.

# ---------------------------------------------------------------------------
# 8. Confirma que o root deixou de funcionar
# ---------------------------------------------------------------------------
info "confirmando que o root token foi revogado…"
out="$(api GET auth/token/lookup-self)"; code
if [ "${API_CODE}" = "403" ] || [ "${API_CODE}" = "400" ]; then
  ok "root token REVOGADO com sucesso (lookup-self -> HTTP ${API_CODE})."
else
  err "root token ainda parece válido (HTTP ${API_CODE}). Verifique manualmente!"
  exit 10
fi

echo
ok "Concluído: use o token de menor privilégio ('${APP_POLICY_NAME}') no lugar do root."
info "app_token (verificador, somente leitura) e provisioner_token (enrollment) estão selados em ${TPM_DATA_DIR} (protegidos pelo TPM deste host)."
warn "guarde as unseal keys/root apenas via TPM; para novo root use 'vault operator generate-root'."
