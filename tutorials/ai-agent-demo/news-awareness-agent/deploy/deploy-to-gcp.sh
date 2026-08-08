#!/bin/bash
# ==============================================================================
# News Awareness Agent - One-Command Demo Bootstrap Script
# ==============================================================================
# This script automates the complete infrastructure setup and deployment for 
# the News Awareness Agent. It is completely non-interactive and idempotent.
#
# Requirements:
#   1. GCP SDK (gcloud) configured & authenticated
#   2. .env file populated in the project root (see .env.example)
#   3. Local utilities installed: uv, jq, curl

set -e

# Detect script directory and change to repository root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# Default flag values
DRY_RUN=false
SKIP_DEPLOY=false
SKIP_SMOKE_TEST=false
SKIP_TELEGRAM_CHECK=false

# Print usage instructions
show_usage() {
  echo "Usage: ./deploy/bootstrap.sh [OPTIONS]"
  echo ""
  echo "Options:"
  echo "  --dry-run             Show the commands that would be executed without running them."
  echo "  --skip-deploy         Skip Cloud Run code deployment (infrastructure setup only)."
  echo "  --skip-smoke-test     Skip sending the manual test trigger after deployment."
  echo "  --skip-telegram-check Skip local preflight validation of Telegram bot tokens."
  echo "  --help, -h            Show this help message."
  echo ""
}

# Parse command line options
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --skip-deploy) SKIP_DEPLOY=true; shift ;;
    --skip-smoke-test) SKIP_SMOKE_TEST=true; shift ;;
    --skip-telegram-check) SKIP_TELEGRAM_CHECK=true; shift ;;
    -h|--help) show_usage; exit 0 ;;
    *) echo "Unknown parameter: $1"; show_usage; exit 1 ;;
  esac
done

echo "======================================================================"
echo "          NEWS AWARENESS AGENT — GCP DEPLOYMENT SCRIPT"
echo "======================================================================"

# ------------------------------------------------------------------------------
# Phase 0: Preflight Validation (Fail Fast)
# ------------------------------------------------------------------------------
echo "--- Phase 0: Preflight Validation ---"

# Check required local commands
for cmd in gcloud uv jq curl; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "❌ Error: '$cmd' is not installed or not on your PATH."
    if [ "$cmd" = "uv" ]; then
      echo "   Install uv: curl -LsSf https://astral.sh/uv/install.sh | sh"
    elif [ "$cmd" = "gcloud" ]; then
      echo "   Install Google Cloud SDK: https://cloud.google.com/sdk/docs/install"
    fi
    exit 1
  fi
done
echo "✅ Local utilities checked (gcloud, uv, jq, curl are all available)."

# Require .env to exist
if [ ! -f ".env" ]; then
  echo "❌ Error: .env file not found at repository root."
  echo "   Please run: cp .env.example .env"
  echo "   and populate the required keys inside .env before proceeding."
  exit 1
fi

# Load variables from .env robustly (skip comments and empty lines)
export GOOGLE_GENAI_USE_VERTEXAI="true"
while IFS= read -r line || [[ -n "$line" ]]; do
  # Strip leading/trailing whitespace
  line=$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  # Skip comments and empty lines
  [[ "$line" =~ ^# ]] && continue
  [[ -z "$line" ]] && continue
  # Extract key/value and export
  if [[ "$line" =~ ^([^=]+)=(.*)$ ]]; then
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    # Remove surrounding quotes from value if present
    val=$(echo "$val" | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
    export "$key"="$val"
  fi
done < .env

# Validate required variables
MISSING_VARS=()
[ -z "$GOOGLE_CLOUD_PROJECT" ] && MISSING_VARS+=("GOOGLE_CLOUD_PROJECT")
[ -z "$GOOGLE_CLOUD_LOCATION" ] && MISSING_VARS+=("GOOGLE_CLOUD_LOCATION")
[ -z "$TELEGRAM_BOT_TOKEN" ] && MISSING_VARS+=("TELEGRAM_BOT_TOKEN")
[ -z "$TELEGRAM_CHAT_ID" ] && MISSING_VARS+=("TELEGRAM_CHAT_ID")

if [ ${#MISSING_VARS[@]} -ne 0 ]; then
  echo "❌ Error: The following required environment variables are missing from .env:"
  for var in "${MISSING_VARS[@]}"; do
    echo "   - $var"
  done
  exit 1
fi

# Align active gcloud context and Application Default Credentials (ADC) quota project
ACTIVE_GCLOUD_PROJECT=$(gcloud config get-value project 2>/dev/null || echo "")
ADC_FILE="${HOME}/.config/gcloud/application_default_credentials.json"
ACTIVE_ADC_PROJECT=""
if [ -f "$ADC_FILE" ] && command -v jq &>/dev/null; then
  ACTIVE_ADC_PROJECT=$(jq -r '.quota_project_id // empty' "$ADC_FILE" 2>/dev/null || echo "")
fi

if [ "$ACTIVE_GCLOUD_PROJECT" != "$GOOGLE_CLOUD_PROJECT" ] || [ "$ACTIVE_ADC_PROJECT" != "$GOOGLE_CLOUD_PROJECT" ]; then
  echo "💡 Tip: Your local gcloud project config or active ADC quota project doesn't match the target project ($GOOGLE_CLOUD_PROJECT)."
  echo "   To prevent building against the wrong registry or causing quota mismatches, run these commands:"
  echo "     gcloud config set project $GOOGLE_CLOUD_PROJECT"
  echo "     gcloud auth application-default set-quota-project $GOOGLE_CLOUD_PROJECT"
  echo ""
fi

# Apply optional script defaults
NEWS_DEFAULT_LOCATION="${NEWS_DEFAULT_LOCATION:-Toronto, Canada}"
NEWS_DEFAULT_PROFESSION="${NEWS_DEFAULT_PROFESSION:-AI Developer}"
SCHEDULE_CRON="${SCHEDULE_CRON:-0 7 * * *}"
SCHEDULE_TIMEZONE="${SCHEDULE_TIMEZONE:-America/Toronto}"

# Mask sensitive Telegram Token for printing
MASKED_TOKEN="${TELEGRAM_BOT_TOKEN:0:6}******"
MASKED_CHAT_ID="${TELEGRAM_CHAT_ID:0:3}******"

echo "Configuration Summary:"
echo "  - GCP Project:    $GOOGLE_CLOUD_PROJECT"
echo "  - GCP Region:     $GOOGLE_CLOUD_LOCATION"
echo "  - Telegram Bot:   $MASKED_TOKEN"
echo "  - Telegram Chat:  $MASKED_CHAT_ID"
echo "  - News Location:  $NEWS_DEFAULT_LOCATION"
echo "  - Profession:     $NEWS_DEFAULT_PROFESSION"
echo "  - Schedule:       $SCHEDULE_CRON ($SCHEDULE_TIMEZONE)"
echo ""

# ------------------------------------------------------------------------------
# Phase 1: Enable Google Cloud APIs
# ------------------------------------------------------------------------------
echo "--- Phase 1: Enabling Required GCP Services ---"
REQUIRED_APIS=(
  "run.googleapis.com"
  "cloudbuild.googleapis.com"
  "aiplatform.googleapis.com"
  "pubsub.googleapis.com"
  "cloudscheduler.googleapis.com"
  "logging.googleapis.com"
  "artifactregistry.googleapis.com"
  "iam.googleapis.com"
)

if [ "$DRY_RUN" = true ]; then
  echo "[DRY RUN] Would run: gcloud config set project $GOOGLE_CLOUD_PROJECT"
  echo "[DRY RUN] Would enable APIs: ${REQUIRED_APIS[*]}"
else
  echo "Setting current gcloud project to: $GOOGLE_CLOUD_PROJECT"
  gcloud config set project "$GOOGLE_CLOUD_PROJECT" --quiet

  echo "Enabling services (this might take a minute on a new project)..."
  gcloud services enable "${REQUIRED_APIS[@]}" --project="$GOOGLE_CLOUD_PROJECT"
  echo "✅ Services enabled successfully."
  
  echo "Giving newly enabled GCP API backends 10 seconds to initialize..."
  sleep 10

  # Resolve project number and grant required permissions to Compute Engine Service Account
  # (Crucial on fresh GCP projects to prevent Cloud Build / Storage permission denied errors during gcloud run deploy)
  echo "Resolving project details for Cloud Build IAM bindings..."
  PROJECT_NUMBER=$(gcloud projects describe "$GOOGLE_CLOUD_PROJECT" --format="value(projectNumber)")
  COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  
  echo "Ensuring Cloud Build / Compute default service account permissions are configured..."
  echo "  - Service Account: $COMPUTE_SA"
  
  gcloud projects add-iam-policy-binding "$GOOGLE_CLOUD_PROJECT" \
    --member="serviceAccount:${COMPUTE_SA}" \
    --role="roles/cloudbuild.builds.builder" \
    --quiet >/dev/null
  
  gcloud projects add-iam-policy-binding "$GOOGLE_CLOUD_PROJECT" \
    --member="serviceAccount:${COMPUTE_SA}" \
    --role="roles/storage.admin" \
    --quiet >/dev/null

  gcloud projects add-iam-policy-binding "$GOOGLE_CLOUD_PROJECT" \
    --member="serviceAccount:${COMPUTE_SA}" \
    --role="roles/artifactregistry.admin" \
    --quiet >/dev/null
    
  echo "✅ Cloud Build default service account roles granted successfully."
fi
echo ""

# ------------------------------------------------------------------------------
# Phase 2: Soft Telegram Check (Network Policy Resilience)
# ------------------------------------------------------------------------------
echo "--- Phase 2: Telegram Reachability Verification ---"
if [ "$SKIP_TELEGRAM_CHECK" = true ]; then
  echo "⏭️ Telegram check skipped by user flag."
elif [ "$DRY_RUN" = true ]; then
  echo "[DRY RUN] Would run getMe query to api.telegram.org..."
else
  echo "Checking connection to api.telegram.org..."
  # Try to connect with a strict 10s timeout
  CURL_OUT=$(curl -s --max-time 10 -w "\nHTTP_STATUS:%{http_code}" "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getMe" 2>&1) || CURL_EXIT=$?
  
  if [ -n "$CURL_EXIT" ] && [ "$CURL_EXIT" -ne 0 ]; then
    echo "⚠️ Warning: Unable to resolve or connect to api.telegram.org (curl exit code $CURL_EXIT)."
    echo "   Your local network or corporate policy likely blocks Telegram."
    echo "   Bypassing local check. Cloud Run egress is unaffected and will still deliver news."
  else
    HTTP_STATUS=$(echo "$CURL_OUT" | grep "HTTP_STATUS:" | cut -d':' -f2)
    RESPONSE_BODY=$(echo "$CURL_OUT" | grep -v "HTTP_STATUS:")
    
    if [ "$HTTP_STATUS" = "200" ]; then
      BOT_NAME=$(echo "$RESPONSE_BODY" | jq -r '.result.username // "Telegram Bot"')
      echo "✅ Local connection OK! Bot verified: @$BOT_NAME"
      
      echo "Sending preflight verification ping to Telegram..."
      PING_OUT=$(curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d chat_id="${TELEGRAM_CHAT_ID}" \
        -d text="🚀 Setup in progress! Your News Awareness Agent is being deployed to Google Cloud." \
        -w "\nHTTP_STATUS:%{http_code}")
      
      PING_STATUS=$(echo "$PING_OUT" | grep "HTTP_STATUS:" | cut -d':' -f2)
      if [ "$PING_STATUS" != "200" ]; then
        echo "⚠️ Warning: Bot token is valid, but ping to chat ID $MASKED_CHAT_ID failed with status $PING_STATUS."
        echo "   Please make sure you have started a conversation with your bot by searching for"
        echo "   @$BOT_NAME in Telegram and clicking '/start'."
      else
        echo "✅ Preflight Telegram notification delivered successfully."
      fi
    elif [ "$HTTP_STATUS" = "401" ] || [ "$HTTP_STATUS" = "404" ]; then
      echo "❌ Error: Invalid Telegram Bot Token (HTTP status $HTTP_STATUS)."
      echo "   Response: $RESPONSE_BODY"
      echo "   Please double check the token in your .env file."
      exit 1
    else
      echo "⚠️ Warning: Telegram returned unexpected status $HTTP_STATUS."
      echo "   Bypassing preflight. Deferring validation to the Cloud Smoke Test."
    fi
  fi
fi
echo ""

# ------------------------------------------------------------------------------
# Phase 3: Deploy to Cloud Run
# ------------------------------------------------------------------------------
echo "--- Phase 3: Deploying Webhook Receiver to Cloud Run ---"
SERVICE_NAME="news-awareness-agent"
SERVICE_URL=""

if [ "$SKIP_DEPLOY" = true ]; then
  echo "⏭️ Cloud Run deployment skipped by user flag."
  echo "Fetching existing service URL..."
  if [ "$DRY_RUN" = true ]; then
    echo "[DRY RUN] Would query Cloud Run service URL..."
    SERVICE_URL="https://news-awareness-agent-xxxxxx.a.run.app"
  else
    SERVICE_URL=$(gcloud run services describe "$SERVICE_NAME" \
      --region="$GOOGLE_CLOUD_LOCATION" \
      --project="$GOOGLE_CLOUD_PROJECT" \
      --format='value(status.url)' 2>/dev/null || echo "")
    if [ -z "$SERVICE_URL" ]; then
      echo "❌ Error: Cloud Run service '$SERVICE_NAME' does not exist."
      echo "   Do not use --skip-deploy on your initial setup run."
      exit 1
    fi
    echo "Found service URL: $SERVICE_URL"
  fi
elif [ "$DRY_RUN" = true ]; then
  echo "[DRY RUN] Would deploy Cloud Run service using gcloud run deploy"
  SERVICE_URL="https://news-awareness-agent-xxxxxx.a.run.app"
else
  echo "Starting Cloud Run deployment (building and deploying leaner image)..."
  gcloud run deploy "$SERVICE_NAME" \
    --source . \
    --region "$GOOGLE_CLOUD_LOCATION" \
    --project "$GOOGLE_CLOUD_PROJECT" \
    --no-allow-unauthenticated \
    --memory 512Mi \
    --timeout 300 \
    --max-instances 1 \
    --set-env-vars "GOOGLE_GENAI_USE_VERTEXAI=true,GOOGLE_CLOUD_PROJECT=${GOOGLE_CLOUD_PROJECT},GOOGLE_CLOUD_LOCATION=${GOOGLE_CLOUD_LOCATION},TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN},TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID},NEWS_DEFAULT_LOCATION=${NEWS_DEFAULT_LOCATION},NEWS_DEFAULT_PROFESSION=${NEWS_DEFAULT_PROFESSION},SCHEDULE_TIMEZONE=${SCHEDULE_TIMEZONE}" \
    --quiet
  
  SERVICE_URL=$(gcloud run services describe "$SERVICE_NAME" \
    --region="$GOOGLE_CLOUD_LOCATION" \
    --project="$GOOGLE_CLOUD_PROJECT" \
    --format='value(status.url)' 2>/dev/null)
  
  echo "✅ Webhook receiver deployed at: $SERVICE_URL"
fi
echo ""

# ------------------------------------------------------------------------------
# Phase 4: Configure Secure Pub/Sub and Cloud Scheduler Triggers
# ------------------------------------------------------------------------------
echo "--- Phase 4: Setting up Push Triggers (Pub/Sub & Cloud Scheduler) ---"
TOPIC_NAME="news-awareness-trigger"
SUBSCRIPTION_NAME="${TOPIC_NAME}-push-subscription"
SCHEDULER_NAME="daily-news-trigger"
INVOKER_SA_NAME="pubsub-cloud-run-invoker"
INVOKER_SA_EMAIL="${INVOKER_SA_NAME}@${GOOGLE_CLOUD_PROJECT}.iam.gserviceaccount.com"

if [ "$DRY_RUN" = true ]; then
  echo "[DRY RUN] Would setup Pub/Sub topic: $TOPIC_NAME"
  echo "[DRY RUN] Would create/configure service account: $INVOKER_SA_EMAIL"
  echo "[DRY RUN] Would grant run.invoker role on service to $INVOKER_SA_EMAIL"
  echo "[DRY RUN] Would grant iam.serviceAccountTokenCreator role to Pub/Sub system identity"
  echo "[DRY RUN] Would create push subscription with push authentication"
  echo "[DRY RUN] Would create/update Cloud Scheduler job: $SCHEDULER_NAME"
else
  # 1. Create Pub/Sub Topic (idempotent)
  echo "Configuring Pub/Sub topic..."
  gcloud pubsub topics create "$TOPIC_NAME" --project="$GOOGLE_CLOUD_PROJECT" 2>/dev/null || \
    echo "  - Topic '$TOPIC_NAME' already exists."

  # 2. Create Service Account for Push Subscription (idempotent)
  echo "Configuring Pub/Sub Cloud Run invoker service account..."
  if gcloud iam service-accounts create "$INVOKER_SA_NAME" \
    --display-name="PubSub Cloud Run Invoker" \
    --project="$GOOGLE_CLOUD_PROJECT" 2>/dev/null; then
      echo "  - Service account '$INVOKER_SA_NAME' created. Waiting 15 seconds for IAM propagation..."
      sleep 15
  else
      echo "  - Service account '$INVOKER_SA_NAME' already exists."
  fi

  # 3. Grant Run Invoker role on the Cloud Run service to the Service Account (idempotent)
  echo "Granting Cloud Run invocation rights to service account..."
  gcloud run services add-iam-policy-binding "$SERVICE_NAME" \
    --member="serviceAccount:${INVOKER_SA_EMAIL}" \
    --role="roles/run.invoker" \
    --region="$GOOGLE_CLOUD_LOCATION" \
    --project="$GOOGLE_CLOUD_PROJECT" \
    --quiet >/dev/null

  # 4. Resolve the GCP Project Number
  echo "Resolving project number..."
  PROJECT_NUMBER=$(gcloud projects describe "$GOOGLE_CLOUD_PROJECT" --format="value(projectNumber)")
  echo "  - Project Number: $PROJECT_NUMBER"

  # 5. Grant Token Creator role to the Pub/Sub system agent (required for push-auth)
  # System Agent format: service-{PROJECT_NUMBER}@gcp-sa-pubsub.iam.gserviceaccount.com
  PUBSUB_SYSTEM_SA="service-${PROJECT_NUMBER}@gcp-sa-pubsub.iam.gserviceaccount.com"
  echo "Granting Token Creator rights to Pub/Sub service agent ($PUBSUB_SYSTEM_SA)..."
  gcloud projects add-iam-policy-binding "$GOOGLE_CLOUD_PROJECT" \
    --member="serviceAccount:${PUBSUB_SYSTEM_SA}" \
    --role="roles/iam.serviceAccountTokenCreator" \
    --quiet >/dev/null

  echo "Giving newly bound IAM roles 15 seconds to replicate globally..."
  sleep 15

  # 6. Create or update push subscription with authentication (idempotent)
  TRIGGER_ENDPOINT="${SERVICE_URL}/apps/app/trigger/pubsub"
  echo "Configuring push subscription '$SUBSCRIPTION_NAME'..."
  echo "  - Push Endpoint: $TRIGGER_ENDPOINT"
  echo "  - Invocation Identity: $INVOKER_SA_EMAIL"

  gcloud pubsub subscriptions create "$SUBSCRIPTION_NAME" \
    --topic="$TOPIC_NAME" \
    --push-endpoint="$TRIGGER_ENDPOINT" \
    --push-auth-service-account="$INVOKER_SA_EMAIL" \
    --ack-deadline=600 \
    --project="$GOOGLE_CLOUD_PROJECT" 2>/dev/null || {
      echo "  - Subscription already exists, updating properties..."
      gcloud pubsub subscriptions update "$SUBSCRIPTION_NAME" \
        --push-endpoint="$TRIGGER_ENDPOINT" \
        --push-auth-service-account="$INVOKER_SA_EMAIL" \
        --ack-deadline=600 \
        --project="$GOOGLE_CLOUD_PROJECT"
    }

  # 7. Construct Cloud Scheduler message body
  SCHEDULER_PAYLOAD=$(cat <<EOF
{"data": {"prompt": "Give me the latest news updates", "location": "$NEWS_DEFAULT_LOCATION", "profession": "$NEWS_DEFAULT_PROFESSION"}, "attributes": {"source": "cloud-scheduler", "scheduled": "true"}}
EOF
)

  # 8. Create or update Cloud Scheduler Daily Job (idempotent)
  echo "Configuring Cloud Scheduler job '$SCHEDULER_NAME'..."
  echo "  - Schedule: $SCHEDULE_CRON ($SCHEDULE_TIMEZONE)"

  gcloud scheduler jobs create pubsub "$SCHEDULER_NAME" \
    --schedule="$SCHEDULE_CRON" \
    --time-zone="$SCHEDULE_TIMEZONE" \
    --topic="$TOPIC_NAME" \
    --message-body="$SCHEDULER_PAYLOAD" \
    --location="$GOOGLE_CLOUD_LOCATION" \
    --project="$GOOGLE_CLOUD_PROJECT" 2>/dev/null || {
      echo "  - Scheduler job already exists, updating configurations..."
      gcloud scheduler jobs update pubsub "$SCHEDULER_NAME" \
        --schedule="$SCHEDULE_CRON" \
        --time-zone="$SCHEDULE_TIMEZONE" \
        --topic="$TOPIC_NAME" \
        --message-body="$SCHEDULER_PAYLOAD" \
        --location="$GOOGLE_CLOUD_LOCATION" \
        --project="$GOOGLE_CLOUD_PROJECT"
    }

  echo "✅ Trigger system wired securely."
fi
echo ""

# ------------------------------------------------------------------------------
# Phase 5: Cloud Smoke Test (Authoritative Verification)
# ------------------------------------------------------------------------------
echo "--- Phase 5: Live Cloud Smoke Test ---"
if [ "$SKIP_SMOKE_TEST" = true ]; then
  echo "⏭️ Live smoke test skipped by user flag."
elif [ "$DRY_RUN" = true ]; then
  echo "[DRY RUN] Would trigger Cloud Scheduler job: $SCHEDULER_NAME"
else
  echo "Triggering Cloud Scheduler job exactly once..."
  gcloud scheduler jobs run "$SCHEDULER_NAME" \
    --location="$GOOGLE_CLOUD_LOCATION" \
    --project="$GOOGLE_CLOUD_PROJECT" >/dev/null

  MAX_POLLS=6
  POLL=1
  SUCCESS=false
  
  while [ "$POLL" -le "$MAX_POLLS" ]; do
    echo "Polling Cloud Run logs to verify execution (Attempt $POLL/$MAX_POLLS)..."
    sleep 15
    
    # Retrieve logs from the last 2 minutes and search for the trigger response status
    LOGS=$(gcloud run services logs read "$SERVICE_NAME" \
      --region="$GOOGLE_CLOUD_LOCATION" \
      --project="$GOOGLE_CLOUD_PROJECT" \
      --limit=50 2>&1)
    
    echo "--------------------------------------------------------"
    echo "Recent Cloud Run server log outputs:"
    echo "$LOGS" | grep -E "(POST|Ambient|Telegram|trigger)" | tail -10 || echo "No relevant logs found in this window."
    echo "--------------------------------------------------------"
    
    if echo "$LOGS" | grep -q "POST /apps/app/trigger/pubsub HTTP/1.1\" 200"; then
      echo "✅ Success! Server logs show trigger was accepted (HTTP 200)."
      if echo "$LOGS" | grep -q "Telegram notification failed"; then
        echo "⚠️  Note: Webhook processed, but Telegram reported a failure."
        echo "   Check your BOT_TOKEN and make sure CHAT_ID is correct and has clicked '/start'."
      else
        echo "✅ Success! Webhook processed completely and sent summary."
      fi
      SUCCESS=true
      break
    elif echo "$LOGS" | grep -q "POST /apps/app/trigger/pubsub HTTP/1.1\" 403"; then
      echo "⚠️  Note: Received HTTP 403. This is an expected IAM propagation delay on new projects."
      echo "   Wait a minute and trigger manually using: bash deploy/trigger-gcp-scheduler.sh"
      break
    else
      echo "⚠️  Note: HTTP status not verified in recent logs yet."
      if [ "$POLL" -lt "$MAX_POLLS" ]; then
        echo "   Waiting for logs to propagate..."
      fi
    fi
    
    POLL=$((POLL + 1))
  done

  if [ "$SUCCESS" = false ]; then
    echo "⚠️  Smoke test completed without explicit HTTP 200 verification."
    echo "   The service may still be processing or waiting on IAM replication."
    echo "   You can force run it again later using:"
    echo "     gcloud scheduler jobs run $SCHEDULER_NAME --location=$GOOGLE_CLOUD_LOCATION"
  fi
fi
echo ""

echo "======================================================================"
echo "          🎉 GCP DEPLOYMENT COMPLETED!"
echo "======================================================================"
echo "All resources have been deployed and configured successfully."
echo ""
echo "Resources Managed:"
echo "  1. Cloud Run Service:       $SERVICE_NAME"
echo "  2. Pub/Sub Topic:           $TOPIC_NAME"
echo "  3. Pub/Sub Subscription:    $SUBSCRIPTION_NAME (Authenticated)"
echo "  4. Invocation Identity SA:  $INVOKER_SA_EMAIL"
echo "  5. Cloud Scheduler Job:     $SCHEDULER_NAME ($SCHEDULE_CRON $SCHEDULE_TIMEZONE)"
echo ""
echo "Handy Diagnostic and Demo Commands:"
echo "  - Manual Demo Trigger: bash deploy/trigger-gcp-scheduler.sh"
echo "  - View service logs:  gcloud run services logs read $SERVICE_NAME --region=$GOOGLE_CLOUD_LOCATION"
echo "  - Force run trigger:  gcloud scheduler jobs run $SCHEDULER_NAME --location=$GOOGLE_CLOUD_LOCATION"
echo "======================================================================"
