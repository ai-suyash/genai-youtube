import unittest
from app.agent import root_agent, before_agent_callback, after_agent_callback


class TestNewsAwarenessAgent(unittest.TestCase):
    def test_agent_config(self):
        """
        Verifies the agent's configuration, including its name, description,
        model, instruction, and tools.
        """
        self.assertEqual(root_agent.name, "news_awareness_agent")
        self.assertEqual(
            root_agent.description,
            "An AI agent that searches and summarizes current news. Operates as an ambient agent triggered by Cloud Scheduler.",
        )
        self.assertEqual(root_agent.model, "gemini-2.5-flash")
        # Only google_search tool should be present
        self.assertEqual(len(root_agent.tools), 1)
        self.assertIn(
            "GoogleSearchTool", [type(tool).__name__ for tool in root_agent.tools]
        )
        self.assertIn(
            "You are an ambient awareness assistant",
            root_agent.instruction,
        )

    def test_callbacks_configured(self):
        """
        Verifies that the before and after agent callbacks are configured.
        """
        self.assertEqual(root_agent.before_agent_callback, before_agent_callback)
        self.assertEqual(root_agent.after_agent_callback, after_agent_callback)
        
    def test_temporal_grounding_callback(self):
        """
        Verifies that the before_agent_callback injects current_date.
        """
        # We can mock the CallbackContext
        class MockContext:
            def __init__(self):
                self.state = {}
                self.user_content = None

        ctx = MockContext()
        
        # Call it with empty message
        before_agent_callback(ctx)
        
        # Even with no pubsub payload, the failsafe date injection should run
        self.assertIn("current_date", ctx.state)
        self.assertIsInstance(ctx.state["current_date"], str)

    def test_instruction_contains_ambient_mode(self):
        """
        Verifies that the instruction contains guidance for ambient mode (scheduled triggers).
        """
        self.assertIn("Ambient Mode", root_agent.instruction)
        self.assertIn("scheduled background agent", root_agent.instruction)
        self.assertIn("{location}", root_agent.instruction)
        self.assertIn("{profession}", root_agent.instruction)
        self.assertIn("{current_date}", root_agent.instruction)
        self.assertIn("Here's a curated news summary", root_agent.instruction)
