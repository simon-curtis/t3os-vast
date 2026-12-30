# syntax=docker/dockerfile:1
# t3os for vast.ai: the agent tools and agent screens of https://github.com/pingdotgg/t3os
# on vast.ai's own Ubuntu 26.04 base image. See README.md.
#
# For the full CUDA toolkit (nvcc, cuDNN), build with
#   --build-arg BASE=vastai/base-image:cuda-13.4.2-cudnn-devel-ubuntu26.04-py314-2026-12-18
# PyTorch and most other wheels bring their own CUDA and do not need that.
ARG BASE=docker.io/vastai/base-image:stock-ubuntu26.04-2026-12-18
FROM ${BASE}

ARG T3OS_COMMIT=e39b6eab55e4acf4ff8c6ed42a467356d4a09e70
ARG T3CODE_CHANNEL=stable
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

COPY build/ /opt/t3os-build/
# One layer for each step: hosts download layers in parallel, and a rebuild reuses them.
RUN /opt/t3os-build/build.sh source "$T3OS_COMMIT"
RUN /opt/t3os-build/build.sh packages
RUN /opt/t3os-build/build.sh desktop
RUN /opt/t3os-build/build.sh tools
RUN T3CODE_CHANNEL="$T3CODE_CHANNEL" /opt/t3os-build/build.sh agents
COPY root/ /
RUN /opt/t3os-build/build.sh finish

# No web service is public. SSH is the way in, as on a t3os PC.
ENV PORTAL_CONFIG=""
LABEL org.opencontainers.image.source="https://github.com/simon-curtis/t3os-vast" \
      org.opencontainers.image.description="t3os agent environment for vast.ai containers (unofficial)"
