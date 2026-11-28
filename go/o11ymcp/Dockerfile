# syntax=docker/dockerfile:1
#
# The libo11y-mcp image: one static binary on distroless, running as an
# unprivileged numeric user in read-only streamable HTTP mode. Build it
# with go/o11ymcp as the context:
#
#   docker buildx build -f go/o11ymcp/Dockerfile --build-arg VERSION=v0.1.0 go/o11ymcp
#
# Dockerfile.dockerignore admits the module's go.mod, go.sum, non-test Go
# sources, and embedded registry and docs corpus files.

FROM --platform=$BUILDPLATFORM golang:1.26-bookworm AS build
ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
WORKDIR /src
ENV GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
	go mod download
COPY . .
RUN --mount=type=cache,target=/go/pkg/mod \
	--mount=type=cache,target=/root/.cache/go-build \
	GOOS=$TARGETOS GOARCH=$TARGETARCH \
	go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" \
	-o /out/libo11y-mcp ./cmd/libo11y-mcp

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/libo11y-mcp /libo11y-mcp
# Numeric, so Kubernetes can enforce runAsNonRoot against it.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/libo11y-mcp"]
CMD ["--http", ":8080", "--read-only"]
