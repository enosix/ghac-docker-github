FROM alpine:3

RUN apk add --no-cache vim

# Picked up by the SBOM scanner so the action's license enrichment has NuGet packages to fill.
COPY sbom/app.spdx.json /usr/share/sbom/app.spdx.json
