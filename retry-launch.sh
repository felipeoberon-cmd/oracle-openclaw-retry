#!/usr/bin/env bash
# Tenta criar a VM "openclaw" (VM.Standard.A1.Flex, 1 OCPU / 6 GB, Ubuntu 24.04 aarch64)
# no Oracle Cloud Always Free. Feito para rodar no GitHub Actions (cron a cada 40 min).
#
# Variáveis esperadas (secrets do repositório):
#   OCI_USER_OCID, OCI_TENANCY_OCID, OCI_FINGERPRINT, OCI_PRIVATE_KEY
# Opcional:
#   OCI_REGION (default: sa-saopaulo-1)
#   OCI_CLI_BIN (default: oci)

set -u

TENANCY="${OCI_TENANCY_OCID:?faltando OCI_TENANCY_OCID}"
REGION="${OCI_REGION:-sa-saopaulo-1}"
OCI="${OCI_CLI_BIN:-oci}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="$DIR/launched.json"
SSH_KEY_FILE="$DIR/id_ed25519_oracle_openclaw.pub"
ERRFILE="$(mktemp)"
trap 'rm -f "$ERRFILE"' EXIT

VCN_NAME="openclaw-vcn"
IGW_NAME="openclaw-igw"
SUBNET_NAME="openclaw-subnet"
INSTANCE_NAME="openclaw"
SHAPE="VM.Standard.A1.Flex"
OCPUS=1
MEMORY_GB=6
BOOT_GB=50

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$*"; }
is_ocid() { case "${1:-}" in ocid1.*) return 0 ;; *) return 1 ;; esac; }

first_id() {
  local query="$1"; shift
  "$OCI" "$@" --query "$query" --raw-output 2>/dev/null | head -1 || true
}

if [ -f "$STATE" ]; then
  log "VM já registrada em $STATE — nada a fazer."
  exit 0
fi

if [ ! -f "$SSH_KEY_FILE" ]; then
  log "ERRO: chave pública SSH não encontrada em $SSH_KEY_FILE"
  exit 1
fi

log "=== Tentativa de criação da VM ($SHAPE ${OCPUS} OCPU / ${MEMORY_GB} GB) ==="

# ---------- 1. Rede (idempotente: cria uma vez, depois só reutiliza) ----------
VCN_ID=$(first_id 'data[0].id' network vcn list --compartment-id "$TENANCY" --display-name "$VCN_NAME")
if ! is_ocid "$VCN_ID"; then
  log "Criando VCN $VCN_NAME (10.0.0.0/16)..."
  VCN_ID=$("$OCI" network vcn create --compartment-id "$TENANCY" --cidr-blocks '["10.0.0.0/16"]' --display-name "$VCN_NAME" --wait-for-state AVAILABLE --query 'data.id' --raw-output 2>>"$ERRFILE" | head -1) || true
  if ! is_ocid "$VCN_ID"; then log "ERRO: falha ao criar VCN: $(tr '\n' ' ' < "$ERRFILE" | cut -c1-400)"; exit 1; fi
fi

IGW_ID=$(first_id 'data[0].id' network internet-gateway list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --display-name "$IGW_NAME")
if ! is_ocid "$IGW_ID"; then
  log "Criando Internet Gateway $IGW_NAME..."
  IGW_ID=$("$OCI" network internet-gateway create --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --display-name "$IGW_NAME" --is-enabled true --wait-for-state AVAILABLE --query 'data.id' --raw-output 2>>"$ERRFILE" | head -1) || true
  if ! is_ocid "$IGW_ID"; then log "ERRO: falha ao criar Internet Gateway: $(tr '\n' ' ' < "$ERRFILE" | cut -c1-400)"; exit 1; fi
fi

RT_ID=$(first_id 'data[0].id' network route-table list --compartment-id "$TENANCY" --vcn-id "$VCN_ID")
if is_ocid "$RT_ID"; then
  "$OCI" network route-table update --rt-id "$RT_ID" \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" \
    --force >/dev/null 2>>"$ERRFILE" || log "Aviso: falha ao atualizar route table (seguindo)."
fi

SL_ID=$(first_id 'data[0].id' network security-list list --compartment-id "$TENANCY" --vcn-id "$VCN_ID")
if is_ocid "$SL_ID"; then
  "$OCI" network security-list update --security-list-id "$SL_ID" \
    --ingress-security-rules '[{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":22,"max":22}}}]' \
    --force >/dev/null 2>>"$ERRFILE" || log "Aviso: falha ao atualizar security list (seguindo)."
fi

SUBNET_ID=$(first_id 'data[0].id' network subnet list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --display-name "$SUBNET_NAME")
if ! is_ocid "$SUBNET_ID"; then
  log "Criando subnet $SUBNET_NAME (10.0.0.0/24)..."
  SUBNET_ID=$("$OCI" network subnet create --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --cidr-block "10.0.0.0/24" --display-name "$SUBNET_NAME" --route-table-id "$RT_ID" --security-list-ids "[\"$SL_ID\"]" --wait-for-state AVAILABLE --query 'data.id' --raw-output 2>>"$ERRFILE" | head -1) || true
  if ! is_ocid "$SUBNET_ID"; then log "ERRO: falha ao criar subnet: $(tr '\n' ' ' < "$ERRFILE" | cut -c1-400)"; exit 1; fi
fi

# ---------- 2. Availability domain e imagem Ubuntu 24.04 aarch64 ----------
AD=$(first_id 'data[0].name' iam availability-domain list --compartment-id "$TENANCY")
if [ -z "$AD" ]; then
  log "ERRO: não foi possível obter o availability domain (credenciais inválidas?)."
  exit 1
fi

IMG_ID=$(first_id 'data[0].id' compute image list --compartment-id "$TENANCY" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC)
if ! is_ocid "$IMG_ID"; then
  log "ERRO: imagem Ubuntu 24.04 compatível com $SHAPE não encontrada."
  exit 1
fi

# ---------- 3. Tentativa de criação da instância ----------
OUT=$("$OCI" compute instance launch \
  --compartment-id "$TENANCY" \
  --availability-domain "$AD" \
  --display-name "$INSTANCE_NAME" \
  --shape "$SHAPE" \
  --shape-config "{\"ocpus\":${OCPUS},\"memoryInGBs\":${MEMORY_GB}}" \
  --image-id "$IMG_ID" \
  --subnet-id "$SUBNET_ID" \
  --assign-public-ip true \
  --ssh-authorized-keys-file "$SSH_KEY_FILE" \
  --boot-volume-size-in-gbs "$BOOT_GB" \
  --wait-for-state RUNNING \
  --wait-interval-seconds 10 \
  --max-wait-seconds 600 2>"$ERRFILE")
RC=$?

if [ "$RC" -ne 0 ]; then
  if grep -qiE "out of (host )?capacity|capacity" "$ERRFILE"; then
    log "Sem capacidade para $SHAPE agora. Nova tentativa no próximo agendamento (~40 min)."
    exit 0
  elif grep -qiE "TooManyRequests|Too many requests|timed out|timeout|ConnectionError|Max retries|ServiceUnavailable" "$ERRFILE"; then
    log "Resposta transitória da API ($(grep -oE '"message": "[^"]*"' "$ERRFILE" | head -1 | cut -c1-160)). Nova tentativa em ~40 min."
    exit 0
  else
    log "ERRO: $(tr '\n' ' ' < "$ERRFILE" | cut -c1-600)"
    exit 1
  fi
fi

# ---------- 4. Sucesso ----------
IID=$(printf '%s' "$OUT" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["id"])' 2>/dev/null || true)
PUBIP=""
if is_ocid "$IID"; then
  for _ in 1 2 3 4 5 6; do
    VNIC_ID=$(first_id 'data[0].id' compute instance list-vnics --instance-id "$IID")
    if is_ocid "$VNIC_ID"; then
      CAND=$(first_id 'data.public-ip' network vnic get --vnic-id "$VNIC_ID")
      if [ -n "$CAND" ] && [ "$CAND" != "null" ]; then
        PUBIP="$CAND"
        break
      fi
    fi
    sleep 5
  done
fi

python3 - "$STATE" "$IID" "$PUBIP" "$INSTANCE_NAME" "$SHAPE" "$AD" <<'PY'
import json, sys, time
state, iid, ip, name, shape, ad = sys.argv[1:7]
json.dump({
    "instanceId": iid,
    "publicIp": ip,
    "displayName": name,
    "shape": shape,
    "availabilityDomain": ad,
    "launchedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}, open(state, "w"), indent=2, ensure_ascii=False)
PY

log "SUCESSO! Instância criada: $IID | IP público: ${PUBIP:-desconhecido}"
exit 0
