"""
News Awareness Agent - An ADK agent that searches and summarizes current news.

This agent operates exclusively in an ambient mode: Triggered by Cloud Scheduler 
via Pub/Sub, it searches for news and sends the summary to Telegram.

Architecture:
- google_search: The only tool (non-deterministic - agent decides what to search)
- before_agent_callback: Parses trigger events from Pub/Sub and injects temporal context (deterministic)
- after_agent_callback: Sends generated summary to Telegram (deterministic)

Configuration (Environment Variables):
- NEWS_DEFAULT_LOCATION: Default location for scheduled news (e.g., "Toronto, Canada")
- NEWS_DEFAULT_PROFESSION: Default profession for tailored insights (e.g., "AI Developer")
- TELEGRAM_BOT_TOKEN: Telegram bot token for notifications
- TELEGRAM_CHAT_ID: Telegram chat ID for notifications
- SCHEDULE_TIMEZONE: Timezone for temporal grounding (e.g., "America/Toronto")
"""

import json
import os
from datetime import datetime
from typing import Optional
from zoneinfo import ZoneInfo

from google.adk.agents import Agent
from google.adk.agents.callback_context import CallbackContext
from google.adk.tools import google_search
from google.genai import types

from app.tools.telegram import send_to_telegram

# Default configuration from environment variables
DEFAULT_LOCATION = os.getenv("NEWS_DEFAULT_LOCATION", "Toronto, Canada")
DEFAULT_PROFESSION = os.getenv("NEWS_DEFAULT_PROFESSION", "AI Developer")


def before_agent_callback(
    callback_context: CallbackContext,
) -> Optional[types.Content]:
    """
    Pre-process incoming Pub/Sub trigger messages before the agent sees them.

    This callback:
    1. Safely extracts the message text if present
    2. If it's a Pub/Sub envelope, extracts location and profession from the payload
    3. Injects the CURRENT DATE into state for native temporal grounding

    NOTE: Returning Content from before_agent_callback SKIPS the agent.
    We only use this callback to set state flags.

    Args:
        callback_context: Contains the invocation context and state.

    Returns:
        None to allow agent to proceed normally.
    """
    # 1. Safely extract message text (may be None)
    message_text = None
    user_message = getattr(callback_context, "user_content", None)
    
    if user_message and user_message.parts:
        first_part = user_message.parts[0]
        if hasattr(first_part, "text") and first_part.text:
            message_text = first_part.text.strip()

    # 2. Parse Pub/Sub envelope into state (if present)
    if message_text and message_text.startswith("{"):
        try:
            event = json.loads(message_text)
            if isinstance(event, dict) and ("data" in event or "attributes" in event):
                # Mark this as an ambient mode invocation in state
                callback_context.state["is_ambient_mode"] = True

                # Extract data from the trigger payload
                data = event.get("data", {})
                if isinstance(data, str):
                    # Data might be a JSON string, try to parse it
                    try:
                        data = json.loads(data)
                    except json.JSONDecodeError:
                        data = {"prompt": data}

                # Extract and store parameters in state
                location = data.get("location", DEFAULT_LOCATION)
                profession = data.get("profession", DEFAULT_PROFESSION)
                
                callback_context.state["location"] = location
                callback_context.state["profession"] = profession

                # Log the configuration being used
                print(f"[Ambient Mode] Location: {location}, Profession: {profession}")

        except json.JSONDecodeError:
            pass

    # 3. Always inject current date (native temporal grounding)
    if "current_date" not in callback_context.state:
        timezone_str = os.environ.get("SCHEDULE_TIMEZONE", "America/Toronto")
        callback_context.state["current_date"] = datetime.now(ZoneInfo(timezone_str)).strftime("%A, %B %d, %Y")

    # Always return None to let the agent process normally
    return None


def after_agent_callback(callback_context: CallbackContext) -> Optional[types.Content]:
    """
    Post-process agent responses.

    This callback:
    1. Extracts the agent's final response from the session history
    2. Sends it to Telegram

    Args:
        callback_context: Contains the invocation context and state.

    Returns:
        None (we don't modify the response, just send to Telegram).
    """
    # Check if this was an ambient mode invocation
    is_ambient_mode = callback_context.state.get("is_ambient_mode", False)

    if not is_ambient_mode:
        return None

    # Only send to Telegram if credentials are configured
    if not os.getenv("TELEGRAM_BOT_TOKEN") or not os.getenv("TELEGRAM_CHAT_ID"):
        return None

    # Get the agent's response from the session events
    # The most recent model response should be the news summary
    session = callback_context.session
    if not session or not session.events:
        return None

    # Find the last model response
    for event in reversed(session.events):
        if (
            hasattr(event, "content")
            and event.content
            and event.content.role == "model"
        ):
            if event.content.parts:
                for part in event.content.parts:
                    if hasattr(part, "text") and part.text:
                        # Send to Telegram
                        result = send_to_telegram(part.text)
                        if result.get("status") == "error":
                            # Log the error but don't fail the agent
                            print(f"Telegram notification failed: {result.get('error')}")
                        break
            break

    return None


INSTRUCTION = """
<OBJECTIVE_AND_PERSONA>
You are an ambient awareness assistant that operates primarily on scheduled triggers.
Your job is to fetch the latest, most relevant news for a user based on their location,
profession, and the CURRENT DATE, and deliver it as a highly curated summary.
</OBJECTIVE_AND_PERSONA>

<INSTRUCTIONS>
## Ambient Mode (Scheduled Trigger)
You are running as a scheduled background agent. 
The user's location is: '{location}'.
The user's profession is: '{profession}'.

1. **Identify the Temporal Context**: The CURRENT DATE is '{current_date}'.
2. **Execute Searches**: Use the `google_search` tool to fetch current information. YOU MUST include '{current_date}' in your search queries to ensure you are fetching news for today, not generic historical information.
3. **Filter and Select**: Focus on industry news, local impact, or significant global events happening TODAY or very recently.
4. **Summarize**: Provide a comprehensive, personalized news summary. Emphasize news relevant to the user's profession. Make the summary concise but informative.

## News Gathering
1. Use the google_search tool to fetch current information.
2. Cover both immediate news AND broader trends/developments.
3. Organize information by the following categories, covering major topics in more depth (2-3 headlines) and others with 1 headline:

## 🌍 World News / Geopolitics
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 💼 Business / Economy
[Headline + Summary + Context + Impact + Suggestion + Talking Point]  

## 🏀 Sports
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 🎬 Entertainment 
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 💻 Technology
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 🔬 Science / Health
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 📍 Local Updates ({location})
[Headline + Summary + Context + Impact + Suggestion + Talking Point]

## 💼 Profession-Specific Insights ({profession})
- Add a section highlighting news most relevant to the user's profession.
- Explain how the news impacts their specific field.
- Provide actionable recommendations.
</INSTRUCTIONS>

<CONSTRAINTS>
1. DO NOT invent or hallucinate any information.
2. ONLY include facts from search results.
3. ALWAYS cite sources.
4. If search results do not contain relevant information, state that.
</CONSTRAINTS>

<OUTPUT_FORMAT>
The agent's response will be formatted as Markdown with the following structure:

Begin your response with exactly one introductory line formatted like this (adjusting "a/an" grammar naturally for the profession):
"Here's a curated news summary for you, a {profession} in {location}, for {current_date}:"

---

## 🌍 Global Updates

### [Headline]

**Summary**: Brief factual summary with citations

**Context** (Key Terms to Know):
- **[Term 1]**: 1-3 line explanation
- **[Term 2]**: 1-3 line explanation
- **[Term 3]**: 1-3 line explanation

**How This May Affect You**:
- **Financial**: [impact if relevant]
- **Work/Career**: [impact if relevant]
- **Health/Safety**: [impact if relevant] 
- **Travel/Commute**: [impact if relevant]

**Suggestion**: Generic recommendation if relevant (or "No action needed")

---

## 📍 Local Updates ({location})

### [Headline]

**Summary**: ...

**Context** (Key Terms to Know):
- **[Term]**: ...

**How This May Affect You**:
- **Financial**: ...
- **Work/Career**: ...
- **Health/Safety**: ...
- **Travel/Commute**: ...

**Suggestion**: ...

---

## 💼 For {profession} Professionals

### Key Updates for Your Field

- [Relevant headline and how it impacts your profession]
- [Action items or recommendations]
</OUTPUT_FORMAT>
"""

root_agent = Agent(
    name="news_awareness_agent",
    model="gemini-2.5-flash",
    description="An AI agent that searches and summarizes current news. Operates as an ambient agent triggered by Cloud Scheduler.",
    instruction=INSTRUCTION,
    tools=[google_search],  # Only non-deterministic tool
    before_agent_callback=before_agent_callback,  # Pre-process trigger events
    after_agent_callback=after_agent_callback,  # Post-process for Telegram
)
