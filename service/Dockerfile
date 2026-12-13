# Builds pillar-service as a static binary and runs it on distroless static,
# which has no shell, as the image's non-root user. Base images are pinned by
# digest; Dependabot bumps the tag and digest together.

FROM golang:1.26.10-alpine@sha256:87c65a688975c0b1d4585d204874c45ca78354670e3a5f11368c5a492303d696 AS build
# Use the image's Go, never a toolchain downloaded because of go.mod.
ENV GOTOOLCHAIN=local CGO_ENABLED=0
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
ARG VERSION=dev
RUN go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/pillar-service .
# The database's folder, owned by the user the service runs as. Mount a volume
# here to keep the database across container restarts.
RUN mkdir /out/data

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/pillar-service /pillar-service
COPY --from=build --chown=nonroot:nonroot /out/data /data
USER nonroot:nonroot
# Says this image has `pillar-service check-config`, so a deployer can run the
# check only on images that have it: an older binary ignores the argument and
# starts the service. docs/service.md, "Checking the config".
LABEL dev.kylejs.pillar.check-config="1"
EXPOSE 8080
VOLUME /data
ENTRYPOINT ["/pillar-service"]
