# Copyright 2025 Google LLC All Rights Reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Remote (HTTP) MCP server with per-user Google OAuth.

This is an *additive* entry point that runs alongside the existing stdio server
(``analytics_mcp/server.py``). It exposes the same Google Analytics tools over
Streamable HTTP, protected by OAuth 2.1, so remote MCP clients such as Claude
custom connectors and ChatGPT connectors can use them.

Authentication uses FastMCP's :class:`GoogleProvider`, an OAuth *proxy*:

* It presents the Dynamic Client Registration interface that MCP clients expect
  and federates the actual login to Google (which does not support DCR).
* It publishes the OAuth ``.well-known`` metadata and issues its own signed JWT
  to the MCP client, while storing the upstream Google token (with the
  ``analytics.readonly`` scope) in the configured ``client_storage``.
* Inside a tool, ``get_access_token().token`` is the authenticated user's Google
  access token. A middleware injects credentials built from that token into the
  request context so every GA API call is made *as that user*.

The ASGI application is exposed as the module-level ``app`` for uvicorn / the
AWS Lambda Web Adapter.
"""

import json
import os
from typing import Any, Optional

from cryptography.fernet import Fernet
from fastmcp import FastMCP
from fastmcp.server.auth.providers.google import GoogleProvider
from fastmcp.server.dependencies import get_access_token
from fastmcp.server.middleware import Middleware, MiddlewareContext
from fastmcp.tools import Tool
from google.oauth2.credentials import Credentials as OAuth2Credentials
from key_value.aio.protocols.key_value import AsyncKeyValue
from key_value.aio.stores.memory import MemoryStore
from key_value.aio.wrappers.encryption import FernetEncryptionWrapper

import analytics_mcp.tools.client as ga_client
from analytics_mcp.tools.admin.info import (
    get_account_summaries,
    get_property_details,
    list_google_ads_links,
    list_property_annotations,
)
from analytics_mcp.tools.reporting.conversions import (
    run_conversions_report,
    _run_conversions_report_description,
)
from analytics_mcp.tools.reporting.core import (
    run_report,
    _run_report_description,
)
from analytics_mcp.tools.reporting.funnel import (
    run_funnel_report,
    _run_funnel_report_description,
)
from analytics_mcp.tools.reporting.metadata import (
    get_custom_dimensions_and_metrics,
)
from analytics_mcp.tools.reporting.realtime import (
    run_realtime_report,
    _run_realtime_report_description,
)

# Scopes requested from Google during authorization. ``openid``/``email``
# identify the user; the analytics scope grants read-only access to the GA
# Admin and Data APIs. These are also enforced by GoogleProvider's verifier.
_GOOGLE_SCOPES = [
    "openid",
    "email",
    ga_client._READ_ONLY_ANALYTICS_SCOPE,
]


def _load_config() -> dict[str, Any]:
    """Loads configuration from environment variables and Secrets Manager.

    Resolution order for each secret value:

    1. The corresponding environment variable (useful for local development).
    2. A key in the JSON secret named by ``GA_MCP_SECRET_ID`` in AWS Secrets
       Manager (used in the Lambda deployment).

    Returns a dict with: ``google_client_id``, ``google_client_secret``,
    ``jwt_signing_key``, ``storage_encryption_key``, ``base_url``,
    ``redis_host``, ``redis_port``, ``redis_ssl``.
    """
    secret: dict[str, str] = {}
    secret_id = os.environ.get("GA_MCP_SECRET_ID")
    if secret_id:
        # Imported lazily so local runs don't require boto3.
        import boto3

        client = boto3.client("secretsmanager")
        raw = client.get_secret_value(SecretId=secret_id)["SecretString"]
        secret = json.loads(raw)

    def _value(env_name: str, secret_key: str) -> Optional[str]:
        return os.environ.get(env_name) or secret.get(secret_key)

    return {
        "google_client_id": _value("GOOGLE_CLIENT_ID", "google_client_id"),
        "google_client_secret": _value(
            "GOOGLE_CLIENT_SECRET", "google_client_secret"
        ),
        "jwt_signing_key": _value("JWT_SIGNING_KEY", "jwt_signing_key"),
        "storage_encryption_key": _value(
            "STORAGE_ENCRYPTION_KEY", "storage_encryption_key"
        ),
        "base_url": os.environ.get("BASE_URL", "http://localhost:8080"),
        "redis_host": os.environ.get("REDIS_HOST"),
        "redis_port": int(os.environ.get("REDIS_PORT", "6379")),
        "redis_ssl": os.environ.get("REDIS_SSL", "false").lower() == "true",
    }


def _build_storage(config: dict[str, Any]) -> Optional[AsyncKeyValue]:
    """Builds the OAuth proxy's persistent storage backend.

    * With ``REDIS_HOST`` set (the Lambda deployment), uses a Redis-protocol
      store. The AWS infra points this at Valkey so Dynamic Client Registrations
      and encrypted upstream Google tokens survive across cold starts and are
      shared across concurrent Lambda instances.
    * Without it (local development), returns an in-memory store.

    When a ``storage_encryption_key`` is provided, the store is wrapped so
    tokens are encrypted at rest (required for shared Valkey/Redis storage;
    recommended everywhere).
    """
    redis_host = config["redis_host"]
    if not redis_host:
        # Local development: explicit in-memory store (no encryption needed).
        return MemoryStore()

    # Imported lazily; requires the ``redis`` extra (Lambda image only).
    from key_value.aio.stores.redis import RedisStore

    store: AsyncKeyValue = RedisStore(
        host=redis_host,
        port=config["redis_port"],
        ssl=config["redis_ssl"],
    )

    encryption_key = config["storage_encryption_key"]
    if encryption_key:
        store = FernetEncryptionWrapper(
            key_value=store, fernet=Fernet(encryption_key)
        )
    return store


class _GoogleCredentialsMiddleware(Middleware):
    """Injects the authenticated user's Google credentials per tool call.

    Before each tool runs, this reads the upstream Google access token from the
    validated request context and stores credentials built from it in a
    ``ContextVar`` that ``analytics_mcp.tools.client`` reads. This makes every
    GA API call execute as the authenticated end user. The override is always
    cleared afterward so credentials never leak across requests.
    """

    async def on_call_tool(
        self, context: MiddlewareContext, call_next
    ) -> Any:
        access_token = get_access_token()
        token_set = False
        if access_token is not None and access_token.token:
            credentials = OAuth2Credentials(
                token=access_token.token,
                scopes=list(access_token.scopes or _GOOGLE_SCOPES),
            )
            ga_client.set_request_credentials(credentials)
            token_set = True
        try:
            return await call_next(context)
        finally:
            if token_set:
                ga_client.set_request_credentials(None)


def _build_tools() -> list[Tool]:
    """Wraps the GA tool functions as FastMCP tools.

    Reuses the same async functions as the stdio server and the same augmented
    descriptions for the reporting tools (which embed argument hints).
    """
    return [
        Tool.from_function(get_account_summaries),
        Tool.from_function(list_google_ads_links),
        Tool.from_function(get_property_details),
        Tool.from_function(list_property_annotations),
        Tool.from_function(get_custom_dimensions_and_metrics),
        Tool.from_function(
            run_report, description=_run_report_description()
        ),
        Tool.from_function(
            run_realtime_report,
            description=_run_realtime_report_description(),
        ),
        Tool.from_function(
            run_funnel_report, description=_run_funnel_report_description()
        ),
        Tool.from_function(
            run_conversions_report,
            description=_run_conversions_report_description(),
        ),
    ]


def create_mcp() -> FastMCP:
    """Builds the FastMCP server with Google OAuth and the GA tools."""
    config = _load_config()

    missing = [
        name
        for name in ("google_client_id", "google_client_secret")
        if not config.get(name)
    ]
    if missing:
        raise RuntimeError(
            "Missing required configuration: "
            + ", ".join(missing)
            + ". Set the matching environment variables (GOOGLE_CLIENT_ID, "
            "GOOGLE_CLIENT_SECRET) or provide them via GA_MCP_SECRET_ID."
        )

    auth = GoogleProvider(
        client_id=config["google_client_id"],
        client_secret=config["google_client_secret"],
        base_url=config["base_url"],
        required_scopes=_GOOGLE_SCOPES,
        redirect_path="/auth/callback",
        client_storage=_build_storage(config),
        jwt_signing_key=config["jwt_signing_key"],
    )

    mcp = FastMCP(
        "Google Analytics MCP Server",
        auth=auth,
        middleware=[_GoogleCredentialsMiddleware()],
        tools=_build_tools(),
    )
    return mcp


mcp = create_mcp()

# ASGI application served by uvicorn (and the AWS Lambda Web Adapter).
# ``stateless_http`` suits Lambda's ephemeral, horizontally-scaled model;
# ``json_response`` returns plain JSON unless the client requests SSE.
app = mcp.http_app(json_response=True, stateless_http=True)


def run() -> None:
    """Runs the remote server with uvicorn (for local development)."""
    import uvicorn

    uvicorn.run(
        app,
        host="0.0.0.0",
        port=int(os.environ.get("PORT", "8080")),
    )


if __name__ == "__main__":
    run()
