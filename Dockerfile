FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    python3 \
    curl \
    tar \
    xz-utils \
    gzip \
    unzip \
    ninja-build \
    pkg-config \
    dpkg-dev \
    binutils \
  && rm -rf /var/lib/apt/lists/*

COPY build-chromium-arm64-vaapi.sh /usr/local/bin/build-chromium-arm64-vaapi.sh
COPY install-chromium-desktop.sh /usr/local/bin/install-chromium-desktop.sh
RUN chmod 755 /usr/local/bin/build-chromium-arm64-vaapi.sh

ENV ROOT=/build
WORKDIR /build

ENTRYPOINT ["/usr/local/bin/build-chromium-arm64-vaapi.sh"]
