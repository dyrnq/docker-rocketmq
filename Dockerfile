ARG BASE_IMAGE
FROM ${BASE_IMAGE}

ARG version=4.8.0
ARG tz=Asia/Shanghai
ENV ROCKETMQ_VERSION=${version} \
    DEBIAN_FRONTEND=noninteractive \
    TZ=${tz}

RUN set -ex; \
	if ! command -v gpg > /dev/null; then \
		apt-get update; \
		apt-get install -y --no-install-recommends \
			gnupg \
			dirmngr \
		; \
		rm -rf /var/lib/apt/lists/*; \
	fi

# grab gosu for easy step-down from root
# https://github.com/tianon/gosu/releases
ENV GOSU_VERSION 1.20
RUN set -eux; \
	savedAptMark="$(apt-mark showmanual)"; \
	apt-get update; \
	apt-get install -y --no-install-recommends ca-certificates wget; \
	rm -rf /var/lib/apt/lists/*; \
	dpkgArch="$(dpkg --print-architecture | awk -F- '{ print $NF }')"; \
	wget -O /usr/local/bin/gosu "https://github.com/tianon/gosu/releases/download/$GOSU_VERSION/gosu-$dpkgArch"; \
	wget -O /usr/local/bin/gosu.asc "https://github.com/tianon/gosu/releases/download/$GOSU_VERSION/gosu-$dpkgArch.asc"; \
	export GNUPGHOME="$(mktemp -d)"; \
	gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys B42F6819007F00F88E364FD4036A9C25BF357DD4; \
	gpg --batch --verify /usr/local/bin/gosu.asc /usr/local/bin/gosu; \
	gpgconf --kill all; \
	rm -rf "$GNUPGHOME" /usr/local/bin/gosu.asc; \
	apt-mark auto '.*' > /dev/null; \
	[ -z "$savedAptMark" ] || apt-mark manual $savedAptMark > /dev/null; \
	apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
	chmod +x /usr/local/bin/gosu; \
	gosu --version; \
	gosu nobody true


ENV ROCKETMQ_HOME=/opt/rocketmq
ENV PATH=$ROCKETMQ_HOME/bin:$PATH

RUN set -eux; \
	savedAptMark="$(apt-mark showmanual)"; \
	apt-get update; \
	apt-get install -y --no-install-recommends ca-certificates wget p7zip-full; \
	rm -rf /var/lib/apt/lists/*; \
	\
	ROCKETMQ_SOURCE_URL="https://archive.apache.org/dist/rocketmq/${ROCKETMQ_VERSION}/rocketmq-all-${ROCKETMQ_VERSION}-bin-release.zip"; \
	ROCKETMQ_PATH="/usr/local/src/rocketmq-$ROCKETMQ_VERSION"; \
	\
	wget --progress dot:giga --output-document "$ROCKETMQ_PATH.zip.asc" "$ROCKETMQ_SOURCE_URL.asc"; \
	wget --progress dot:giga --output-document "$ROCKETMQ_PATH.zip" "$ROCKETMQ_SOURCE_URL"; \
	wget --progress dot:giga https://www.apache.org/dist/rocketmq/KEYS; \
	\
	export GNUPGHOME="$(mktemp -d)"; \
	gpg --import KEYS; \
	#gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys "$ROCKETMQ_PGP_KEY_ID"; \
	gpg --batch --verify "$ROCKETMQ_PATH.zip.asc" "$ROCKETMQ_PATH.zip"; \
	gpgconf --kill all; \
	rm -rf "$GNUPGHOME"; \
	\
	mkdir -p "$ROCKETMQ_HOME"; \
	7z x $ROCKETMQ_PATH.zip; \
	mv rocketmq*/* $ROCKETMQ_HOME; \
	rmdir rocketmq*  ; \
	apt-mark auto '.*' > /dev/null; \
	[ -z "$savedAptMark" ] || apt-mark manual $savedAptMark > /dev/null; \
	apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
	rm -rf KEYS


# make the "en_US.UTF-8" locale so rocketmq will be utf-8 enabled by default
RUN set -eux; \
	if [ -f /etc/dpkg/dpkg.cfg.d/docker ]; then \
# if this file exists, we're likely in "debian:xxx-slim", and locales are thus being excluded so we need to remove that exclusion (since we need locales)
		grep -q '/usr/share/locale' /etc/dpkg/dpkg.cfg.d/docker; \
		sed -ri '/\/usr\/share\/locale/d' /etc/dpkg/dpkg.cfg.d/docker; \
		! grep -q '/usr/share/locale' /etc/dpkg/dpkg.cfg.d/docker; \
	fi; \
	apt-get update; apt-get install -y --no-install-recommends locales; rm -rf /var/lib/apt/lists/*; \
	localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8
ENV LANG en_US.utf8


RUN set -eux; \
	apt-get update; \
	apt-get install -y --no-install-recommends \
# install "nss_wrapper" in case we need to fake "/etc/passwd" and "/etc/group" (especially for OpenShift)
# https://github.com/docker-library/postgres/issues/359
# https://cwrap.org/nss_wrapper.html
		libnss-wrapper \
		xz-utils \
		psmisc procps iproute2 net-tools libfreetype6 fontconfig fonts-dejavu \
	; \
	rm -rf /var/lib/apt/lists/*

EXPOSE 9876 10909 10911 10912

# Debian uses Bash as the default interactive shell.
# https://wiki.debian.org/Shell
RUN rm -rf /bin/sh && ln -s /bin/bash /bin/sh



COPY docker-entrypoint.sh /usr/local/bin/
RUN ln -s /usr/local/bin/docker-entrypoint.sh /docker-entrypoint.sh



STOPSIGNAL SIGINT


# explicitly set user/group IDs
RUN set -eux; \
	groupadd -r rocketmq --gid=3000; \
	useradd -r -g rocketmq --uid=3000 --shell=/bin/bash rocketmq; \
	mkdir -p /home/rocketmq/logs; \
	mkdir -p /home/rocketmq/store; \
	chown -R rocketmq:rocketmq ${ROCKETMQ_HOME}; \
	chown -R rocketmq:rocketmq /home/rocketmq

# the class that replaces the thread factory of the housekeeping service of the
# producer of the old releases
COPY patch/ /tmp/patch/

RUN set -eux; \
	JAVA_BIN="$(command -v java || true)"; \
	if [ -z "${JAVA_BIN}" ] && [ -n "${JAVA_HOME:-}" ]; then JAVA_BIN="${JAVA_HOME}/bin/java"; fi; \
	JAVA_MAJOR="$(${JAVA_BIN} -version 2>&1 | head -1 | cut -d'"' -f2 | sed 's/^1\.//' | cut -d'.' -f1)"; \
	echo "the base image runs java ${JAVA_MAJOR}"; \
	if [ -n "${JAVA_MAJOR}" ] && [ "${JAVA_MAJOR}" -ge 9 ]; then \
		# the releases before 4.9.3 let the extension directories of the jvm
		# find the jars of rocketmq, and java 9 and later refuse to start when
		# that property is set; the later releases put the jars on the class
		# path instead, so the old releases are given the same class path
		for script in runserver.sh runbroker.sh tools.sh; do \
			sed -i -e 's@^export CLASSPATH=\.:${BASE_DIR}/conf:${CLASSPATH}$@export CLASSPATH=.:${BASE_DIR}/conf:${BASE_DIR}/lib/*:${CLASSPATH}@' \
				-e '/-Djava\.ext\.dirs=/d' ${ROCKETMQ_HOME}/bin/$script; \
		done; \
		# the netty of the 4.8.0 release looks into the jdk without asking
		# first, which java 16 and later refuse
		if ls ${ROCKETMQ_HOME}/lib/netty-all-4.0.*.jar > /dev/null 2>&1; then \
			for script in runserver.sh runbroker.sh tools.sh; do \
				sed -i 's@^JAVA_OPT="${JAVA_OPT} -cp ${CLASSPATH}"@JAVA_OPT="${JAVA_OPT} --add-opens java.base/java.nio=ALL-UNNAMED"\nJAVA_OPT="${JAVA_OPT} -cp ${CLASSPATH}"@' ${ROCKETMQ_HOME}/bin/$script; \
			done; \
		fi; \
	fi; \
	sed -i '/-server -Xms/d' ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i "s@\$JAVA \${JAVA_OPT}@exec \$JAVA \${JAVA_OPT}@g" ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i "s@\"\$JAVA\" \${JAVA_OPT}@exec \"\$JAVA\" \${JAVA_OPT}@g" ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i '/-server -Xms/d;/-XX:MaxDirectMemorySize=/d' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i '/^numactl --interleave/,$d' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i '$aexec \$JAVA \${JAVA_OPT} \$@' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqbroker; \
	sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqnamesrv; \
	if [ -f ${ROCKETMQ_HOME}/bin/mqproxy ]; then sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqproxy; fi; \
	if [ -f ${ROCKETMQ_HOME}/bin/mqcontroller ]; then sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqcontroller; fi; \
	# the releases 4.9.1 and 4.9.2 start the thread of the housekeeping service
	# of the producer without the daemon flag, so the jvm of a client never
	# ends; the release 4.9.3 fixed it, see apache/rocketmq#3923
	client_jar="$(ls ${ROCKETMQ_HOME}/lib/rocketmq-client-*.jar 2>/dev/null | head -1 || true)"; \
	factory="$(javap -p -c -classpath "${client_jar}" 'org.apache.rocketmq.client.impl.producer.DefaultMQProducerImpl$1' 2>/dev/null || true)"; \
	if echo "${factory}" | grep -q 'RequestHouseKeepingService' && ! echo "${factory}" | grep -q 'setDaemon'; then \
		echo "the housekeeping thread of the producer is not a daemon, it is replaced"; \
		if [ "${JAVA_MAJOR}" -ge 9 ]; then javac_opt="--release 8"; else javac_opt="-source 8 -target 8 -nowarn"; fi; \
		mkdir -p /tmp/patch-classes; \
		javac ${javac_opt} -cp "${ROCKETMQ_HOME}/lib/*" -d /tmp/patch-classes '/tmp/patch/DefaultMQProducerImpl$1.java'; \
		cd /tmp/patch-classes; \
		jar uf "${client_jar}" 'org/apache/rocketmq/client/impl/producer/DefaultMQProducerImpl$1.class'; \
		chown rocketmq:rocketmq "${client_jar}"; \
		# the thread of the service has to be a daemon now
		javap -p -c -classpath "${client_jar}" 'org.apache.rocketmq.client.impl.producer.DefaultMQProducerImpl$1' | grep -q 'setDaemon'; \
	fi; \
	rm -rf /tmp/patch /tmp/patch-classes

WORKDIR ${ROCKETMQ_HOME}/bin
ENTRYPOINT ["/docker-entrypoint.sh"]