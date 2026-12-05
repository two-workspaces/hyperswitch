# Hyperswitch's own router image (the payments API), pinned to a release, plus what Railway
# needs: the database migrations of the same release run on every start (upstream runs them
# from a separate compose job), the release's config with secrets and addresses filled in from
# variables, the first admin created on a fresh database before the public port opens, self
# sign-up closed on the server, and a notice page instead of a crash loop.
#
# HS_VERSION picks both the router image and the migrations/config; bump them together.
# upgrade: github juspay/hyperswitch
ARG HS_VERSION=v1.131.0
ARG DIESEL_VERSION=v2.3.5

# upgrade: skip
FROM debian:trixie-slim AS src
ARG HS_VERSION
ARG DIESEL_VERSION
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && mkdir -p /src /diesel \
 && curl -fsSL "https://codeload.github.com/juspay/hyperswitch/tar.gz/refs/tags/${HS_VERSION}" \
    | tar xz -C /src --strip-components=1 --wildcards '*/migrations/*' '*/config/docker_compose.toml' '*/config/superposition_seed.toml' \
 && curl -fsSL "https://github.com/diesel-rs/diesel/releases/download/${DIESEL_VERSION}/diesel_cli-x86_64-unknown-linux-gnu.tar.xz" \
    | tar xJ -C /diesel --strip-components=1 \
 && test -f /src/migrations/00000000000000_diesel_initial_setup/up.sql && test -x /diesel/diesel
# v1.131.0's Superposition seed gives flow_name and merchant_connector_id the same position
# (21), so the router can't parse it and panics at start when there is no Superposition
# server. Upstream main moved flow_name to 22; do the same. Once a release has the fix the
# grep finds nothing to change and the build goes on.
RUN f=/src/config/superposition_seed.toml; \
    if grep -q '^flow_name = { position = 21,' "$f" && grep -q '^merchant_connector_id = { position = 21,' "$f"; then \
      sed -i 's/^flow_name = { position = 21,/flow_name = { position = 22,/' "$f"; fi; \
    test "$(grep -o '^[a-z_A-Z]* = { position = [0-9]*' "$f" | awk '{print $NF}' | sort | uniq -d)" = ""

FROM juspaydotin/hyperswitch-router:${HS_VERSION}-standalone
USER root
RUN apt-get update && apt-get install -y --no-install-recommends postgresql-client busybox jq \
 && rm -rf /var/lib/apt/lists/* \
 && busybox --list | grep -qx httpd
COPY --from=src /diesel/diesel /usr/local/bin/diesel
COPY --from=src /src/migrations /railway/migrations
COPY --from=src /src/config/docker_compose.toml /local/config/docker_compose.toml
COPY --from=src /src/config/superposition_seed.toml /local/config/superposition_seed.toml
COPY --chmod=0755 railway-entrypoint.sh /railway/railway-entrypoint.sh
COPY --chmod=0755 superposition-stub/cgi-bin/sp /railway/superposition-stub/cgi-bin/sp
# An empty diesel.toml, so `diesel migration run` doesn't try to regenerate schema.rs.
RUN touch /railway/diesel.toml && mkdir -p /local/bin/files && chown app:app /local/bin/files
WORKDIR /local/bin
ENTRYPOINT ["/railway/railway-entrypoint.sh"]
