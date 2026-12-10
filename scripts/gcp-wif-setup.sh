#!/usr/bin/env bash
# Conexão GitHub Actions -> GCP SEM CHAVE (Workload Identity Federation).
#
# O que este script deixa em cada projeto (idempotente — pode rodar de novo):
#
#   1. Pool/provider OIDC do GitHub. O provider só aceita token que seja, ao
#      mesmo tempo:
#        - da org my-build-ead (pelo ID numérico, que não muda nem é reutilizável);
#        - de um dos repositórios da lista REPOS abaixo (pelo ID do repo);
#        - da branch do ambiente (dev -> projeto dev, main -> produção...).
#      Repo novo na org, fork, PR ou outra branch NÃO conseguem credencial.
#
#   2. SA `github-deploy`, a única que o GitHub pode assumir. Só tem os papéis
#      que os workflows de deploy usam de fato (levantados nos audit logs). Não
#      tem editor/owner, não cria chave de SA, não mexe em IAM e não habilita
#      API — foi exatamente isso que o invasor fez com a chave vazada em
#      10/12/2026.
#
#   3. SA de runtime das functions/jobs (compute default): papéis do Firebase
#      Admin + assinar com a própria identidade (signed URL / custom token).
#      É o que substitui o ./firebase.json: o código usa ADC (USE_ADC=true).
#
# Uso:
#   scripts/gcp-wif-setup.sh dev|qa|sandbox|main|all
#
# Para liberar um repositório novo: acrescente o ID em REPOS e rode `all`.
#   gh api repos/my-build-ead/<repo> --jq .id
set -euo pipefail

ORG_ID="109319939" # github.com/my-build-ead
POOL="github-actions"
PROVIDER="my-build-ead"
DEPLOY_SA_NAME="github-deploy"
REGION="us-central1"
# Projeto dono da VPC/subnets usadas por dev, qa e sandbox (Direct VPC egress).
VPC_HOST_NONPROD="my-builder-ead-dev"

# ID do repositório  # nome (o ID sobrevive a rename)
REPOS="
600216619   # mybuilder-mysql
680608339   # mybuilder-admin-front
680983305   # mybuilder-site-front
680984341   # mybuilder-plataforma-front
813773032   # mybuilder-typescript-v1-payments
813805068   # mybuilder-typescript-v1-atendimento
813808876   # mybuilder-typescript-v1-pedagogico
813811441   # mybuilder-typescript-v1-settings
813829141   # mybuilder-typescript-v3-peoples
852832973   # mybuilder-typescript-v1-acls
852837359   # mybuilder-typescript-v1-templates
920783898   # mybuilder-typescript-v1-eads
927219257   # mybuilder-typescript-v1-core
940774579   # mybuilder-typescript-v1-post
1028507112  # mybuilder-typescript-v1-magazines
1141612979  # mybuilder-go-v1-chat
1403820197  # mybuilder-go-v2-core
1483935709  # mybuilder-typescript-v1-mcp
"

# Papéis de projeto da SA de deploy. Cada um corresponde a um passo dos workflows.
DEPLOY_ROLES="
roles/cloudfunctions.developer            # gcloud functions deploy
roles/run.admin                           # run services/jobs update, limpar revisões, --allow-unauthenticated
roles/secretmanager.secretAccessor        # ler <ENV>_* do Secret Manager
roles/artifactregistry.repoAdmin          # docker push e limpeza de imagens antigas
roles/cloudbuild.builds.editor            # gcloud builds submit / run deploy --source
roles/cloudscheduler.admin                # header x-internal-secret nos Cloud Scheduler jobs
roles/firebasehosting.admin               # deploy dos fronts no Firebase Hosting
roles/pubsub.viewer                       # conferir o tópico do worker de relatórios
roles/serviceusage.serviceUsageConsumer   # usar as APIs do projeto (não habilita API)
roles/storage.bucketViewer                # builds submit / run deploy --source conferem o bucket de build listando os buckets (só metadados, sem ler objetos)
"

# Papéis de projeto da SA de runtime (além do que ela já tem).
RUNTIME_ROLES="
roles/firebaseauth.admin                  # usuários/tenants do Firebase Auth
roles/firebase.sdkAdminServiceAgent       # Firebase Admin SDK
"

strip() { sed -e 's/#.*//' -e 's/[[:space:]]//g' | grep -v '^$'; }

setup() {
  local BRANCH="$1" PROJECT NUMBER
  case "$BRANCH" in
    main)    PROJECT="my-builder-ead";         NUMBER="947909190591" ;;
    dev)     PROJECT="my-builder-ead-dev";     NUMBER="666677115596" ;;
    qa)      PROJECT="my-builder-ead-qa";      NUMBER="83456972549" ;;
    sandbox) PROJECT="my-builder-ead-sandbox"; NUMBER="126996306336" ;;
    *) echo "ambiente desconhecido: $BRANCH (use dev|qa|sandbox|main|all)" >&2; exit 2 ;;
  esac
  local DEPLOY_SA="${DEPLOY_SA_NAME}@${PROJECT}.iam.gserviceaccount.com"
  local RUNTIME_SA="${NUMBER}-compute@developer.gserviceaccount.com"
  local VPC_HOST="$PROJECT"
  [ "$BRANCH" != "main" ] && VPC_HOST="$VPC_HOST_NONPROD"

  echo "==================== $BRANCH -> $PROJECT ($NUMBER)"

  # --- APIs do WIF (STS troca o token do GitHub; IAM Credentials emite o da SA)
  gcloud services enable sts.googleapis.com iamcredentials.googleapis.com --project="$PROJECT" --quiet

  # --- SA de deploy
  if ! gcloud iam service-accounts describe "$DEPLOY_SA" --project="$PROJECT" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$DEPLOY_SA_NAME" --project="$PROJECT" \
      --display-name="GitHub Actions deploy (WIF, sem chave)" \
      --description="Assumida pelos workflows da org my-build-ead na branch ${BRANCH}. Nunca criar chave."
    # a SA demora alguns segundos para aceitar bindings
    for _ in 1 2 3 4 5 6; do
      gcloud iam service-accounts describe "$DEPLOY_SA" --project="$PROJECT" >/dev/null 2>&1 && break
      sleep 5
    done
  fi

  # --- Pool + provider
  if ! gcloud iam workload-identity-pools describe "$POOL" --location=global --project="$PROJECT" >/dev/null 2>&1; then
    gcloud iam workload-identity-pools create "$POOL" --location=global --project="$PROJECT" \
      --display-name="GitHub Actions"
  fi

  local IDS CONDITION MAPPING
  IDS=$(echo "$REPOS" | strip | sed "s/.*/'&'/" | paste -sd, -)
  CONDITION="assertion.repository_owner_id == '${ORG_ID}' && assertion.ref == 'refs/heads/${BRANCH}' && assertion.repository_id in [${IDS}]"
  MAPPING="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_id=assertion.repository_id,attribute.repository_owner_id=assertion.repository_owner_id,attribute.ref=assertion.ref,attribute.actor=assertion.actor,attribute.workflow_ref=assertion.job_workflow_ref"

  if gcloud iam workload-identity-pools providers describe "$PROVIDER" --location=global \
      --workload-identity-pool="$POOL" --project="$PROJECT" >/dev/null 2>&1; then
    gcloud iam workload-identity-pools providers update-oidc "$PROVIDER" --location=global \
      --workload-identity-pool="$POOL" --project="$PROJECT" \
      --attribute-mapping="$MAPPING" --attribute-condition="$CONDITION"
  else
    gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" --location=global \
      --workload-identity-pool="$POOL" --project="$PROJECT" \
      --display-name="org my-build-ead" \
      --issuer-uri="https://token.actions.githubusercontent.com" \
      --attribute-mapping="$MAPPING" --attribute-condition="$CONDITION"
  fi

  # --- Só identidades do pool vindas da org podem assumir a SA de deploy
  gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" --project="$PROJECT" \
    --role="roles/iam.workloadIdentityUser" \
    --member="principalSet://iam.googleapis.com/projects/${NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository_owner_id/${ORG_ID}" \
    --condition=None --quiet >/dev/null

  # --- Papéis de projeto da SA de deploy
  local ROLE
  for ROLE in $(echo "$DEPLOY_ROLES" | strip); do
    gcloud projects add-iam-policy-binding "$PROJECT" --member="serviceAccount:${DEPLOY_SA}" \
      --role="$ROLE" --condition=None --quiet >/dev/null
    echo "deploy  $ROLE"
  done

  # --- Deploy só pode "agir como" a SA de runtime (não como qualquer SA do projeto)
  gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" --project="$PROJECT" \
    --role="roles/iam.serviceAccountUser" --member="serviceAccount:${DEPLOY_SA}" \
    --condition=None --quiet >/dev/null
  echo "deploy  roles/iam.serviceAccountUser em $RUNTIME_SA"

  # --- Staging de build: só nos dois buckets de build, não no Storage do projeto
  local BUCKET
  for BUCKET in "${PROJECT}_cloudbuild" "run-sources-${PROJECT}-${REGION}"; do
    if gcloud storage buckets describe "gs://${BUCKET}" --project="$PROJECT" >/dev/null 2>&1; then
      gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" \
        --member="serviceAccount:${DEPLOY_SA}" --role="roles/storage.admin" --quiet >/dev/null
      echo "deploy  roles/storage.admin em gs://${BUCKET}"
    else
      echo "aviso: bucket gs://${BUCKET} não existe — binding ignorado"
    fi
  done

  # --- Usar a subnet do Direct VPC egress (projeto dono da rede)
  gcloud projects add-iam-policy-binding "$VPC_HOST" --member="serviceAccount:${DEPLOY_SA}" \
    --role="roles/compute.networkUser" --condition=None --quiet >/dev/null
  echo "deploy  roles/compute.networkUser em $VPC_HOST"

  # --- Runtime: Firebase Admin via ADC (substitui o ./firebase.json)
  for ROLE in $(echo "$RUNTIME_ROLES" | strip); do
    gcloud projects add-iam-policy-binding "$PROJECT" --member="serviceAccount:${RUNTIME_SA}" \
      --role="$ROLE" --condition=None --quiet >/dev/null
    echo "runtime $ROLE"
  done
  # assinar signed URL / custom token com a própria identidade (signBlob em si mesma)
  gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" --project="$PROJECT" \
    --role="roles/iam.serviceAccountTokenCreator" --member="serviceAccount:${RUNTIME_SA}" \
    --condition=None --quiet >/dev/null
  echo "runtime roles/iam.serviceAccountTokenCreator em si mesma"

  echo "provider: projects/${NUMBER}/locations/global/workloadIdentityPools/${POOL}/providers/${PROVIDER}"
  echo "service_account: ${DEPLOY_SA}"
}

case "${1:-}" in
  all) for B in dev qa sandbox main; do setup "$B"; done ;;
  "")  echo "uso: $0 dev|qa|sandbox|main|all" >&2; exit 2 ;;
  *)   setup "$1" ;;
esac
