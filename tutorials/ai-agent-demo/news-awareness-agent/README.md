# News Awareness Agent

An ambient, event-initiated news agent built with Google Agent Development Kit (ADK). Cloud Scheduler publishes an event, Pub/Sub invokes an authenticated Cloud Run service, Gemini researches current news with Google Search, and application callbacks attempt to deliver a personalized briefing to Telegram.

```text
Cloud Scheduler → Pub/Sub → Authenticated Cloud Run → ADK agent → Google Search → Telegram
```

![News Awareness Agent architecture](docs/diagrams/architecture-simple.svg)


## How it works

The FastAPI entry point enables ADK's Pub/Sub trigger source. ADK owns the trigger route, event normalization, per-event session creation, agent execution, concurrency control, and transient-error retries. The application owns personalization state, the agent instruction, Google Search registration, final-response selection, and the Telegram delivery attempt.

Telegram is deliberately not exposed as a model-callable tool. Gemini decides how to research and write the briefing; ordinary application code decides whether and how to send the completed response.

## Project structure

```text
news-awareness-agent/
├── app/
│   ├── agent.py                  # Agent, instruction, and callbacks
│   ├── fast_api_app.py           # ADK FastAPI entry point and Pub/Sub trigger
│   └── tools/telegram.py         # Telegram delivery helper
├── deploy/
│   ├── deploy-to-gcp.sh          # Google Cloud deployment and IAM setup
│   ├── trigger-local-agent.sh    # Local Pub/Sub trigger simulation
│   └── trigger-gcp-scheduler.sh  # Manual scheduled trigger and log polling
├── docs/
│   ├── ARCHITECTURE.md           # Detailed technical reference
│   └── diagrams/                 # Architecture diagrams
├── tests/
├── .env.example
├── Dockerfile
└── pyproject.toml
```

## Prerequisites

- Bash on macOS, Linux, WSL2, or Git Bash.
- `gcloud`, `uv`, `jq`, and `curl` on the `PATH`.
- A Google Cloud project with billing enabled.
- Permissions to configure Cloud Run, Cloud Build, Artifact Registry, Pub/Sub, Cloud Scheduler, service accounts, IAM, and Vertex AI.
- A Telegram bot token from [`@BotFather`](https://t.me/BotFather).
- A Telegram chat ID for a conversation with the bot.

To obtain the chat ID using the official Bot API:

1. Send the bot a direct message such as `/start`.
2. Open `https://api.telegram.org/bot<YOUR_BOT_TOKEN>/getUpdates` privately.
3. Read the numeric `message.chat.id` from the returned update.

Do not expose the bot token in shared screenshots, logs, or committed files. See the official [`getUpdates` documentation](https://core.telegram.org/bots/api#getupdates) for the response format.

## Deploy to Google Cloud

### 1. Create the environment file

```bash
cp .env.example .env
```

Populate the Google Cloud, Telegram, personalization, and schedule values.

### 2. Deploy

```bash
bash deploy/deploy-to-gcp.sh
```

The deployment script enables the required services, deploys Cloud Run with authentication required, creates the Pub/Sub topic and push subscription, grants a dedicated service account permission to invoke Cloud Run, and configures the Cloud Scheduler job.

The service uses IAM authentication, but the script does not configure restricted Cloud Run ingress. Authentication and network ingress are separate controls.

## Trigger the deployed workflow

Use the helper script to trigger the scheduled workflow and poll Cloud Run logs:

```bash
bash deploy/trigger-gcp-scheduler.sh
```

Alternatively, trigger Cloud Scheduler directly:

```bash
gcloud scheduler jobs run daily-news-trigger \
  --location=us-central1
```

View Cloud Run logs with:

```bash
gcloud run services logs read news-awareness-agent \
  --region=us-central1
```

## Local development

### Install dependencies

```bash
uv sync
```

### Start the ADK FastAPI application

```bash
export $(grep -v '^#' .env | xargs)
uv run uvicorn app.fast_api_app:app --host 0.0.0.0 --port 8080
```

### Simulate a Pub/Sub trigger

In a second terminal:

```bash
bash deploy/trigger-local-agent.sh
```

The script sends a Pub/Sub-style envelope to:

```text
http://localhost:8080/apps/app/trigger/pubsub
```

### Run tests

```bash
uv run pytest tests/unit tests/integration
```

