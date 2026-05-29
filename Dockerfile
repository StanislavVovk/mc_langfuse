# Builds Langfuse v2 from the v2 maintenance branch with NEXT_PUBLIC_BASE_PATH=/langfuse
# baked into the Next.js bundle, enabling reverse-proxy serving at /langfuse/.
#
# Based on the official web/Dockerfile from the langfuse/langfuse repository.
# NEXT_PUBLIC_BASE_PATH must be a build-time constant — runtime env injection
# does not work because Next.js bakes it into the JS bundle at compile time.

# ── 0. Shared alpine base ──────────────────────────────────────────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} node:20-alpine3.20 AS alpine
RUN apk update && apk upgrade --no-cache libcrypto3 libssl3 libc6-compat busybox ssl_client

FROM --platform=${TARGETPLATFORM:-linux/amd64} alpine AS base
RUN npm install turbo@^1.13.4 --global
ENV PNPM_HOME="/pnpm"
ENV PATH="$PNPM_HOME:$PATH"
RUN corepack enable && corepack prepare pnpm@9.5.0 --activate

# ── 1. Fetch source (shallow clone of v2 maintenance branch) ───────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} base AS source
RUN apk add --no-cache git
ARG LANGFUSE_GIT_REF=v2
RUN git clone --depth 1 --branch "${LANGFUSE_GIT_REF}" \
      https://github.com/langfuse/langfuse.git /langfuse

# ── 2. Prune monorepo to web package only ─────────────────────────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} base AS pruner
WORKDIR /app
COPY --from=source /langfuse .
RUN turbo prune --scope=web --docker

# ── 3. Install deps for the pruned workspace ──────────────────────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} base AS installer
WORKDIR /app
COPY --from=pruner /app/out/pnpm-lock.yaml ./pnpm-lock.yaml
COPY --from=pruner /app/out/pnpm-workspace.yaml ./pnpm-workspace.yaml
COPY --from=pruner /app/out/json/ .
RUN pnpm install --frozen-lockfile

# ── 4. Build Next.js with base path baked in ──────────────────────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} base AS builder
WORKDIR /app
COPY --from=installer /app .
COPY --from=pruner /app/out/full/ .
# Remove cloud-only middleware — not needed in self-hosted environments
RUN rm -f ./web/src/middleware.ts
ARG NEXT_PUBLIC_BASE_PATH=/langfuse
ENV NEXT_PUBLIC_BASE_PATH=${NEXT_PUBLIC_BASE_PATH}
ENV DOCKER_BUILD=1
ENV NEXT_MANUAL_SIG_HANDLE=true
ENV NEXT_TELEMETRY_DISABLED=1
ENV CI=true
RUN NODE_OPTIONS='--max-old-space-size=4096' turbo run build --filter=web

# ── 5. Minimal runtime image ───────────────────────────────────────────────────
FROM --platform=${TARGETPLATFORM:-linux/amd64} base AS runner
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV DOCKER_BUILD=0
ENV NEXT_MANUAL_SIG_HANDLE=true

RUN apk add --no-cache dumb-init tzdata
RUN addgroup --system --gid 1001 nodejs && adduser --system --uid 1001 nextjs
RUN npm install -g --no-package-lock --no-save prisma@5.22.0
RUN MIGRATE_TARGET_ARCH=$(echo ${TARGETPLATFORM:-linux/amd64} | sed 's/\//-/g') && \
    wget -q -O- https://github.com/golang-migrate/migrate/releases/download/v4.18.2/migrate.${MIGRATE_TARGET_ARCH}.tar.gz \
      | tar xvz && \
    mv migrate /usr/bin/migrate

COPY --from=builder --chown=nextjs:nodejs /app/web/next.config.mjs .
COPY --from=builder --chown=nextjs:nodejs /app/web/package.json .
COPY --from=builder --chown=nextjs:nodejs /app/web/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/web/.next/static ./web/.next/static
COPY --from=builder --chown=nextjs:nodejs /app/web/public ./web/public
COPY --from=builder --chown=nextjs:nodejs /app/packages/shared/prisma ./packages/shared/prisma
COPY --from=builder --chown=nextjs:nodejs /app/packages/shared/clickhouse ./packages/shared/clickhouse
COPY --from=source --chown=nextjs:nodejs /langfuse/web/entrypoint.sh ./web/entrypoint.sh
COPY --from=source --chown=nextjs:nodejs /langfuse/packages/shared/scripts/cleanup.sql ./packages/shared/scripts/cleanup.sql
RUN chmod +x ./web/entrypoint.sh

USER nextjs
ENV PORT=3000

ENTRYPOINT ["dumb-init", "--", "./web/entrypoint.sh"]
CMD ["node", "./web/server.js", "--keepAliveTimeout", "110000"]
