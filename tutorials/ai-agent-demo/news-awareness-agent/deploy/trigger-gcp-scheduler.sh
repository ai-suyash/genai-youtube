#!/bin/bash
# ==============================================================================
# News Awareness Agent — Standalone Production Scheduler Trigger Script
# ==============================================================================
# This script manually triggers the production Cloud Scheduler job in GCP,
# executing the complete, end-to-end OIDC-authenticated push subscription flow.
# It dynamically polls Cloud Run logs in real-time, exiting the exact second
# the invocation completes!
#
# Usage:
#   bash deploy/trigger-gcp-scheduler.sh

set -e

# Detect script directory and change to repository root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# Load variables from .env
if [ ! -f ".env" ]; then
  echo "❌ Error: .env file not found."
  exit 1
fi

export GOOGLE_GENAI_USE_VERTEXAI="true"
while IFS= read -r line || [[ -n "$line" ]]; do
  line=$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  [[ "$line" =~ ^# ]] && continue
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ ^([^=]+)=(.*)$ ]]; then
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    val=$(echo "$val" | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
    export "$key"="$val"
  fi
done < .env

SERVICE_NAME="news-awareness-agent"
SCHEDULER_NAME="daily-news-trigger"

echo "======================================================================"
echo "          NEWS AWARENESS AGENT — PRODUCTION SCHEDULER TRIGGER"
echo "======================================================================"
echo "GCP Project:    $GOOGLE_CLOUD_PROJECT"
echo "GCP Region:     $GOOGLE_CLOUD_LOCATION"
echo "Triggering:     $SCHEDULER_NAME"
echo ""

# Record start timestamp to filter logs precisely (UTC format)
TRIGGER_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# ------------------------------------------------------------------------------
# Trigger Cloud Scheduler
# ------------------------------------------------------------------------------
echo "Invoking Cloud Scheduler job via gcloud..."
gcloud scheduler jobs run "$SCHEDULER_NAME" \
  --location "$GOOGLE_CLOUD_LOCATION" \
  --project "$GOOGLE_CLOUD_PROJECT"

echo ""
echo "🎉 Trigger request sent successfully!"
echo "Cloud Run is receiving the trigger. Polling for webhook acknowledgment..."
echo ""

# ------------------------------------------------------------------------------
# Poll Cloud Run request logs dynamically until completion
# ------------------------------------------------------------------------------
MAX_POLL_TIME=60  # Maximum seconds to poll
POLL_INTERVAL=3
ELAPSED=0
COMPLETED=false
STATUS_CODE="200"

# Visual spinner frames
SPINNER=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
SPINNER_INDEX=0

while [ "$ELAPSED" -lt "$MAX_POLL_TIME" ]; do
  # Frame animation
  FRAME="${SPINNER[SPINNER_INDEX]}"
  printf "\r[%s] Polling Cloud Run logs... [Elapsed: %02ds / %02ds]" "$FRAME" "$ELAPSED" "$MAX_POLL_TIME"
  SPINNER_INDEX=$(( (SPINNER_INDEX + 1) % ${#SPINNER[@]} ))

  # Check: Cloud Run request logs (representing the active container invocation)
  LOGS=$(gcloud logging read "resource.type=cloud_run_revision AND resource.labels.service_name=${SERVICE_NAME} AND timestamp >= \"${TRIGGER_TIME}\"" \
    --project="$GOOGLE_CLOUD_PROJECT" \
    --limit=25 --format=json 2>/dev/null || echo "[]")
  
  if [ -n "$LOGS" ] && [ "$LOGS" != "[]" ]; then
    # Parse logs for finished responses (look for status 200 or 500 in uvicorn logs or request audits)
    if echo "$LOGS" | grep -q "status\\\": 200" || echo "$LOGS" | grep -q -i "200 OK" || echo "$LOGS" | grep -q "POST /apps/app/trigger/pubsub HTTP/1.1\\\" 200"; then
      COMPLETED=true
      STATUS_CODE="200"
      break
    elif echo "$LOGS" | grep -q "status\\\": 500" || echo "$LOGS" | grep -q -i "500 Error" || echo "$LOGS" | grep -q -i "HTTPException" || echo "$LOGS" | grep -q "POST /apps/app/trigger/pubsub HTTP/1.1\\\" 500"; then
      COMPLETED=true
      STATUS_CODE="500"
      break
    elif echo "$LOGS" | grep -q "POST /apps/app/trigger/pubsub HTTP/1.1\\\" 403" || echo "$LOGS" | grep -q "status\\\": 403"; then
      # We found a 403. Let the user know, but keep polling as Pub/Sub retries are automatic
      printf "\r⚠️  [Elapsed: %02ds] Encountered temporary HTTP 403 (IAM delay). Waiting for Pub/Sub retry... " "$ELAPSED"
    fi
  fi

  sleep "$POLL_INTERVAL"
  ELAPSED=$((ELAPSED + POLL_INTERVAL))
done

if [ "$COMPLETED" = true ] && [ "$STATUS_CODE" = "200" ]; then
  # Give Telegram network delivery queue 2 seconds of padding to guarantee the notification displays on your client!
  printf "\r[%s] Polling Cloud Run logs... [Completing execution]                        " "✓"
  sleep 2
fi

printf "\r✅ Polling complete! Fetching server log traces...                                  \n\n"

# Retrieve full execution trace
FINAL_LOGS=$(gcloud run services logs read "$SERVICE_NAME" \
  --region="$GOOGLE_CLOUD_LOCATION" \
  --project="$GOOGLE_CLOUD_PROJECT" \
  --limit=40 2>&1)

echo "--------------------------------------------------------"
echo "Recent Cloud Run Server Log Outputs:"
echo "$FINAL_LOGS" | grep -E "(POST|Ambient|Telegram|trigger)" | tail -10 || echo "No relevant logs found in this window yet."
echo "--------------------------------------------------------"

if [ "$COMPLETED" = true ]; then
  if [ "$STATUS_CODE" = "200" ]; then
    echo "✅ ACCEPTED! Cloud Run received the trigger and queued the agent (HTTP 200 OK)."
    echo ""
    echo "⏳ The agent is now working in the background:"
    echo "   - Searching Google for today's news"
    echo "   - Synthesizing a personalized summary with Gemini"
    echo "   - Delivering it to Telegram (split across a few messages as it is long)"
    echo ""
    echo "⏱️  Expect your Telegram message within 1-3 minutes."
    echo "   You can safely close this terminal; delivery continues in the cloud."
    echo ""
    echo "   To watch progress, you can run:"
    echo "     gcloud run services logs read $SERVICE_NAME --region=$GOOGLE_CLOUD_LOCATION"
  elif [ "$STATUS_CODE" = "500" ]; then
    echo "❌ FAILSAFE TRIGGERED! Server returned HTTP 500 Error."
    echo "   Check your Telegram Bot conversation or logs for empty responses."
  fi
else
  echo "⚠️  Note: Polling timed out. Execution may still be finalizing. You can query logs manually with:"
  echo "     gcloud run services logs read $SERVICE_NAME --region=$GOOGLE_CLOUD_LOCATION"
fi

echo "======================================================================"
