# Multi-stage build for the finance-tracker backend.
# Build context: repo root (required for npm workspace resolution).
#
# Directory layout inside the image mirrors the monorepo:
#
#   /usr/src/app/                          ← WORKDIR (workspace root)
#     packages/backend/dist/main.js        ← compiled NestJS app
#     node_modules/                        ← hoisted workspace deps
#
# plugin-sdk is built in the builder stage and its dist is copied to the
# production image: the scraper plugin loader imports
# @finance-tracker/plugin-sdk/testing at runtime to validate plugins.
# Scraper packages are not part of the image; they ship as separate plugin zips.

# ---- Stage 1: Builder --------------------------------------------------------
FROM node:24.22.3-alpine@sha256:116b800c3754b440ee0aa3ed2f20f5bf3d99a554bfd9adeea09ea8017f6e85f5 AS builder

WORKDIR /usr/src/app

# Copy workspace manifests first for better layer caching.
# All package.json files must be present before `npm ci` so workspace
# cross-dependencies are wired up correctly.
COPY package*.json ./
COPY packages/plugin-sdk/package.json    ./packages/plugin-sdk/
COPY packages/backend/package.json       ./packages/backend/

# Install all dependencies (dev included — needed for tsc and nest build).
# Skip playwright browser downloads; binaries are provided via a volume at runtime.
ENV PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
RUN npm ci

# --- Build plugin-sdk (backend imports its types) ---
COPY packages/plugin-sdk/tsconfig*.json ./packages/plugin-sdk/
COPY packages/plugin-sdk/src            ./packages/plugin-sdk/src
RUN npm run build -w packages/plugin-sdk

# --- Build backend ---
COPY packages/backend/tsconfig*.json  ./packages/backend/
COPY packages/backend/nest-cli.json   ./packages/backend/
COPY packages/backend/prisma.config.ts ./packages/backend/
COPY packages/backend/prisma          ./packages/backend/prisma
COPY packages/backend/src             ./packages/backend/src

# Generate Prisma client before compiling (required by backend source).
RUN cd packages/backend && npx prisma generate
RUN npm run build -w packages/backend

# ---- Stage 2: Production -----------------------------------------------------
FROM node:24.22.3-alpine@sha256:116b800c3754b440ee0aa3ed2f20f5bf3d99a554bfd9adeea09ea8017f6e85f5 AS production

RUN apk add --no-cache dumb-init su-exec

# Non-root user for security
RUN addgroup -g 1001 nodejs && \
    adduser -u 1001 -G nodejs -s /bin/sh -D nestjs

WORKDIR /usr/src/app

# Copy workspace manifests for production npm ci.
# plugin-sdk must be present so npm can resolve the workspace symlink
# node_modules/@finance-tracker/plugin-sdk → packages/plugin-sdk.
COPY --chown=nestjs:nodejs package*.json ./
COPY --chown=nestjs:nodejs packages/plugin-sdk/package.json   ./packages/plugin-sdk/
COPY --chown=nestjs:nodejs packages/backend/package.json      ./packages/backend/
COPY --chown=nestjs:nodejs packages/backend/prisma.config.ts  ./packages/backend/
COPY --chown=nestjs:nodejs packages/backend/prisma            ./packages/backend/prisma

# Install production dependencies only.
# Remove the `prepare` script (husky) before installing — husky is a devDependency
# and its binary doesn't exist in a production install.
# PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 is NOT for this install (playwright is not a
# backend dependency). It stays in the image environment on purpose: when a
# scraper plugin is uploaded, the backend runs `npm install --omit=dev` in the
# plugin's folder under /data/scraper-plugins, and this variable stops
# playwright's postinstall from downloading browsers there — browsers run in the
# separate playwright-server container. Do not remove it.
# --workspace=packages/backend installs only the backend's runtime dependencies
# (plus its plugin-sdk link), not those of the other workspaces (frontend,
# scrapers); --include-workspace-root keeps the root runtime dependencies
# (class-validator, class-transformer) that the backend uses.
ENV PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
RUN npm pkg delete scripts.prepare && \
    npm ci --omit=dev --workspace=packages/backend --include-workspace-root && \
    npm cache clean --force

# Regenerate Prisma client against the production node_modules.
RUN cd packages/backend && npx prisma generate

# Copy compiled artifacts from builder.
COPY --chown=nestjs:nodejs --from=builder /usr/src/app/packages/backend/dist     ./packages/backend/dist
# plugin-sdk dist is needed at runtime — scraper-plugin-loader imports
# @finance-tracker/plugin-sdk/testing to validate loaded plugins.
COPY --chown=nestjs:nodejs --from=builder /usr/src/app/packages/plugin-sdk/dist  ./packages/plugin-sdk/dist

# Log and data directories writeable by the app user.
RUN mkdir -p packages/backend/logs /data/scraper-plugins && \
    chown -R nestjs:nodejs packages/backend/logs /data/scraper-plugins

COPY packages/backend/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# Container starts as root so the entrypoint can fix bind-mount ownership,
# then drops to nestjs via su-exec.
EXPOSE 3001

HEALTHCHECK --interval=30s --timeout=5s --start-period=40s --retries=3 \
    CMD node -e "require('http').get('http://localhost:3001/health',(r)=>{process.exit(r.statusCode===200?0:1)}).on('error',()=>process.exit(1))"

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["node", "packages/backend/dist/main.js"]
