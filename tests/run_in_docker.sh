#!/usr/bin/env bash
# Runs tests/system_test.sh in a container with systemd: tests/run_in_docker.sh ubuntu:24.04
set -euo pipefail
image=${1:?usage: $0 IMAGE}
root=$(cd "$(dirname "$0")/.." && pwd)
tag="linux-scripts-test:${image//[:\/]/-}"
docker build -q -t "$tag" - <<EOF
FROM $image
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && apt-get install -y -qq systemd systemd-sysv dbus openssh-server python3 \
    iproute2 iputils-ping procps cron curl ca-certificates passwd libpam-systemd lsof less >/dev/null
# Container image leftovers no real server has; and 20.04 needs iptables-nft on new kernels
RUN rm -f /usr/bin/man /usr/sbin/initctl /usr/local/sbin/unminimize; \\
    if grep -q focal /etc/os-release; then apt-get install -y -qq iptables >/dev/null; \\
    update-alternatives --set iptables /usr/sbin/iptables-nft; update-alternatives --set ip6tables /usr/sbin/ip6tables-nft; fi
RUN systemctl mask systemd-logind.service getty.target console-getty.service && rm -f /usr/sbin/policy-rc.d
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF
id=$(docker run -d --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock "$tag")
trap 'docker rm -f "$id" >/dev/null' EXIT
for _ in $(seq 60); do
    state=$(docker exec "$id" systemctl is-system-running 2>/dev/null || true)
    [[ $state == running || $state == degraded ]] && break
    sleep 1
done
echo "systemd: $state"
docker cp "$root" "$id:/opt/linux-scripts" >/dev/null
docker exec -e I_KNOW_THIS_IS_A_TEST_SYSTEM=yes "$id" /opt/linux-scripts/tests/system_test.sh
