FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

RUN apt-get update && apt-get install -y \
    iproute2 \
    ethtool \
    iptables \
    net-tools \
    iputils-ping \
    curl \
    perl \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /entrypoint.sh
COPY outage-toggler.pl /usr/local/bin/outage-toggler
RUN chmod +x /entrypoint.sh /usr/local/bin/outage-toggler

ENTRYPOINT ["/entrypoint.sh"]
