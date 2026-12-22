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

RUN set -eux; \
	JAVA_BIN="$(command -v java || true)"; \
	if [ -z "${JAVA_BIN}" ] && [ -n "${JAVA_HOME:-}" ]; then JAVA_BIN="${JAVA_HOME}/bin/java"; fi; \
	JAVA_MAJOR="$(${JAVA_BIN} -version 2>&1 | head -1 | cut -d'"' -f2 | sed 's/^1\.//' | cut -d'.' -f1)"; \
	echo "the base image runs java ${JAVA_MAJOR}"; \
	if [ -n "${JAVA_MAJOR}" ] && [ "${JAVA_MAJOR}" -ge 9 ]; then \
		# the jvm options of java 8 are unknown to java 9 and later, and the
		# start scripts of the older releases carry them unconditionally while
		# the newer ones still offer them in their java 8 branch; the options
		# are taken out of the command line instead of the whole line being
		# dropped, so that the version check around them keeps working
		for script in runserver.sh runbroker.sh tools.sh; do \
			sed -i \
				-e 's/ -verbose:gc//g' \
				-e 's/ -Xloggc:[^ "]*//g' \
				-e 's/ -XX:+PrintGCDetails//g' \
				-e 's/ -XX:+PrintGCDateStamps//g' \
				-e 's/ -XX:+PrintGCApplicationStoppedTime//g' \
				-e 's/ -XX:+PrintAdaptiveSizePolicy//g' \
				-e 's/ -XX:+UseGCLogFileRotation//g' \
				-e 's/ -XX:NumberOfGCLogFiles=[^ "]*//g' \
				-e 's/ -XX:GCLogFileSize=[^ "]*//g' \
				-e 's/ -XX:+UseConcMarkSweepGC//g' \
				-e 's/ -XX:+UseCMSCompactAtFullCollection//g' \
				-e 's/ -XX:CMSInitiatingOccupancyFraction=[^ "]*//g' \
				-e 's/ -XX:+CMSParallelRemarkEnabled//g' \
				-e 's/ -XX:+CMSClassUnloadingEnabled//g' \
				-e 's/ -XX:-UseParNewGC//g' \
				-e 's/ -XX:-UseBiasedLocking//g' \
				-e 's/ -Djava.ext.dirs=[^ "]*//g' \
				-e 's@^JAVA_OPT="${JAVA_OPT} -cp ${CLASSPATH}"@JAVA_OPT="${JAVA_OPT} -XX:+IgnoreUnrecognizedVMOptions"\nJAVA_OPT="${JAVA_OPT} -cp ${CLASSPATH}"@' \
				${ROCKETMQ_HOME}/bin/$script; \
		done; \
	fi; \
	# the heap of the servers is left to the caller, the client keeps its own
	sed -i -e 's/ -server//g' -e 's/ -Xms[^ "]*//g' -e 's/ -Xmx[^ "]*//g' -e 's/ -Xmn[^ "]*//g' ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i -e 's/ -server//g' -e 's/ -Xms[^ "]*//g' -e 's/ -Xmx[^ "]*//g' -e 's/ -Xmn[^ "]*//g' -e 's/ -XX:MaxDirectMemorySize=[^ "]*//g' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i "s@\$JAVA \${JAVA_OPT}@exec \$JAVA \${JAVA_OPT}@g" ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i "s@\"\$JAVA\" \${JAVA_OPT}@exec \"\$JAVA\" \${JAVA_OPT}@g" ${ROCKETMQ_HOME}/bin/runserver.sh; \
	sed -i '/^numactl --interleave/,$d' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i '$aexec \$JAVA \${JAVA_OPT} \$@' ${ROCKETMQ_HOME}/bin/runbroker.sh; \
	sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqbroker; \
	sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqnamesrv; \
	if [ -f ${ROCKETMQ_HOME}/bin/mqproxy ]; then sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqproxy; fi; \
	if [ -f ${ROCKETMQ_HOME}/bin/mqcontroller ]; then sed -i "s@sh \${ROCKETMQ_HOME}@exec \${ROCKETMQ_HOME}@g" ${ROCKETMQ_HOME}/bin/mqcontroller; fi;

WORKDIR ${ROCKETMQ_HOME}/bin
ENTRYPOINT ["/docker-entrypoint.sh"]