# Versão fixa (e digest) da base: atualize de forma consciente, não via :latest
FROM alpine:3.24@sha256:be2656061b536c1883c4034790e21d0a09c5aaaf51968b89368a3c0371ea2c9a

# Apenas o necessário: chrony (servidor NTP), curl (hora via HTTPS), libfaketime
# (injeta a hora no chrony sem tocar no relógio do kernel), tini (PID 1)
RUN apk add --no-cache chrony curl libfaketime tini su-exec ca-certificates

COPY entrypoint.sh sync-time.sh healthcheck.sh /usr/local/bin/
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/sync-time.sh /usr/local/bin/healthcheck.sh

# O chronyd exige iniciar como root para fazer o privdrop (-u chrony); todo o resto roda
# como chrony via su-exec. O container fica só com CAP_SETUID/CAP_SETGID (ver compose).

EXPOSE 123/udp

HEALTHCHECK --interval=60s --timeout=5s --start-period=120s --retries=3 \
    CMD ["su-exec", "chrony", "/usr/local/bin/healthcheck.sh"]

ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
