FROM quay.io/debezium/server:3.0

USER root
RUN microdnf install -y python3 python3-pip unzip curl jq gettext && \
    microdnf clean all && \
    curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip" && \
    unzip awscliv2.zip && \
    ./aws/install && \
    rm -rf awscliv2.zip aws

COPY scripts/startup.sh /opt/debezium/startup.sh
RUN chmod +x /opt/debezium/startup.sh

WORKDIR /debezium

ENTRYPOINT ["/opt/debezium/startup.sh"]
