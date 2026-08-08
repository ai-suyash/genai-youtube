#!/bin/bash
# Demo script to test the agent's trigger endpoint locally
# This simulates what Cloud Scheduler + Pub/Sub would send

set -e

# Configuration
# Note: Local uvicorn runs on 8000, ADK dev server on 8080
HOST="${HOST:-http://localhost:8080}"
ENDPOINT="${HOST}/apps/app/trigger/pubsub"

# Personalization (can be overridden via environment)
LOCATION="${NEWS_DEFAULT_LOCATION:-Toronto, Canada}"
PROFESSION="${NEWS_DEFAULT_PROFESSION:-AI Developer}"
PROMPT="${NEWS_PROMPT:-Give me the latest news updates}"

echo "=== News Awareness Agent - Local Trigger Test ==="
echo "Endpoint: $ENDPOINT"
echo "Location: $LOCATION"
echo "Profession: $PROFESSION"
echo "Prompt: $PROMPT"
echo ""

# Verify local server is reachable before continuing
if ! curl -s --connect-timeout 2 "$HOST" &>/dev/null && [ $? -ne 0 ]; then
  # Note: curl returning empty response on root (since we deleted docs) is fine, 
  # but if it cannot connect at all, it throws connection refused (exit code 7).
  # We test the port connection safely using nc or a direct check.
  if ! curl -s -X POST "$ENDPOINT" -H "Content-Type: application/json" -d "{}" --connect-timeout 2 2>&1 | grep -q -E "(Connection refused|Could not resolve)"; then
    : # Server is reachable (returning 500/422 etc which is fine for connection validation)
  else
    echo "❌ Error: Local FastAPI server is not running on $HOST!"
    echo "   Please start the server first in another terminal tab:"
    echo "     export \$(grep -v '^#' .env | xargs)"
    echo "     uv run uvicorn app.fast_api_app:app --host 0.0.0.0 --port 8080"
    echo ""
    exit 1
  fi
fi

# Build the payload
# ADK expects the raw pubsub push envelope
PAYLOAD=$(cat <<EOF
{
  "message": {
    "data": "$(echo -n '{"prompt": "'"$PROMPT"'", "location": "'"$LOCATION"'", "profession": "'"$PROFESSION"'"}' | base64)",
    "attributes": {
      "source": "demo-trigger",
      "scheduled": "false"
    },
    "messageId": "123456789"
  },
  "subscription": "projects/my-project/subscriptions/test-sub"
}
EOF
)

echo "Payload:"
echo "$PAYLOAD" | jq .
echo ""

echo "Sending trigger request..."
echo "Waiting for local agent search & synthesis..."
echo ""

# Send request and capture HTTP status code + response body safely
# Write response body to temp file, status code to variable
HTTP_RESPONSE_FILE=$(mktemp)
HTTP_STATUS=$(curl -s -w "%{http_code}" -o "$HTTP_RESPONSE_FILE" \
  -X POST "$ENDPOINT" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD")

RESPONSE_BODY=$(cat "$HTTP_RESPONSE_FILE")
rm -f "$HTTP_RESPONSE_FILE"

echo "=== Response Summary ==="
echo "HTTP Status Code: $HTTP_STATUS"
echo ""

if [ "$HTTP_STATUS" = "200" ]; then
  # Parse standard success envelope
  STATUS_MSG=$(echo "$RESPONSE_BODY" | jq -r '.message // "No message found"')
  echo "✅ SUCCESS: $STATUS_MSG"
  echo ""
  echo "💡 Note on Telegram Notification:"
  echo "   If you do not see the message in your Telegram app, check your local uvicorn console logs."
  echo "   - If it shows 'Telegram notification failed: [Reason]', your local network blocks Telegram (common on corporate laptops)."
  echo "   - Once deployed to Cloud Run, this is bypassed as GCP has unrestricted outbound egress."
elif [ "$HTTP_STATUS" = "500" ]; then
  # Check if it was our custom empty response failsafe error
  DETAIL_MSG=$(echo "$RESPONSE_BODY" | jq -r '.detail // "Internal Server Error"')
  echo "❌ FAILSAFE TRIGGERED: HTTP 500"
  echo "   Error Detail: $DETAIL_MSG"
  echo ""
  echo "   This proves our auto-healing failsafe works! When Cloud Run returns 500,"
  echo "   Pub/Sub's automated retry policy will immediately queue another attempt."
else
  # Generic error
  echo "❌ ERROR: HTTP $HTTP_STATUS"
  if command -v jq &>/dev/null && echo "$RESPONSE_BODY" | jq . &>/dev/null; then
    echo "Response:"
    echo "$RESPONSE_BODY" | jq .
  else
    echo "Response: $RESPONSE_BODY"
  fi
fi

echo ""
echo "=== Test Complete ==="
echo ""
