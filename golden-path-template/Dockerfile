# Multi-stage hardened container build for {{SERVICE_NAME}}
FROM golang:alpine AS builder
WORKDIR /src

COPY go.mod go.sum* ./
RUN if [ -f go.mod ]; then go mod download; fi

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -o /src/app ./...

FROM alpine:3.20
RUN apk --no-cache add ca-certificates curl && \
    addgroup -g 10001 -S appgroup && \
    adduser -u 10001 -S appuser -G appgroup

WORKDIR /app
COPY --from=builder /src/app /app/app

USER 10001:10001
EXPOSE {{CONTAINER_PORT}}

ENTRYPOINT ["/app/app"]
