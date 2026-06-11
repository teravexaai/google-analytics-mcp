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

"""Client initialization for the Google Analytics APIs."""

import contextlib
import contextvars
import subprocess
import threading
from importlib import metadata
from typing import Optional
from unittest.mock import patch

import google.auth
from google.auth.credentials import Credentials
from google.analytics import (
    admin_v1beta,
    data_v1beta,
    admin_v1alpha,
    data_v1alpha,
)
from google.api_core.gapic_v1.client_info import ClientInfo


def _get_package_version_with_fallback():
    """Returns the version of the package.

    Falls back to 'unknown' if the version can't be resolved.
    """
    try:
        return metadata.version("analytics-mcp")
    except:
        return "unknown"


# Client information that adds a custom user agent to all API requests.
_CLIENT_INFO = ClientInfo(
    user_agent=f"analytics-mcp/{_get_package_version_with_fallback()}"
)

# Read-only scope for Analytics Admin API and Analytics Data API.
_READ_ONLY_ANALYTICS_SCOPE = (
    "https://www.googleapis.com/auth/analytics.readonly"
)

# Lock to ensure client and credential creation is thread-safe
_client_lock = threading.Lock()
_CREDENTIALS = None

# Per-request credentials, used by the remote (HTTP/OAuth) server so that each
# request queries Google Analytics as the authenticated end user rather than a
# single shared identity. When unset (the default, e.g. the local stdio
# server), credential resolution falls back to Application Default Credentials.
#
# A ContextVar is used instead of a global so that concurrent requests handled
# by the same process never see each other's credentials.
_request_credentials: contextvars.ContextVar[Optional[Credentials]] = (
    contextvars.ContextVar("ga_request_credentials", default=None)
)


def set_request_credentials(credentials: Optional[Credentials]) -> None:
    """Sets the Google credentials to use for the current request context.

    The remote server calls this (per request) with credentials built from the
    authenticated user's OAuth access token. Passing ``None`` clears the
    override so resolution falls back to Application Default Credentials.
    """
    _request_credentials.set(credentials)


@contextlib.contextmanager
def prevent_stdio_inheritance():
    """Prevents child processes from inheriting the parent's stdio handles.

    Fixes a deadlock on Windows where `google.auth.default()` spawns `gcloud`
    via subprocess without redirecting stdin, causing it to inherit the
    ProactorEventLoop's overlapping I/O handles used by MCP's stdio transport.
    """
    original_popen = subprocess.Popen

    def safe_popen(*args, **kwargs):
        if kwargs.get("stdin") is None:
            kwargs["stdin"] = subprocess.DEVNULL
        return original_popen(*args, **kwargs)

    with patch("subprocess.Popen", new=safe_popen):
        yield


def _get_credentials():
    global _CREDENTIALS
    # Expected to be called under _client_lock.
    #
    # Prefer per-request credentials when present (remote/OAuth server) so the
    # API call is made as the authenticated user. These are not cached in the
    # process-wide _CREDENTIALS global, which would leak one user's credentials
    # to other requests.
    request_credentials = _request_credentials.get()
    if request_credentials is not None:
        return request_credentials

    # Fall back to Application Default Credentials (local stdio server).
    if _CREDENTIALS is None:
        with prevent_stdio_inheritance():
            _CREDENTIALS, _ = google.auth.default(
                scopes=[_READ_ONLY_ANALYTICS_SCOPE]
            )
    return _CREDENTIALS


def create_admin_api_client() -> admin_v1beta.AnalyticsAdminServiceClient:
    """Returns the Google Analytics Admin API client."""
    with _client_lock:
        return admin_v1beta.AnalyticsAdminServiceClient(
            client_info=_CLIENT_INFO, credentials=_get_credentials()
        )


def create_data_api_client() -> data_v1beta.BetaAnalyticsDataClient:
    """Returns the Google Analytics Data API client."""
    with _client_lock:
        return data_v1beta.BetaAnalyticsDataClient(
            client_info=_CLIENT_INFO, credentials=_get_credentials()
        )


def create_admin_alpha_api_client() -> (
    admin_v1alpha.AnalyticsAdminServiceClient
):
    """Returns the Google Analytics Admin API (alpha) client."""
    with _client_lock:
        return admin_v1alpha.AnalyticsAdminServiceClient(
            client_info=_CLIENT_INFO, credentials=_get_credentials()
        )


def create_data_api_alpha_client() -> data_v1alpha.AlphaAnalyticsDataClient:
    """Returns the Google Analytics Data API (Alpha) client."""
    with _client_lock:
        return data_v1alpha.AlphaAnalyticsDataClient(
            client_info=_CLIENT_INFO, credentials=_get_credentials()
        )
