# syntax=docker/dockerfile:1

# ---------- builder ----------
FROM golang:1.26-alpine AS builder

WORKDIR /src

# сначала только модули — чтобы кэш слоёв работал при изменении кода
COPY go.mod go.sum ./
RUN go mod download

# Application source only: documentation and automation changes should keep
# this expensive compile layer cached.
COPY cmd/ ./cmd/
COPY internal/ ./internal/

# статический бинарник, без cgo, со stripped-символами
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -ldflags="-s -w" \
    -o /out/server ./cmd/server

# ---------- runtime ----------
FROM alpine:3.20

RUN apk add --no-cache ca-certificates wget && \
    adduser -D -H -u 10001 app

WORKDIR /app
COPY --from=builder /out/server /app/server

USER app
EXPOSE 8080 6060

ENTRYPOINT ["/app/server"]