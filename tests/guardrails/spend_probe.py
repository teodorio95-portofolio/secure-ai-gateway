"""Build the real spend payload from MCP events without a database."""

import json
import os

from litellm.integrations.custom_logger import CustomLogger
from litellm.litellm_core_utils.litellm_logging import StandardLoggingPayloadSetup
from litellm.proxy.spend_tracking.spend_tracking_utils import get_logging_payload

# The current MCP transport omits result, so inject it into a separate metadata build.
tool = {"name": "echo", "arguments": {"text": "input"}, "result": {"text": "output"}}
metadata = StandardLoggingPayloadSetup.get_standard_logging_metadata(
    metadata={"user_api_key_alias": "probe", "user_api_key_team_id": "test-team"},
    mcp_tool_call_metadata=tool,
)
assert metadata["mcp_tool_call_metadata"] == {"name": "echo"}
assert metadata["user_api_key_alias"] == "probe"
assert metadata["user_api_key_team_id"] == "test-team"
assert "arguments" in tool and "result" in tool


class SpendProbe(CustomLogger):
    def record(self, event, kwargs, response_obj, start_time, end_time):
        if kwargs.get("call_type") != "call_mcp_tool":
            return
        payload = get_logging_payload(kwargs, response_obj, start_time, end_time)
        with open(os.environ["SPEND_PROBE"], "a") as out:
            out.write(json.dumps({"event": event, "payload": payload}, default=str) + "\n")

    async def async_log_success_event(self, *args, **kwargs):
        self.record("success", *args, **kwargs)

    async def async_log_failure_event(self, *args, **kwargs):
        self.record("failure", *args, **kwargs)


callback = SpendProbe()
