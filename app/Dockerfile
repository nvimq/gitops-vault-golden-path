FROM golang:alpine AS builder
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -o /src/sample-app ./main.go

FROM alpine:3.20
RUN apk --no-cache add ca-certificates curl && \
    addgroup -g 10001 -S appgroup && \
    adduser -u 10001 -S appuser -G appgroup

WORKDIR /app
COPY --from=builder /src/sample-app /app/sample-app

USER 10001:10001
EXPOSE 8080

ENTRYPOINT ["/app/sample-app"]
