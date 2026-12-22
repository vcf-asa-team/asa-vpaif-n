"""
title: kagent agents (A2A via agentgateway)
author: asa
version: 0.1.0
description: Shows kagent agents as models in Open WebUI. Each chat message is sent to the agent over A2A (JSON-RPC message/send) through the agentgateway route in kagent-expose.yaml.
requirements: requests

Install: Open WebUI > Admin Panel > Functions > + > paste this file > Save, enable it, then open
the valves (gear icon) and set GATEWAY_URL, API_KEY and AGENTS.

Works in Open WebUI (confirmed by the user). The A2A request and response shape were tested with curl against
kagent 0.10.7 (protocol 0.3, message/send).

Open WebUI also sends background requests (chat titles, tags) to the selected model. For an
agent that wastes tool calls and tokens: in Admin Panel > Settings > Interface set the
"Task Model" to a normal model (for example one of the Llama models served through the
gateway) so titles never go to the agent.
"""

import json
import uuid

import requests
from pydantic import BaseModel, Field


class Pipe:
    class Valves(BaseModel):
        GATEWAY_URL: str = Field(
            default="http://192.168.16.154:8080",
            description="agentgateway address. Inside the cluster you can use the controller directly: http://kagent-controller.kagent.svc:8083",
        )
        API_KEY: str = Field(
            default="",
            description="API key for the gateway (sent as Authorization: Bearer). Leave empty when calling the controller directly.",
        )
        NAMESPACE: str = Field(default="kagent", description="Namespace of the agents")
        AGENTS: str = Field(
            default="gemma4-k8s-agent",
            description="Comma-separated Agent names (kubectl get agent -n kagent). Each one appears as a model.",
        )
        SHOW_TOOL_CALLS: bool = Field(
            default=True,
            description="Prefix the answer with the tools the agent called",
        )
        KEEP_CONTEXT: bool = Field(
            default=True,
            description="Use the Open WebUI chat id as the A2A contextId so the agent remembers the conversation",
        )
        TIMEOUT_SECONDS: int = Field(
            default=300, description="Agents with tools can take minutes"
        )

    def __init__(self):
        self.valves = self.Valves()

    def pipes(self):
        names = [a.strip() for a in self.valves.AGENTS.split(",") if a.strip()]
        return [{"id": n, "name": f"kagent: {n}"} for n in names]

    def pipe(self, body: dict, __metadata__: dict = None) -> str:
        # body["model"] looks like "<function-id>.<agent>"; keep the part after the first dot.
        model = body.get("model", "")
        agent = model.split(".", 1)[1] if "." in model else model

        text = self._last_user_text(body.get("messages", []))
        if not text:
            return "No user message to send."

        message = {
            "kind": "message",
            "role": "user",
            "messageId": str(uuid.uuid4()),
            "parts": [{"kind": "text", "text": text}],
        }
        chat_id = (__metadata__ or {}).get("chat_id")
        if self.valves.KEEP_CONTEXT and chat_id and not str(chat_id).startswith("local:"):
            message["contextId"] = str(chat_id)

        payload = {
            "jsonrpc": "2.0",
            "id": str(uuid.uuid4()),
            "method": "message/send",
            "params": {"message": message},
        }
        url = f"{self.valves.GATEWAY_URL.rstrip('/')}/api/a2a/{self.valves.NAMESPACE}/{agent}/"
        headers = {"Content-Type": "application/json"}
        if self.valves.API_KEY:
            headers["Authorization"] = f"Bearer {self.valves.API_KEY}"

        try:
            r = requests.post(
                url, headers=headers, json=payload, timeout=self.valves.TIMEOUT_SECONDS
            )
        except requests.RequestException as e:
            return f"Could not reach the agent at {url}: {e}"
        if r.status_code != 200:
            return f"Agent endpoint returned HTTP {r.status_code}: {r.text[:500]}"
        try:
            data = r.json()
        except ValueError:
            return f"Unexpected response: {r.text[:500]}"

        if "error" in data:
            return f"Agent error: {data['error'].get('message', data['error'])}"
        return self._render(data.get("result", {}))

    @staticmethod
    def _last_user_text(messages) -> str:
        for m in reversed(messages):
            if m.get("role") != "user":
                continue
            c = m.get("content")
            if isinstance(c, str):
                return c
            if isinstance(c, list):  # multimodal: keep the text parts
                return "\n".join(
                    p.get("text", "") for p in c if p.get("type") == "text"
                ).strip()
        return ""

    def _render(self, result: dict) -> str:
        answer = []
        for art in result.get("artifacts", []) or []:
            for p in art.get("parts", []):
                if p.get("kind") == "text":
                    answer.append(p["text"])
        if not answer:  # fall back to the status message
            msg = (result.get("status") or {}).get("message") or {}
            for p in msg.get("parts", []):
                if p.get("kind") == "text":
                    answer.append(p["text"])
        if not answer and result.get("kind") == "message":  # direct message reply
            for p in result.get("parts", []):
                if p.get("kind") == "text":
                    answer.append(p["text"])
        out = "\n\n".join(answer) or "(the agent returned no text)"

        state = (result.get("status") or {}).get("state")
        if state in ("failed", "rejected", "auth-required", "input-required"):
            out = f"[task state: {state}]\n\n{out}"

        if self.valves.SHOW_TOOL_CALLS:
            calls = []
            for m in result.get("history", []) or []:
                for p in m.get("parts", []):
                    meta = p.get("metadata") or {}
                    if p.get("kind") == "data" and meta.get("adk_type") == "function_call":
                        d = p.get("data", {})
                        calls.append(f"`{d.get('name')}` {json.dumps(d.get('args', {}))}")
            if calls:
                out = "**Tools called:**\n" + "\n".join(f"- {c}" for c in calls) + "\n\n---\n\n" + out
        return out
