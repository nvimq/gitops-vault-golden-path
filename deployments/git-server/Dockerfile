FROM alpine:3.20

RUN apk --no-cache add git git-daemon

WORKDIR /git
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

EXPOSE 9418

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
