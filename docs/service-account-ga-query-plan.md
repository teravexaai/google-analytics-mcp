# Service Account GA Query Mode Plan

  ## Summary
  Add a configurable Google Analytics credential mode where MCP authentication remains the current FastMCP Google OAuth flow, but GA API calls can
  optionally run through a configured Google service account instead of the authenticated end user’s Google OAuth token.

  Default behavior remains unchanged: per-user OAuth token is used for GA queries unless service-account mode is explicitly enabled.

  ## Key Changes
  - Add `GA_CREDENTIAL_MODE` with allowed values `user_oauth` and `service_account`.
  - Default to `user_oauth`.
  - Store service account credentials in Secrets Manager as `google_service_account_json`.
  - Keep FastMCP Google OAuth for MCP authentication.
  - In service-account mode, authenticated MCP users call GA tools as the configured service account.

  ## Config And Deployment
  - Extend runtime config to read:
    - `GA_CREDENTIAL_MODE`
    - `GOOGLE_SERVICE_ACCOUNT_JSON`
    - `google_service_account_json`
  - Update deploy script to optionally read a local service account key file and write it to Secrets Manager.
  - Do not store the service account key in `.env`.

  ## Tests
  - Verify default user OAuth behavior remains unchanged.
  - Verify service-account mode uses scoped service-account credentials.
  - Verify missing service-account config fails clearly.
  - Manually confirm GA results match the service account’s GA permissions.

  ## Assumptions
  - Service-account mode is single-tenant.
  - OAuth still protects MCP access.
  - Service account JSON key is stored in Secrets Manager.