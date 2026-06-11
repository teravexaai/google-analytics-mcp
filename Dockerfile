# Container image for the remote Google Analytics MCP server on AWS Lambda.
#
# Uses the AWS Lambda Web Adapter (LWA) "bring your own web server" pattern: a
# normal Python base image runs uvicorn on $PORT, and the LWA extension (copied
# into /opt/extensions) bridges Lambda invocations to HTTP requests. This keeps
# a long-lived ASGI server in the container and exposes plain Streamable HTTP,
# which standard MCP clients (Claude/ChatGPT connectors) can use directly.
#
# Build:  docker build -t ga-mcp-remote .
# (CDK builds and pushes this automatically via a DockerImageFunction asset.)

FROM public.ecr.aws/docker/library/python:3.13-slim

# AWS Lambda Web Adapter as a Lambda extension.
COPY --from=public.ecr.aws/awsguru/aws-lambda-adapter:0.9.1 \
     /lambda-adapter /opt/extensions/lambda-adapter

# LWA configuration:
#   PORT                  - port uvicorn listens on / LWA forwards to
#   AWS_LWA_INVOKE_MODE   - response_stream enables Function URL streaming (SSE)
#   AWS_LWA_READINESS_CHECK_PATH - cheap unauthenticated endpoint for health
ENV PORT=8080 \
    AWS_LWA_INVOKE_MODE=response_stream \
    AWS_LWA_READINESS_CHECK_PATH=/.well-known/oauth-authorization-server \
    PYTHONUNBUFFERED=1

WORKDIR /app

COPY requirements-remote.txt ./
RUN pip install --no-cache-dir -r requirements-remote.txt

COPY analytics_mcp/ ./analytics_mcp/

CMD ["python", "-m", "uvicorn", "analytics_mcp.remote_server:app", \
     "--host", "0.0.0.0", "--port", "8080"]
