#!/bin/sh
echo "$(date) alerta: $*" >> /tmp/alerts.log
