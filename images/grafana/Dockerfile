# Plugin Zabbix (v6.12) exige Grafana >= 11.6
FROM grafana/grafana:13.2.7

USER root
# plugins fora de /var/lib/grafana, porque o volume do pod esconderia o que está na imagem
ENV GF_PATHS_PLUGINS=/opt/grafana-plugins
RUN mkdir -p /opt/grafana-plugins && chown -R 472:0 /opt/grafana-plugins
USER 472

RUN grafana cli --pluginsDir /opt/grafana-plugins plugins install alexanderzobnin-zabbix-app
COPY --chown=472:0 provisioning/ /etc/grafana/provisioning/
