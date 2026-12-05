FROM golang:1.24-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY main.go ./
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
ENTRYPOINT ["/app/fota-relay"]
