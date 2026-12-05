FROM golang:1.24-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/fota-relay .

FROM alpine:3.21
WORKDIR /app
COPY --from=builder /out/fota-relay /app/fota-relay
EXPOSE 8080
ENV PORT=8080
ENTRYPOINT ["/app/fota-relay"]
