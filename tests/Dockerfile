# The unit tests' image: the scripts in run/ at the paths the real image has them, with bats
# to test them and kcov to count the lines that ran. Built and run by tests/coverage.sh.
FROM docker.io/library/debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

RUN apt-get update && \
	apt-get install -y --no-install-recommends bats dos2unix gawk ipcalc jq kcov && \
	rm -rf /var/lib/apt/lists/*

COPY run/ /repo/run/
COPY config/nobody/ /home/nobody/

# links, so that kcov reports the files by their paths in the repository
RUN chmod -R +x /repo/run && \
	ln -s /repo/run/init.sh /usr/bin/ && \
	ln -s /repo/run/root/*.sh /root/ && \
	ln -s /repo/run/nobody/*.sh /home/nobody/ && \
	ln -s /repo/run/local/*.sh /usr/local/bin/

COPY build/supervisord.conf /etc/supervisord.conf
COPY build/qbittorrent.conf /etc/supervisor/conf.d/
COPY tests/ /repo/tests/

WORKDIR /repo
