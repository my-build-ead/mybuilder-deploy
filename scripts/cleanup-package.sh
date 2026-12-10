#!/usr/bin/env bash
# Limpeza SEGURA de imagens de UM pacote em UM repositório do Artifact Registry.
#
# Para os deploys que não são function gen2 (essas usam o cleanup-artifacts.sh):
# serviço/job do Cloud Run com imagem própria — mysql (mysql-release/v1-mysql),
# job do core (cloud-run/v1core), chat (cloud-run-source-deploy/my-builder-chat
# e my-builder-chat-job).
#
# Substitui o ./google.sh que vivia nesses repos. As versões antigas dele
# varriam TODOS os repositórios do projeto e apagavam imagens de outras
# functions — inclusive de deploys em andamento, que então falhavam com
# "Image ... not found" (visto em 10/12/2026 no worker do templates).
#
# Regras:
#   1. Só toca no repositório e no pacote informados (nome exato, sem substring).
#   2. Mantém as KEEP versões mais novas (padrão 3): a imagem em uso e o
#      rollback continuam existindo.
#   3. Idempotente e tolerante: pacote inexistente ou falha numa versão não
#      derruba o deploy.
#   4. DRY_RUN=1 só lista o que seria apagado.
#
# Uso: cleanup-package.sh <PROJECT_ID> <REPOSITORY> <PACKAGE> [REGION] [KEEP]
set -euo pipefail

USAGE="Uso: $0 <PROJECT_ID> <REPOSITORY> <PACKAGE> [REGION] [KEEP]"
PROJECT_ID="${1:?$USAGE}"
REPO="${2:?$USAGE}"
PACKAGE="${3:?$USAGE}"
REGION="${4:-us-central1}"
KEEP="${5:-3}"
DRY_RUN="${DRY_RUN:-0}"

case "$KEEP" in
  ''|*[!0-9]*|0) echo "KEEP inválido ('$KEEP'): use um inteiro >= 1" >&2; exit 2 ;;
esac

echo "📦 ${REGION}/${REPO}/${PACKAGE} (projeto ${PROJECT_ID}) — mantendo as ${KEEP} versões mais novas"

VERSIONS=$(gcloud artifacts versions list \
  --package="$PACKAGE" --project="$PROJECT_ID" --location="$REGION" \
  --repository="$REPO" --sort-by="~createTime" --format="value(name)" 2>/dev/null || true)

if [ -z "$VERSIONS" ]; then
  echo "  🚫 Pacote inexistente ou vazio — nada a fazer."
  exit 0
fi

TOTAL=$(printf '%s\n' "$VERSIONS" | grep -c . || true)
OLD=$(printf '%s\n' "$VERSIONS" | tail -n +$((KEEP + 1)))

if [ -z "$OLD" ]; then
  echo "  ✅ ${TOTAL} versão(ões) — nada a apagar."
  exit 0
fi

printf '%s\n' "$OLD" | while read -r VERSION; do
  [ -z "$VERSION" ] && continue
  if [ "$DRY_RUN" = "1" ]; then
    echo "  (dry-run) apagaria: $VERSION"
    continue
  fi
  echo "  🗑️  Excluindo versão antiga: $VERSION"
  # --delete-tags: imagens com tag (ex.: o sha do commit) só saem junto com a tag
  gcloud artifacts versions delete "$VERSION" \
    --package="$PACKAGE" --project="$PROJECT_ID" --location="$REGION" \
    --repository="$REPO" --delete-tags --quiet || echo "  ⚠️  Falha ao excluir $VERSION (segue o baile)"
done

echo "🎉 Limpeza concluída para '${PACKAGE}' em ${REPO} (as ${KEEP} versões mais novas foram preservadas)."
