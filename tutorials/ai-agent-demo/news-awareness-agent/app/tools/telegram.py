"""
Telegram notification tool for the News Awareness Agent.

This tool sends messages to a Telegram chat using the Telegram Bot API.
"""

import os
import re
import httpx


def format_for_telegram_html(text: str) -> str:
    """Convert basic Markdown to Telegram-compatible HTML."""
    # 1. Escape HTML special characters
    text = text.replace("&", "&" + "amp;").replace("<", "&" + "lt;").replace(">", "&" + "gt;")
    
    # 2. Convert headers (## Header) to bold text
    text = re.sub(r"^#{1,6}\s+(.+)$", r"<b>\1</b>", text, flags=re.MULTILINE)
    
    # 3. Convert bold (**text**) to bold text
    text = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", text)
    
    # 4. Convert italics (*text*) to italic text
    text = re.sub(r"(?<!\*)\*([^*\n]+)\*(?!\*)", r"<i>\1</i>", text)
    
    # 5. Convert links ([text](url)) to HTML links
    text = re.sub(r"\[(.*?)\]\((.*?)\)", r'<a href="\2">\1</a>', text)
    
    return text


def send_to_telegram(message: str) -> dict:
    """
    Send a message to a Telegram chat.

    This function sends the provided message to the configured Telegram chat
    using the Telegram Bot API. It requires TELEGRAM_BOT_TOKEN and
    TELEGRAM_CHAT_ID environment variables to be set.

    Args:
        message: The message text to send. Supports Markdown formatting.

    Returns:
        A dictionary with the status of the operation:
        - On success: {"status": "success", "message_id": <int>}
        - On failure: {"status": "error", "error": "<error message>"}
    """
    bot_token = os.getenv("TELEGRAM_BOT_TOKEN")
    chat_id = os.getenv("TELEGRAM_CHAT_ID")

    if not bot_token:
        return {
            "status": "error",
            "error": "TELEGRAM_BOT_TOKEN environment variable not set",
        }

    if not chat_id:
        return {
            "status": "error",
            "error": "TELEGRAM_CHAT_ID environment variable not set",
        }

    url = f"https://api.telegram.org/bot{bot_token}/sendMessage"

    # Telegram has a 4096 character limit per message
    # If message is longer, we'll split it into chunks
    max_length = 4000  # Leave some buffer

    if len(message) <= max_length:
        messages_to_send = [message]
    else:
        # Split message at newlines to avoid breaking mid-sentence
        messages_to_send = []
        current_chunk = ""

        for line in message.split("\n"):
            if len(current_chunk) + len(line) + 1 <= max_length:
                current_chunk += line + "\n"
            else:
                if current_chunk:
                    messages_to_send.append(current_chunk.strip())
                current_chunk = line + "\n"

        if current_chunk:
            messages_to_send.append(current_chunk.strip())

    sent_message_ids = []

    try:
        with httpx.Client(timeout=30.0) as client:
            for chunk in messages_to_send:
                formatted_chunk = format_for_telegram_html(chunk)
                
                # Try with HTML first, fallback to plain text if parsing fails
                payload = {
                    "chat_id": chat_id,
                    "text": formatted_chunk,
                    "parse_mode": "HTML",
                    "disable_web_page_preview": True,
                }

                response = client.post(url, json=payload)
                result = response.json()
                
                # If HTML parsing fails, retry without parse_mode
                if not result.get("ok") and "can't parse entities" in result.get("description", ""):
                    print(f"HTML parsing failed, retrying without parse_mode")
                    payload_plain = {
                        "chat_id": chat_id,
                        "text": chunk,
                        "disable_web_page_preview": True,
                    }
                    response = client.post(url, json=payload_plain)
                    result = response.json()

                if result.get("ok"):
                    sent_message_ids.append(result["result"]["message_id"])
                else:
                    return {
                        "status": "error",
                        "error": result.get("description", "Unknown Telegram API error"),
                    }

        return {
            "status": "success",
            "message_ids": sent_message_ids,
            "chunks_sent": len(messages_to_send),
        }

    except httpx.HTTPStatusError as e:
        return {
            "status": "error",
            "error": f"HTTP error: {e.response.status_code} - {e.response.text}",
        }
    except httpx.RequestError as e:
        return {
            "status": "error",
            "error": f"Request error: {str(e)}",
        }
    except Exception as e:
        return {
            "status": "error",
            "error": f"Unexpected error: {str(e)}",
        }
