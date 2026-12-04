# debian-slim plus OpenCode, set up to talk to the models the box's own
# host serves rather than a hosted one -- no API key, and nothing a
# session sends leaves the host. `opencode` in a fresh box goes straight to
# qwen2.5-3b (llama-server on port 8081 of the box's default gateway);
# gemma-4-26B (port 8080) is the other choice in /models, and the better
# one for real work.
#
# - The `opencode` on PATH is a wrapper that sets LOCAL_LLM_HOST from the
#   default gateway, which opencode.json's providers read; set it yourself
#   for another host.
# - The context limits are what one request gets on the host: qwen runs
#   with -c 131072 over 4 slots (32k each, its native maximum), gemma with
#   -c 262144 (64k each when all 4 are busy), and opencode compacts within
#   them. A smaller server setting makes llama-server refuse long requests.
# - The subagent tool is off: its parameters' JSON schema has a regex
#   pattern llama.cpp can't turn into a grammar for qwen's chat template
#   ("Pattern must start with '^' and end with '$'"), and every request
#   fails while it's offered.
# - OpenCode is pinned, with its checksums, and doesn't update itself, so
#   a build is reproducible; bumping the version is a change to this file,
#   which is what makes build-fc-images.yml rebuild. TARGETARCH is buildx's.
FROM debian-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git openssh-client jq ripgrep procps less curl ca-certificates \
 && apt-get clean
ARG TARGETARCH
ARG OPENCODE_VERSION=2.4.4
ARG OPENCODE_SHA256_amd64=c70a43cb2fbbf9724aaba2c7fa47124f5af434f382083fab01508e08ed51c93c
ARG OPENCODE_SHA256_arm64=dabc62db332545a43a8fa176fefd99294527ddf44d882772a6a9b527430a2e9a
RUN case "$TARGETARCH" in amd64) arch=x64 sha=$OPENCODE_SHA256_amd64;; arm64) arch=arm64 sha=$OPENCODE_SHA256_arm64;; *) echo "no OpenCode checksum for $TARGETARCH" >&2; exit 1;; esac \
 && curl -fsSL -o /tmp/opencode.tgz "https://github.com/anomalyco/opencode/releases/download/v${OPENCODE_VERSION}/opencode-linux-${arch}.tar.gz" \
 && echo "$sha  /tmp/opencode.tgz" | sha256sum -c - \
 && install -d /usr/local/lib/opencode \
 && tar -xzf /tmp/opencode.tgz -C /usr/local/lib/opencode opencode \
 && rm /tmp/opencode.tgz \
 && /usr/local/lib/opencode/opencode --version
COPY --chmod=0755 opencode /usr/local/bin/
COPY opencode.json /root/.config/opencode/
