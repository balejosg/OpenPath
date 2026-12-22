# syntax=docker/dockerfile:1.7

# Build the Rust Windows prebuilts (native host and openpathd service) before the
# API image so the self-update manifest can serve them from the production image.
FROM --platform=$BUILDPLATFORM rust:1.100.1-bookworm AS rust-builder

WORKDIR /src

RUN apt-get update \
    && apt-get install -y --no-install-recommends nodejs clang lld llvm \
    && rm -rf /var/lib/apt/lists/* \
    && for tool in clang clang-cl lld-link llvm-rc llvm-lib llvm-ar; do \
         found="$(find /usr/lib/llvm-*/bin -maxdepth 1 -name "$tool" 2>/dev/null | head -n1)"; \
         if [ -n "$found" ]; then ln -sf "$found" "/usr/local/bin/$tool"; fi; \
       done \
    && rustup target add x86_64-pc-windows-msvc \
    && cargo install cargo-xwin --locked

COPY rust ./rust
COPY VERSION ./VERSION
COPY windows/offline-installer/scripts/native-host-source-hash.mjs ./windows/offline-installer/scripts/native-host-source-hash.mjs
COPY windows/offline-installer/scripts/openpathd-source-hash.mjs ./windows/offline-installer/scripts/openpathd-source-hash.mjs

RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/rust/target \
    --mount=type=cache,target=/root/.cache/xwin \
    set -eux; \
    export XWIN_CACHE_DIR=/root/.cache/xwin; \
    cd /src/rust; \
    cargo xwin build --manifest-path Cargo.toml --locked --release \
      --target x86_64-pc-windows-msvc -p openpath-native-host -p openpathd; \
    stage_prebuilt() { \
      mkdir -p "/src/$2"; \
      cp "target/x86_64-pc-windows-msvc/release/$1.exe" "/src/$2/$3.exe"; \
      source_sha="$(node "/src/windows/offline-installer/scripts/$4" --repo-root /src --field sourceSha256)"; \
      exe_sha="$(sha256sum "/src/$2/$3.exe" | cut -d' ' -f1)"; \
      version="$(tr -d '\r\n' < /src/VERSION)"; \
      printf '{"schemaVersion":1,"sourceSha256":"%s","executableSha256":"%s","version":"%s"}\n' \
        "$source_sha" "$exe_sha" "$version" > "/src/$2/$3.prebuilt.json"; \
    }; \
    stage_prebuilt openpath-native-host windows/native-host/prebuilt OpenPath-NativeHost \
      native-host-source-hash.mjs; \
    stage_prebuilt openpathd windows/agent/prebuilt openpathd openpathd-source-hash.mjs

FROM node:20-alpine AS builder

WORKDIR /app

# Install system dependencies for native modules (bcrypt)
RUN apk add --no-cache python3 make g++

# Copy dependency manifests separately so script-only metadata changes do not
# invalidate the expensive npm install layers.
COPY package-lock.json ./
COPY package.docker.json ./package.json
COPY tsconfig.base.json ./
COPY api/package.docker.json ./api/package.json
COPY shared/package.docker.json ./shared/package.json
COPY domain-db/package.docker.json ./domain-db/package.json
COPY react-spa/package.docker.json ./react-spa/package.json

# Install all dependencies
RUN --mount=type=cache,target=/root/.npm npm ci

# Copy source code
COPY api ./api
COPY shared ./shared
COPY domain-db ./domain-db
COPY react-spa ./react-spa
COPY windows ./windows
COPY runtime ./runtime
COPY VERSION ./VERSION

# Build shared packages first
RUN npm run build --workspace=@openpath/shared
RUN npm run build --workspace=@openpath/domain-db

# Build API (needed for SPA types)
RUN npm run build --workspace=@openpath/api

# Build React SPA
RUN npm run build --workspace=@openpath/react-spa



# -----------------------------------------------------------------------------
# Production Stage
# -----------------------------------------------------------------------------
FROM node:20-alpine

WORKDIR /app

# Install dumb-init and build tools for native modules (bcrypt)
RUN apk add --no-cache dumb-init python3 make g++

# Copy dependency manifests
COPY package-lock.json ./
COPY package.docker.json ./package.json
COPY api/package.docker.json ./api/package.json
COPY shared/package.docker.json ./shared/package.json
COPY domain-db/package.docker.json ./domain-db/package.json
COPY react-spa/package.docker.json ./react-spa/package.json

# Install production dependencies only. The mounted npm cache is ephemeral and
# not committed into the image, so cleaning it here only adds failure modes.
RUN --mount=type=cache,target=/root/.npm npm ci --omit=dev

# Restore runtime package metadata and built artifacts from the builder stage
COPY --from=builder /app/api/package.json ./api/package.json
COPY --from=builder /app/shared/package.json ./shared/package.json
COPY --from=builder /app/domain-db/package.json ./domain-db/package.json
COPY --from=builder /app/react-spa/package.json ./react-spa/package.json
COPY --from=builder /app/api/dist ./api/dist
COPY --from=builder /app/api/drizzle ./api/drizzle
COPY --from=builder /app/shared/dist ./shared/dist
COPY --from=builder /app/domain-db/dist ./domain-db/dist
COPY --from=builder /app/react-spa/dist ./react-spa/dist
COPY --from=builder /app/api/data ./api/data
COPY --from=builder /app/windows ./windows
COPY --from=rust-builder /src/windows/native-host/prebuilt ./windows/native-host/prebuilt
COPY --from=rust-builder /src/windows/agent/prebuilt ./windows/agent/prebuilt
COPY --from=builder /app/runtime ./runtime
COPY --from=builder /app/VERSION ./VERSION

# Copy database schema (needed for migration)
# We place it in a location where migrate.js expects it: ../src/db/schema.sql relative to dist/scripts/
COPY api/src/db/schema.sql ./api/dist/src/db/schema.sql

# Create non-root user
RUN addgroup -g 1001 -S nodejs && \
    adduser -S nodejs -u 1001 -G nodejs && \
    mkdir -p /app/var/windows-offline-installer/templates /app/var/windows-offline-installer/artifacts && \
    chmod 0755 /app/var/windows-offline-installer/templates && \
    chmod 0700 /app/var/windows-offline-installer/artifacts && \
    chown -R nodejs:nodejs /app

USER nodejs

# Expose port
EXPOSE 3000

# Readiness check includes the configured offline-installer capability.
# Assuming wget works on localhost
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget --no-verbose --tries=1 --spider http://localhost:3000/ready || exit 1

# Use dumb-init to handle signals properly
ENTRYPOINT ["dumb-init", "--"]

# Start the compiled application
WORKDIR /app/api
CMD ["node", "dist/src/server.js"]
