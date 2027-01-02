# syntax=docker/dockerfile:1

# Music Assistant server with the optional Orchestrion audio provider.
# The upstream entrypoint, /data volume, port, and runtime behavior are inherited unchanged.
# Dependabot proposes base updates; keep the tag and digest together.
FROM ghcr.io/music-assistant/server:2.11.3@sha256:76c2bbd2aad8557a600a68861ab917f5cbe181daf041500a77a3e6481628744c

LABEL org.opencontainers.image.title="Orchestrion Server" \
      org.opencontainers.image.description="Music Assistant server with the Orchestrion audio provider." \
      org.opencontainers.image.source="https://github.com/AndrewLemons/orchestrion" \
      org.opencontainers.image.documentation="https://github.com/AndrewLemons/orchestrion/tree/main/ServerCompanion" \
      org.opencontainers.image.authors="Andrew Lemons" \
      org.opencontainers.image.licenses="Apache-2.0"

# Install beside the built-in providers and precompile, so a non-root container needs no writes.
RUN --mount=type=bind,source=orchestrion,target=/tmp/orchestrion \
    providers="$("$VIRTUAL_ENV/bin/python" -c 'import music_assistant, pathlib; print(pathlib.Path(music_assistant.__file__).parent / "providers")')" \
    && cp -R /tmp/orchestrion "$providers/orchestrion" \
    && "$VIRTUAL_ENV/bin/python" -m compileall -q "$providers/orchestrion"
