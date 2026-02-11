FROM public.ecr.aws/amazonlinux/amazonlinux:2023

RUN dnf -y install \
    ca-certificates \
    curl-minimal \
    python3 \
    awscli \
  && dnf clean all

COPY sync.sh /sync.sh
RUN chmod +x /sync.sh

ENTRYPOINT ["/sync.sh"]
