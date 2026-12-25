#!/usr/bin/env bash
# -*- conf -*-
# # Vertex
#$ gcloud services enable aiplatform.googleapis.com --project=tw-therapy

# Open a Google sign-in flow saves local Application Default Credentials (ADC) to `~/.config/gcloud/application_default_credentials.json`
# so programs that use Google’s authentication libraries can authenticate

#$ gcloud auth application-default login
#$ gcloud auth application-default print-access-token # Vertex access token
#$ gcloud auth application-default revoke

# # Chat UI

# # One-time project and gcloud setup
# export PROJECT_ID="tw-chatui"
# export REGION="us-east4"

# gcloud auth login
# #     $ gcloud projects create "$PROJECT_ID" --name="tw chatui (project description)"
# gcloud config set project "$PROJECT_ID"
# gcloud config set run/region "$REGION"

# Link billing

#$ gcloud billing accounts list
#$ export BILLING_ACCOUNT="YOUR_BILLING_ACCOUNT_ID"
#$ gcloud billing projects link "$PROJECT_ID" --billing-account="$BILLING_ACCOUNT"
#$ gcloud projects describe "$PROJECT_ID"

# Choose the region

#     - us-east4	    Northern Virginia
#     - us-east1	    South Carolina
#     - us-central1	Iowa

#     $ gcloud config set run/region "$REGION"

# Enable APIs and Secret Manager

#     $ gcloud services enable run.googleapis.com secretmanager.googleapis.com

# Create Google OAuth Web application client

#     # https://console.cloud.google.com/auth/clients?project=tw-chat
#     - JS Origin https://chat.thornhillwellness.ca
#     - Redirect  https://chat.thornhillwellness.ca/login/callback

#$ gcloud secrets create chat-ui-google-secret --project tw-chatui --data-file=-       # create
#$ gcloud secrets versions add chat-ui-google-secret --project tw-chatui --data-file=- # rotate
#$ gcloud secrets delete chat-ui-google-secret --project tw-chatui
#$ gcloud secrets versions list chat-ui-openai-key --project tw-chatui --format='table(name,state,createTime)'
#$ gcloud secrets versions destroy 1 --secret=chat-ui-openai-key --project tw-chatui

#$ gcloud_put_secret "tw-chatui" "chat-ui-openai-key" "$(pass show ai/inference)"
#$ gcloud_put_secret "tw-chatui" "chat-ui-mongodb-url" "$(pass show chat-ui/mongodb_url)"
#$ gcloud_put_secret "tw-chatui" "chat-ui-openid-client-secret" "$(pass show chat-ui/openid_client_secret)"
#$ gcloud_put_secret "tw-chatui" "chat-ui-session-key" "TFI39D0fgsPgsc3+OCzQIKtmHwzrOsgvltJdlUvRhBo=" # random key generated with $(openssl rand -base64 32)
#$ gcloud secrets list --project tw-chatui --filter="name~chat-ui"
gcloud_put_secret() {
  #PROJECT_ID="$(gcloud config get-value project)"
  local PROJECT_ID="${1:-"tw-chatui"}" name="$2" value="${3-}"

  if [[ $# -lt 3 ]]; then
    if [[ -t 0 ]]; then
      echo "Paste secret for ${name}, then press Ctrl-D:" >&2
    fi
    value="$(cat)"
  fi

  if gcloud secrets describe "$name" --project "$PROJECT_ID" >/dev/null 2>&1; then
    printf '%s' "$value" | gcloud secrets versions add "$name" \
      --project "$PROJECT_ID" --data-file=-
  else
    printf '%s' "$value" | gcloud secrets create "$name" \
      --project "$PROJECT_ID" --data-file=-
  fi
}

#$ gcloud projects list --filter="projectId~^tw-"
#$ gcloud iam service-accounts list --project "$PROJECT_ID"

# # Create the dedicated service account and use its exact email
#$ gcloud iam service-accounts create chat-ui --project "tw-chatui" --display-name="chat-ui runtime"
#$ gcloud iam service-accounts describe "chat-ui@tw-chatui.iam.gserviceaccount.com"

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

: "${PROJECT_ID:=tw-chatui}"
: "${REGION:=us-east4}"
: "${SERVICE:=chat-ui}"
: "${SERVICE_ACCOUNT:=chat-ui@${PROJECT_ID}.iam.gserviceaccount.com}"
: "${ENV_FILE:=$HOME/prg/javascript/svelte/chat-ui/env.yaml}"
: "${ARTIFACT_REPO:=chat-ui}"
: "${PUBLIC_URL:=https://chat.thornhillwellness.ca}"
: "${SECRETS:=chat-ui-openai-key chat-ui-mongodb-url chat-ui-openid-client-secret chat-ui-exa-key chat-ui-session-key}"

: "${IMAGE_TAG:=latest}"
: "${IMAGE:=${REGION}-docker.pkg.dev/${PROJECT_ID}/${ARTIFACT_REPO}/chat-ui:${IMAGE_TAG}}"

usage() {
  cat <<'EOF'
Usage: scripts/gcloud-deploy.sh <command>

Commands:
  setup                Enable APIs, create the runtime service account, grant secrets access
  put-secret <name>    Read a secret from stdin and create it or add a new version
  build                Build a custom image (current checkout) and push it to Artifact Registry
  deploy               Deploy the image to Cloud Run (config-only changes do not need build)
  all                  build, then deploy
  prune-revisions      Delete all revisions except the latest and any still serving traffic
  status               Show recent logs, revisions, and healthcheck status
  help                 Show this message

Environment overrides:
  PROJECT_ID, REGION, SERVICE, SERVICE_ACCOUNT, ENV_FILE, ARTIFACT_REPO,
  PUBLIC_URL, IMAGE_TAG, IMAGE, SECRETS
EOF
}

# Add IAM secrets to service account
#$ for secret in \
#   chat-ui-openai-key \
#   chat-ui-mongodb-url \
#   chat-ui-openid-client-secret \
#   chat-ui-session-key
# do
#   gcloud secrets add-iam-policy-binding "$secret" \
#     --member="serviceAccount:chat-ui@tw-chatui.iam.gserviceaccount.com" \
#     --role="roles/secretmanager.secretAccessor"
# done
gcloud_uichat_setup() {
  gcloud services enable \
    run.googleapis.com \
    secretmanager.googleapis.com \
    artifactregistry.googleapis.com \
    cloudbuild.googleapis.com \
    --project "$PROJECT_ID"

  if ! gcloud iam service-accounts describe "$SERVICE_ACCOUNT" \
    --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud iam service-accounts create "$(basename "${SERVICE_ACCOUNT%%@*}")" \
      --project "$PROJECT_ID" \
      --display-name="chat-ui runtime"
  fi

  local secret
  for secret in $SECRETS; do
    if gcloud secrets describe "$secret" --project "$PROJECT_ID" >/dev/null 2>&1; then
      gcloud secrets add-iam-policy-binding "$secret" \
        --project "$PROJECT_ID" \
        --member="serviceAccount:${SERVICE_ACCOUNT}" \
        --role="roles/secretmanager.secretAccessor" >/dev/null
    else
      echo "Secret not found yet: ${secret} (create it, then rerun setup)" >&2
    fi
  done
}

gcloud_uichat_build() {
  if ! gcloud artifacts repositories describe "$ARTIFACT_REPO" \
    --location "$REGION" \
    --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud artifacts repositories create "$ARTIFACT_REPO" \
      --repository-format=docker \
      --location="$REGION" \
      --description="chat-ui images" \
      --project "$PROJECT_ID"
  fi

  echo "Building ${IMAGE}" >&2
  gcloud builds submit "$REPO_ROOT" \
    --tag "$IMAGE" \
    --project "$PROJECT_ID"
}

gcloud_uichat_deploy() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Missing env file: ${ENV_FILE}" >&2
    echo "Set ENV_FILE to the path of env.yaml." >&2
    return 1
  fi

  gcloud run deploy "$SERVICE" \
    --project "$PROJECT_ID" \
    --image "$IMAGE" \
    --region "$REGION" \
    --service-account "$SERVICE_ACCOUNT" \
    --allow-unauthenticated \
    --env-vars-file "$ENV_FILE" \
    --set-secrets="OPENAI_API_KEY=chat-ui-openai-key:latest,\
MONGODB_URL=chat-ui-mongodb-url:latest,\
OPENID_CLIENT_SECRET=chat-ui-openid-client-secret:latest,\
EXA_API_KEY=chat-ui-exa-key:latest,\
SESSION_OAUTH_ENCRYPTION_KEY=chat-ui-session-key:latest" \
    --cpu 1 \
    --memory 2Gi \
    --concurrency 2 \
    --min-instances 0 \
    --max-instances 2 \
    --timeout 3600 \
    --cpu-throttling
}

gcloud_uichat_prune_revisions() {
  local keep latest rev
  latest="$(gcloud run services describe "$SERVICE" \
    --region "$REGION" \
    --project "$PROJECT_ID" \
    --format='value(status.latestReadyRevisionName)')"

  if [[ -z "$latest" ]]; then
    echo "Could not determine the latest revision for ${SERVICE}." >&2
    return 1
  fi

  # Keep the latest ready revision and any revision still receiving traffic.
  keep="$(
    {
      printf '%s\n' "$latest"
      gcloud run services describe "$SERVICE" \
        --region "$REGION" \
        --project "$PROJECT_ID" \
        --format='value(status.traffic[].revisionName)'
    } | sed '/^$/d' | sort -u
  )"

  while IFS= read -r rev; do
    [[ -z "$rev" ]] && continue
    if grep -Fxq "$rev" <<<"$keep"; then
      echo "Keeping ${rev}"
    else
      echo "Deleting ${rev}"
      gcloud run revisions delete "$rev" \
        --region "$REGION" \
        --project "$PROJECT_ID" \
        --quiet
    fi
  done < <(gcloud run revisions list \
    --service "$SERVICE" \
    --region "$REGION" \
    --project "$PROJECT_ID" \
    --format='value(metadata.name)')
}

gcloud_uichat_status() {
  gcloud run services logs read "$SERVICE" \
    --region "$REGION" \
    --project "$PROJECT_ID" \
    --limit=50

  gcloud run revisions list \
    --service "$SERVICE" \
    --region "$REGION" \
    --project "$PROJECT_ID" \
    --sort-by='~creationTimestamp' \
    --limit=5

  curl -fsSI "${PUBLIC_URL}/healthcheck" | head -n 1 || true
}

command="${1:-deploy}"
shift || true

case "$command" in
  setup)
    gcloud_uichat_setup
    ;;
  put-secret)
    if [[ $# -lt 1 ]]; then
      echo "Usage: pass show <secret-name> | ./scripts/gcloud-deploy.sh put-secret <secret-name>" >&2
      exit 1
    fi
    gcloud_put_secret "$PROJECT_ID" "$1"
    ;;
  build)
    gcloud_uichat_build
    ;;
  deploy)
    gcloud_uichat_deploy
    ;;
  all)
    gcloud_uichat_build
    gcloud_uichat_deploy
    ;;
  prune-revisions)
    gcloud_uichat_prune_revisions
    ;;
  status)
    gcloud_uichat_status
    ;;
  help|-h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac

#$ gcloud logging read 'resource.type="cloud_run_revision" AND resource.labels.service_name="chat-ui" AND\
#  AND resource.labels.location="us-east4"' --project tw-chatui \
#  --limit=20 --format='table(timestamp,resource.labels.revision_name,severity,textPayload,jsonPayload.msg,jsonPayload.message)'

#$ gcloud run revisions list --service chat-ui --region us-east4 --project tw-chatui --sort-by='~creationTimestamp' --limit=5
#$ gcloud run revisions delete chat-ui-00001-22w --region us-east4 --project tw-chatui

#$ gcloud run services describe chat-ui --region us-east4 --project tw-chatui --format='value(status.traffic)'
#$ gcloud run services logs read chat-ui --region us-east4 --project tw-chatui --limit=50
#$ gcloud run services update-traffic chat-ui --region us-east4 --project tw-chatui --to-revisions=PREVIOUS_WORKING_REVISION=100

#$ curl -I https://chat-ui-424394024940.us-east4.run.app/healthcheck
#$ curl -I https://chat.thornhillwellness.ca/healthcheck

#$ dig +short [ A | AAAA | CNAME ] chat.thornhillwellness.ca
#$ gcloud beta run domain-mappings create --service chat-ui --domain chat.thornhillwellness.ca --region us-east4 --project tw-chatui
#$ gcloud beta run domain-mappings list --region us-east4 --project tw-chatui
#$ gcloud beta run domain-mappings describe --domain chat.thornhillwellness.ca --region us-east4 --project tw-chatui

#$ gcloud builds list --project tw-chatui --limit=3 --format='table(id,status,startTime,duration)'
#$ gcloud builds describe BUILD_ID --project tw-chatui --format='yaml(status,startTime,finishTime,timeout)'
#$ gcloud builds log BUILD_ID --project tw-chatui --stream
#$ gcloud builds submit . --tag "$IMAGE" --project tw-chatui --timeout=20m # optionally increase timeout
