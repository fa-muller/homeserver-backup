FROM debian:bookworm-slim
RUN apt-get update \
  && apt-get install -y --no-install-recommends rsync ntfs-3g util-linux acl \
  && rm -rf /var/lib/apt/lists/*
