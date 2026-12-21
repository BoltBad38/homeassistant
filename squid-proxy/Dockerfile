
ARG BUILD_FROM
FROM ${BUILD_FROM}

RUN apk add --no-cache \
    bash \
    squid \
    openssl \
    apache2-utils \
    python3 \
    py3-pip \
    py3-flask \
    py3-gunicorn \
    gcc \
    musl-dev \
    python3-dev \
    libffi-dev \
    openssl-dev

RUN python3 -m pip install --no-cache-dir --break-system-packages certbot

COPY run.sh /
COPY monitoring /monitoring

RUN chmod a+x /run.sh

CMD ["/bin/bash", "/run.sh"]
