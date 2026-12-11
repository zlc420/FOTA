FROM golang:1.24-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/fota-relay .

FROM alpine:3.21
RUN adduser -D -u 10001 fota && mkdir -p /data && chown fota:fota /data
WORKDIR /app
COPY --from=builder /out/fota-relay /app/fota-relay
USER fota
VOLUME ["/data"]
EXPOSE 8443
ENV PORT=8443
ENV STATE_FILE=/data/relay-state.json
ENV ACCOUNT_STATE_FILE=/data/account-state.json
ENV SERVER_KEY_FILE=/data/server-key.hex
ENV INBOX_STATE_FILE=/data/inbox-state.json
ENV INBOX_TTL=72h
# Optional SMTP settings for email account pairing (STARTTLS required):
# SMTP_HOST, SMTP_PORT, SMTP_USER, SMTP_PASS, SMTP_FROM
ENTRYPOINT ["/app/fota-relay"]
