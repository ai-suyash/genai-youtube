"""
FastAPI Server Wrapper

This file acts as the production entrypoint for deploying the ADK agent to Cloud Run.
By using ADK's native `get_fast_api_app`, we let the framework handle:
- Exposing the `/apps/app/trigger/pubsub` endpoint
- Base64 decoding of the Pub/Sub envelope
- Concurrency control (preventing quota exhaustion)
- Auto-creating an ephemeral session UUID per event
- Retry-with-backoff for transient LLM API errors (HTTP 429)

We only need to point the app to our root directory and declare `pubsub` as a trigger source.
"""

import os
import uvicorn
from google.adk.cli.fast_api import get_fast_api_app

# Point to the repository root directory
AGENT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

app = get_fast_api_app(
    agents_dir=AGENT_DIR,
    web=False,
    trigger_sources=["pubsub"],
)

if __name__ == "__main__":
    port = int(os.environ.get("PORT", 8080))
    uvicorn.run(app, host="0.0.0.0", port=port)
