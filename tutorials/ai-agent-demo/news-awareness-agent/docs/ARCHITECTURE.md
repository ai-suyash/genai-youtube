# News Awareness Agent — Architecture Reference

This document describes the implementation currently present in the repository and separates application behavior from behavior provided by Google Agent Development Kit (ADK) and Google Cloud.

## Contents

1. [Ambient-agent concept](#1-ambient-agent-concept)
2. [End-to-end architecture](#2-end-to-end-architecture)
3. [Responsibility boundaries](#3-responsibility-boundaries)
4. [Trigger lifecycle](#4-trigger-lifecycle)
5. [Event and state data](#5-event-and-state-data)
6. [Agent design](#6-agent-design)
7. [Telegram delivery](#7-telegram-delivery)
8. [Security and deployment topology](#8-security-and-deployment-topology)
9. [Codebase map](#9-codebase-map)


## 1. Ambient-agent concept

A reactive agent starts after a person sends a prompt. An ambient agent starts in response to an event and can deliver its result without an interactive chat session.

In this project, a schedule creates the event. Pub/Sub transports it to Cloud Run, ADK starts the agent, Gemini researches current news with Google Search, and an application callback attempts delivery through the Telegram Bot API.

![Reactive and ambient agents](diagrams/reactive-vs-ambient.svg)

The same pattern can support scheduled compliance checks, release-readiness reports, account monitoring, operational summaries, or event-initiated alerts.

## 2. End-to-end architecture

![End-to-end architecture](diagrams/architecture-simple.svg)

1. **Cloud Scheduler** publishes a configured message on a cron schedule.
2. **Pub/Sub** sends an authenticated push request to the Cloud Run service.
3. **ADK's FastAPI application** exposes `/apps/app/trigger/pubsub`, normalizes the event, and starts the agent.
4. **`before_agent_callback`** stores personalization values and the current date in session state.
5. **Gemini 2.5 Flash** follows the instruction and uses the registered Google Search tool.
6. **`after_agent_callback`** locates the final model response and calls the Telegram helper.
7. **The Telegram helper** splits the response on newline boundaries where possible and sends each chunk.

The repository runs an ADK agent process on Cloud Run. It does not deploy the agent to a separate managed agent-hosting runtime.

## 3. Responsibility boundaries

![Responsibility boundaries](diagrams/responsibility-boundaries.svg)

### Google Cloud infrastructure

- Schedules and transports the event.
- Authenticates the Pub/Sub push request.
- Hosts the service and records platform logs.

### ADK framework

With `trigger_sources=["pubsub"]`, ADK:

- Exposes `/apps/app/trigger/pubsub`.
- Parses the Pub/Sub push request and decodes its data.
- Normalizes the event to `data` and `attributes`.
- Creates a new session for each event.
- Runs the agent and waits for it to finish before responding.
- Limits concurrent invocations.
- Retries documented transient errors with exponential backoff and jitter.


### Application code

- Chooses which decoded event values become agent state.
- Provides the instruction and output contract.
- Registers Google Search as the only model-callable tool.
- Selects a final model response after the agent run.
- Decides whether to attempt Telegram delivery.

Telegram is an application integration, not a model-callable tool. The model controls research and writing; application callbacks control context and the delivery attempt.

## 4. Trigger lifecycle

![Execution lifecycle](diagrams/architecture-sequence.svg)

### 1. Scheduler publishes the event

The deployment script builds a message like this from environment configuration:

```json
{
  "data": {
    "prompt": "Give me the latest news updates",
    "location": "Toronto",
    "profession": "AI Engineer"
  },
  "attributes": {
    "source": "cloud-scheduler",
    "scheduled": "true"
  }
}
```

The configured `NEWS_DEFAULT_LOCATION` and `NEWS_DEFAULT_PROFESSION` values supply the personalization fields.

### 2. Pub/Sub invokes Cloud Run

The push subscription targets:

```text
https://<cloud-run-service>/apps/app/trigger/pubsub
```

It uses `pubsub-cloud-run-invoker@<project>.iam.gserviceaccount.com`, which receives `roles/run.invoker` on the Cloud Run service. Pub/Sub includes an identity token in the push request.

### 3. ADK normalizes the event

The FastAPI entry point contains no custom webhook route:

```python
app = get_fast_api_app(
    agents_dir=AGENT_DIR,
    web=False,
    trigger_sources=["pubsub"],
)
```

ADK parses the Pub/Sub envelope, decodes Base64 message data, creates an event-specific session, and passes a normalized event to the agent as a user message.

### 4. The before-agent callback sets state

`before_agent_callback` reads the event text from `callback_context.user_content`. When the parsed object contains `data` or `attributes`, it sets:

```python
callback_context.state["is_ambient_mode"] = True
callback_context.state["location"] = location
callback_context.state["profession"] = profession
```

It also sets a formatted current date. For example:

```python
callback_context.state["current_date"] = "Sunday, August 02, 2026"
```

The date is generated at runtime using `SCHEDULE_TIMEZONE`, which defaults to `America/Toronto`. The callback returns `None`, allowing the agent to continue.

### 5. The model researches and writes

The instruction receives `{location}`, `{profession}`, and `{current_date}` from state. Gemini decides which searches to perform through the registered Google Search tool, then writes the briefing according to the instruction.

### 6. The after-agent callback attempts delivery

`after_agent_callback` acts only on events marked as ambient mode. It does not send when:

- `is_ambient_mode` is false.
- Telegram credentials are absent.
- The session has no events.
- No model text is found.

It walks the session events in reverse and passes the first text part from the latest model response to `send_to_telegram(...)`.

### 7. ADK returns the trigger response

ADK trigger processing is synchronous: the endpoint waits for the agent and its callbacks to complete before returning.

- `200` means ADK processed the event successfully, so Pub/Sub acknowledges it.
- `400` means the request was invalid, such as malformed Base64, and Pub/Sub does not retry it.
- `500` means processing failed, so Pub/Sub can redeliver according to its retry policy.

ADK first retries supported transient errors, such as resource-exhaustion responses, with exponential backoff and jitter. If those retries are exhausted, it returns `500`. Each Pub/Sub redelivery creates a new session.

This application's Telegram helper returns an error dictionary instead of raising it through the agent run, and the callback only logs that error. A `200` response therefore does not prove that Telegram accepted every message.

### Session lifecycle

Trigger endpoints create one session per event through the configured ADK `SessionService`. With the default `InMemorySessionService`, those sessions are ephemeral and discarded after processing. A persistent session service would store them, but this repository does not configure one.

## 5. Event and state data

### Pub/Sub push envelope

The local trigger sends a Pub/Sub-style envelope:

```json
{
  "message": {
    "data": "<base64-encoded JSON>",
    "attributes": {
      "source": "demo-trigger",
      "scheduled": "false"
    },
    "messageId": "123456789"
  },
  "subscription": "projects/my-project/subscriptions/test-sub"
}
```

The decoded data contains values such as:

```json
{
  "prompt": "Give me the latest news updates",
  "location": "Toronto, Canada",
  "profession": "AI Developer"
}
```

ADK normalizes the incoming event before the callback reads it. The application uses the decoded `data` and ignores the Pub/Sub message ID.

### Session state

The application adds:

```json
{
  "is_ambient_mode": true,
  "location": "Toronto, Canada",
  "profession": "AI Developer",
  "current_date": "Sunday, August 02, 2026"
}
```

There is no message-ID cache or application-level durable deduplication.

## 6. Agent design

### Model and tool

```python
root_agent = Agent(
    name="news_awareness_agent",
    model="gemini-2.5-flash",
    tools=[google_search],
    before_agent_callback=before_agent_callback,
    after_agent_callback=after_agent_callback,
)
```

### Reasoning and application control

| Responsibility | Controlled by |
|---|---|
| Search queries and story selection | Gemini |
| Summarization and personalization | Gemini, guided by the instruction |
| Location, profession, and current date | `before_agent_callback` |
| Whether Telegram delivery is attempted | `after_agent_callback` |
| Message splitting and API requests | `send_to_telegram` |

The research instruction lists broad news categories, while its final output contract emphasizes global, local, and profession-specific sections. Because those two structures differ, the generated briefing can vary in category coverage and length.

## 7. Telegram delivery

`app/tools/telegram.py` is application integration code, not an LLM tool.

### Best-effort message splitting

Telegram limits the length of each message. The helper uses a 4,000-character working limit and splits at newline boundaries when adding another line would cross it. It does not split an individual oversized line, so such a line can still exceed Telegram's limit and fail.

### Markdown fallback

The helper first requests Markdown formatting. If Telegram specifically reports that it cannot parse the entities, the helper retries that chunk without `parse_mode` so it can be delivered as plain text.

### Result contract

Successful delivery returns:

```python
{
    "status": "success",
    "message_ids": [4821, 4822],
    "chunks_sent": 2,
}
```

An error returns:

```python
{
    "status": "error",
    "error": "...",
}
```

The callback logs an error result and continues. Telegram delivery is application-controlled, but external delivery is not guaranteed.

## 8. Security and deployment topology

![Infrastructure and security topology](diagrams/architecture-infra.svg)

### Authenticated Cloud Run invocation

The deployment uses:

```bash
--no-allow-unauthenticated
```

It also creates a dedicated invoker service account, grants it `roles/run.invoker`, and configures the Pub/Sub push subscription to use that identity.

This configuration requires authenticated invocation through IAM. It does not configure the Cloud Run `--ingress` setting, so it should not be described as network-private. Authentication determines who may invoke the service; ingress controls determine which network paths may reach it. See the official [Cloud Run security overview](https://docs.cloud.google.com/run/docs/securing/security).

### Runtime limits

```text
Cloud Run memory:        512 MiB
Cloud Run timeout:       300 seconds
Cloud Run max instances: 1
Pub/Sub ack deadline:    600 seconds
```

The ADK endpoint keeps the HTTP request open while the agent runs. The configured Cloud Run timeout is therefore the tighter application-request limit in this deployment. Actual completion time remains dependent on model, search, network, and platform conditions.

### Credentials

The deployment passes Google Cloud and Telegram values to Cloud Run as environment variables. This is appropriate for the current demo, but production deployments should review secret storage, rotation, and least-privilege requirements.

## 9. Codebase map

| File | Responsibility |
|---|---|
| `app/fast_api_app.py` | Creates the ADK FastAPI application and enables Pub/Sub triggers |
| `app/agent.py` | Defines the instruction, Google Search tool, and callbacks |
| `app/tools/telegram.py` | Splits, formats, and sends Telegram messages |
| `deploy/deploy-to-gcp.sh` | Configures Cloud Run, Pub/Sub, Scheduler, and IAM |
| `deploy/trigger-local-agent.sh` | Sends a local Pub/Sub-style envelope |
| `deploy/trigger-gcp-scheduler.sh` | Starts the deployed Scheduler job and polls logs |
| `tests/unit/test_agent.py` | Checks agent configuration, prompt markers, tools, and callbacks |
| `tests/integration/test_server_e2e.py` | Starts the server and exercises the trigger route as a smoke test |

The integration test treats a short read timeout as evidence that the server accepted the connection and began processing. It does not prove that the agent completed or that Telegram received a message.

