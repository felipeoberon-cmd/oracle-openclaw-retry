# oracle-openclaw-retry

Automação no GitHub Actions para criar a VM `openclaw` no Oracle Cloud Always Free
(`VM.Standard.A1.Flex`, 1 OCPU / 6 GB, Ubuntu 24.04 aarch64, região `sa-saopaulo-1`).

A cada **40 minutos** (`cron: "*/40 * * * *"`) o workflow tenta lançar a instância.
Enquanto a Oracle responder *"Out of host capacity"* (ou erro transitório), ele apenas
sai com sucesso e tenta de novo no próximo horário. Quando a VM nasce, o workflow:

1. grava `launched.json` (instance OCID + IP público) e faz commit;
2. abre uma **Issue** avisando (o GitHub manda e-mail para o dono);
3. para — nas execuções seguintes, vê o `launched.json` e não tenta mais.

## Configuração

Secrets do repositório (Settings → Secrets and variables → Actions):

| Secret | Descrição |
|---|---|
| `OCI_USER_OCID` | OCID do usuário (`ocid1.user.oc1..`) |
| `OCI_TENANCY_OCID` | OCID da tenancy (`ocid1.tenancy.oc1..`) |
| `OCI_FINGERPRINT` | Fingerprint da chave de API da Oracle |
| `OCI_PRIVATE_KEY` | Conteúdo completo do arquivo `oci_api_key.pem` |

Não é necessário secret de SSH: a chave pública `id_ed25519_oracle_openclaw.pub`
(par da chave privada que fica no Mac) já está no repositório.

## Execução manual

Actions → **Oracle VM retry** → **Run workflow**.

## Por que repositório público?

São ~36 execuções/dia, ~1,5–2 min cada (a API da Oracle leva ~100 s para responder).
Em repositório privado isso estouraria o limite gratuito de 2.000 min/mês do Actions.
Em repositório público o Actions é ilimitado; os secrets ficam criptografados e
mascarados nos logs — nenhuma credencial aparece no código.
