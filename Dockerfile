# Build with: docker build -t daemoncronjob/sync-webhook:0.1.0 .
FROM golang:1.22-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/sync-webhook ./cmd/sync-webhook

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/sync-webhook /sync-webhook
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/sync-webhook"]
