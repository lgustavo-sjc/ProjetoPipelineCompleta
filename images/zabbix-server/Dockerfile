# Zabbix 7.0 LTS: server e web precisam estar na MESMA versão
FROM zabbix/zabbix-server-pgsql:alpine-7.0.32

USER root
COPY alertscripts/ /usr/lib/zabbix/alertscripts/
RUN chmod +x /usr/lib/zabbix/alertscripts/*
USER zabbix
