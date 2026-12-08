FROM debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends gnupg git python3 socat netcat-openbsd openssl procps >/dev/null \
 && rm -rf /var/lib/apt/lists/* && useradd -m -u 1000 agent && install -d -o agent /env /ws
USER agent
WORKDIR /home/agent
